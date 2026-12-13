#!/usr/bin/env bash
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
STATE_DIR="${COMPUTECLUSTER_STATE_DIR:-/etc/computecluster}"
SLURM_STATE_DIR="$STATE_DIR/slurm"
ACTIVE_FILE="$STATE_DIR/active.tsv"
NODE_FILE="$STATE_DIR/node.conf"
JOB_USER_FILE="$SLURM_STATE_DIR/job-user.conf"
MUNGE_KEY="$SLURM_STATE_DIR/munge.key"
MANAGED_MARKER="$SLURM_STATE_DIR/managed-by-computecluster"
SLURM_CONF="$SLURM_STATE_DIR/slurm.conf"
INVENTORY_HASH_FILE="$SLURM_STATE_DIR/active-inventory.sha256"
MPI_BIN=/opt/computecluster-mpi-lab/mpi-pi

die() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }
note() { printf '\n== %s ==\n' "$*"; }
cfg() { awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$1"; }
valid_name() { [[ "$1" =~ ^[a-z]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; }
valid_tailscale_ipv4() {
  [[ "$1" =~ ^100\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local second="${BASH_REMATCH[1]}" third="${BASH_REMATCH[2]}" fourth="${BASH_REMATCH[3]}"
  (( 10#$second >= 64 && 10#$second <= 127 && 10#$third <= 255 && 10#$fourth <= 255 ))
}
id_is_free() {
  local host_alias="$1" candidate="$2"
  if [[ "$host_alias" == local ]]; then
    ! getent passwd "$candidate" >/dev/null 2>&1 && ! getent group "$candidate" >/dev/null 2>&1
  else
    ssh -o BatchMode=yes "$host_alias" \
      "! getent passwd $candidate >/dev/null 2>&1 && ! getent group $candidate >/dev/null 2>&1"
  fi
}

[[ "$EUID" -eq 0 ]] || die 'start dit script in een root-shell op cluster001.'
[[ -f "$NODE_FILE" && -f "$ACTIVE_FILE" ]] || die "node.conf of active.tsv ontbreekt in $STATE_DIR."
[[ "$(cfg "$NODE_FILE" role)" == root ]] || die 'deze machine staat niet als root-node ingesteld.'
[[ "$(cfg "$NODE_FILE" transport)" == tailscale && "$(cfg "$NODE_FILE" p2p_if)" == tailscale0 ]] \
  || die 'deze Slurm-uitrol gebruikt uitsluitend het bestaande Tailscale-netwerk op tailscale0.'
for tool in apt-get awk bash chmod cut date dd getent head hostname install ip mktemp nproc rm runuser scp sha256sum sort ssh stat systemctl tailscale tail timeout tr; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool ontbreekt op cluster001."
done
[[ -f "$SCRIPT_DIR/node-setup.sh" && -f "$SCRIPT_DIR/mpi-test.sh" ]] || die 'Slurm-bronbestanden ontbreken; haal de volledige repository op.'

if command -v clusterctl >/dev/null 2>&1; then
  clusterctl check || die 'clusterctl check is niet gezond; herstel ComputeCluster voordat Slurm wordt ingericht.'
elif [[ -f "$REPO_DIR/clusterctl.sh" ]]; then
  bash "$REPO_DIR/clusterctl.sh" check || die 'clusterctl check is niet gezond; herstel ComputeCluster voordat Slurm wordt ingericht.'
else
  die 'clusterctl ontbreekt; installeer eerst de ComputeCluster-tools.'
fi

declare -a NODE_IDS=() NODE_NAMES=() NODE_IPS=() NODE_ALIASES=() NODE_CPUS=() NODE_MEMORY=() NODE_EPOCHS=()
declare -A SEEN_IDS=()
root_id_seen=0
ROOT_NAME="$(hostname -s)"
ROOT_IP="$(tailscale ip -4 | head -n1 | tr -d '\r')"
valid_name "$ROOT_NAME" || die "ongeldige root-hostnaam: $ROOT_NAME"
valid_tailscale_ipv4 "$ROOT_IP" || die "geen geldig root-Tailscale-IP: $ROOT_IP"
ip -4 -o addr show dev tailscale0 | awk -v wanted="$ROOT_IP/32" '$4 == wanted {found=1} END {exit !found}' \
  || die "Tailscale-IP $ROOT_IP ontbreekt op tailscale0."

ROOT_CPUS="$(nproc --all)"
ROOT_MEMORY="$(awk '/^MemTotal:/ {printf "%d", $2 / 1024; exit}' /proc/meminfo)"
ROOT_EPOCH="$(date +%s)"
while IFS=$'\t' read -r id name ip_addr state extra || [[ -n "${id:-}${name:-}${ip_addr:-}${state:-}${extra:-}" ]]; do
  [[ "${state:-}" == active ]] || continue
  [[ -z "${extra:-}" && "${id:-}" =~ ^[0-9]{1,3}$ ]] || die 'active.tsv bevat een ongeldige actieve regel.'
  valid_name "$name" || die "ongeldige node-naam in active.tsv: $name"
  numeric_id=$((10#$id))
  [[ -z "${SEEN_IDS[$numeric_id]+x}" ]] || die "dubbel node-ID in active.tsv: $id"
  SEEN_IDS[$numeric_id]=1
  (( numeric_id >= 1 && numeric_id <= 254 )) || die "node-ID valt buiten bereik 1..254: $id"
  if (( numeric_id == 1 )); then
    [[ "$name" == "$ROOT_NAME" ]] || die "active.tsv noemt root '$name', maar hostname -s is '$ROOT_NAME'."
    [[ "$ip_addr" == "$ROOT_IP" ]] || die "active.tsv heeft root-IP '$ip_addr', maar tailscale ip -4 is '$ROOT_IP'."
    root_id_seen=1
    NODE_IDS+=("$id")
    NODE_NAMES+=("$name")
    NODE_IPS+=("$ROOT_IP")
    NODE_ALIASES+=(local)
    NODE_CPUS+=("$ROOT_CPUS")
    NODE_MEMORY+=("$ROOT_MEMORY")
    NODE_EPOCHS+=("$ROOT_EPOCH")
    continue
  fi
  valid_tailscale_ipv4 "$ip_addr" || die "node $name heeft geen geldig Tailscale-IPv4-adres: $ip_addr"
  alias="ccmpi-$id"
  # This loop reads active.tsv from stdin; keep the SSH probe from consuming later rows.
  ssh -n -o BatchMode=yes "$alias" 'true' >/dev/null 2>&1 || die "SSH-alias $alias ontbreekt of werkt niet; voer eerst bash lab/mpi/setup.sh uit."
  info="$(ssh -o BatchMode=yes "$alias" 'bash -s' <<'REMOTE_INFO'
set -eu
. /etc/os-release
[[ "$ID" == debian && "${VERSION_CODENAME:-}" == trixie ]] || { printf 'OS_ERROR\n'; exit 2; }
[[ "$(dpkg --print-architecture)" == amd64 ]] || { printf 'ARCH_ERROR\n'; exit 2; }
host="$(hostname -s)"
address="$(tailscale ip -4 | head -n1 | tr -d '\r')"
ip -4 -o addr show dev tailscale0 | awk -v wanted="$address/32" '$4 == wanted {found=1} END {exit !found}' || exit 3
cpus="$(nproc --all)"
memory="$(awk '/^MemTotal:/ {printf "%d", $2 / 1024; exit}' /proc/meminfo)"
epoch="$(date +%s)"
managed=0
[[ ! -f /etc/computecluster/slurm/managed-by-computecluster ]] || managed=1
existing=0
[[ ! -e /etc/slurm/slurm.conf ]] || existing=1
munge_key=0
[[ ! -e /etc/munge/munge.key ]] || munge_key=1
services=0
systemctl is-active --quiet slurmctld.service && services=1 || true
systemctl is-active --quiet slurmd.service && services=1 || true
systemctl is-active --quiet munge.service && services=1 || true
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$host" "$address" "$cpus" "$memory" "$epoch" "$managed" "$existing" "$munge_key:$services"
REMOTE_INFO
)" || die "kan OS, Tailscale, klok of hardware op $alias niet uitlezen."
  IFS=$'\t' read -r remote_name remote_ip remote_cpus remote_memory remote_epoch remote_managed remote_config remote_key_services <<< "$(printf '%s\n' "$info" | tail -n1)"
  [[ "$remote_name" == "$name" ]] || die "$alias meldt hostname '$remote_name', active.tsv verwacht '$name'."
  [[ "$remote_ip" == "$ip_addr" ]] || die "$alias heeft Tailscale-IP '$remote_ip', active.tsv verwacht '$ip_addr'."
  [[ "$remote_cpus" =~ ^[1-9][0-9]*$ && "$remote_memory" =~ ^[1-9][0-9]*$ && "$remote_epoch" =~ ^[0-9]+$ ]] \
    || die "ongeldige hardware- of klokgegevens van $alias."
  [[ "$remote_managed" == 0 || "$remote_managed" == 1 ]] || die "ongeldige beheerstatus van $alias."
  [[ "$remote_config" == 0 || "$remote_config" == 1 ]] || die "ongeldige Slurm-configuratiestatus van $alias."
  key_exists="${remote_key_services%%:*}"
  services_active="${remote_key_services##*:}"
  if [[ ! -f "$MANAGED_MARKER" && "$remote_managed" == 0 ]] \
    && { [[ "$remote_config" == 1 || "$key_exists" == 1 || "$services_active" == 1 ]]; }; then
    die "$alias heeft al Slurm/MUNGE-bestanden of diensten die niet door ComputeCluster worden beheerd."
  fi
  if [[ -f "$MANAGED_MARKER" && "$remote_managed" == 0 ]] \
    && { [[ "$remote_config" == 1 || "$key_exists" == 1 || "$services_active" == 1 ]]; }; then
    die "$alias heeft een bestaande Slurm/MUNGE-configuratie zonder ComputeCluster-marker; controleer de machine voordat je verdergaat."
  fi
  NODE_IDS+=("$id")
  NODE_NAMES+=("$name")
  NODE_IPS+=("$ip_addr")
  NODE_ALIASES+=("$alias")
  NODE_CPUS+=("$remote_cpus")
  NODE_MEMORY+=("$remote_memory")
  NODE_EPOCHS+=("$remote_epoch")
done < "$ACTIVE_FILE"

(( root_id_seen == 1 )) || die 'active.tsv bevat geen actieve root-node met ID 1.'
(( ${#NODE_IDS[@]} >= 2 )) || die 'active.tsv moet cluster001 en minstens één worker bevatten.'
[[ -x "$MPI_BIN" ]] || die 'MPI-pi-programma ontbreekt op cluster001; voer eerst bash lab/mpi/setup.sh uit.'

for i in "${!NODE_IDS[@]}"; do
  [[ "${NODE_CPUS[$i]}" =~ ^[1-9][0-9]*$ && "${NODE_MEMORY[$i]}" =~ ^[1-9][0-9]*$ ]] \
    || die "kan de CPU- of geheugencapaciteit van ${NODE_NAMES[$i]} niet bepalen."
  (( NODE_MEMORY[$i] > 1024 )) || die "${NODE_NAMES[$i]} heeft minder dan 1 GiB RAM; dit clusterprofiel verwacht meer geheugen."
  delta=$(( NODE_EPOCHS[$i] - ROOT_EPOCH ))
  (( delta < 0 )) && delta=$(( -delta ))
  (( delta <= 30 )) || die "de klok op ${NODE_NAMES[$i]} wijkt meer dan 30 seconden af; synchroniseer de klokken en probeer opnieuw."
  if [[ "${NODE_ALIASES[$i]}" != local ]]; then
    ssh -o BatchMode=yes "${NODE_ALIASES[$i]}" "test -x $MPI_BIN" \
      || die "MPI-pi-programma ontbreekt op ${NODE_NAMES[$i]}; voer eerst bash lab/mpi/setup.sh uit."
  fi
done

ROOT_MANAGED=0
[[ ! -f "$MANAGED_MARKER" ]] || ROOT_MANAGED=1
if (( ROOT_MANAGED == 0 )); then
  if [[ -e /etc/slurm/slurm.conf || -e /etc/munge/munge.key ]] \
    || systemctl is-active --quiet slurmctld.service \
    || systemctl is-active --quiet slurmd.service \
    || systemctl is-active --quiet munge.service; then
    die 'cluster001 heeft al Slurm/MUNGE-bestanden of diensten die niet door ComputeCluster worden beheerd.'
  fi
else
  command -v squeue >/dev/null 2>&1 || die 'Slurm is gemarkeerd als geïnstalleerd, maar squeue ontbreekt; herstel eerst de Slurm-pakketten.'
  queued_jobs="$(squeue -h -o '%i %t')" || die 'kan de Slurm-queue niet uitlezen.'
  [[ -z "$queued_jobs" ]] || die 'er staan Slurm-jobs in de queue; laat die afronden voordat setup de actieve inventaris wijzigt.'
fi

if [[ -f "$JOB_USER_FILE" ]]; then
  job_name="$(cfg "$JOB_USER_FILE" username)"
  JOB_UID="$(cfg "$JOB_USER_FILE" uid)"
  JOB_GID="$(cfg "$JOB_USER_FILE" gid)"
  [[ "$job_name" == clusterjob && "$JOB_UID" =~ ^[0-9]{4,5}$ && "$JOB_GID" =~ ^[0-9]{4,5}$ ]] \
    || die "ongeldige bestaande jobgebruikersconfiguratie: $JOB_USER_FILE"
else
  if getent passwd clusterjob >/dev/null 2>&1 || getent group clusterjob >/dev/null 2>&1; then
    die 'de naam clusterjob bestaat al op cluster001 zonder ComputeCluster-Slurm-state; kies eerst een vrije accountnaam.'
  fi
  for i in "${!NODE_IDS[@]}"; do
    if [[ "${NODE_ALIASES[$i]}" != local ]] && ssh -o BatchMode=yes "${NODE_ALIASES[$i]}" \
      'getent passwd clusterjob >/dev/null 2>&1 || getent group clusterjob >/dev/null 2>&1'; then
      die "de naam clusterjob bestaat al op ${NODE_NAMES[$i]} zonder ComputeCluster-Slurm-state."
    fi
  done
  JOB_UID=59000
  JOB_GID=59000
  found_free_id=0
  while (( JOB_UID <= 59999 )); do
    free_everywhere=1
    for i in "${!NODE_IDS[@]}"; do
      if ! id_is_free "${NODE_ALIASES[$i]}" "$JOB_UID"; then
        free_everywhere=0
        break
      fi
    done
    if (( free_everywhere == 1 )); then
      JOB_GID="$JOB_UID"
      found_free_id=1
      break
    fi
    JOB_UID=$(( JOB_UID + 1 ))
  done
  (( found_free_id == 1 )) || die 'kon geen gemeenschappelijke vrije UID/GID vinden in bereik 59000..59999.'
fi

for i in "${!NODE_IDS[@]}"; do
  alias="${NODE_ALIASES[$i]}"
  if [[ "$alias" == local ]]; then
    passwd_line="$(getent passwd clusterjob || true)"
    group_line="$(getent group clusterjob || true)"
    uid_occupied="$(getent passwd "$JOB_UID" || true)"
    gid_occupied="$(getent group "$JOB_GID" || true)"
  else
    account_info="$(ssh -o BatchMode=yes "$alias" "bash -s -- $JOB_UID $JOB_GID" <<'REMOTE_ACCOUNT'
set -eu
uid="$1"
gid="$2"
passwd_line="$(getent passwd clusterjob || true)"
group_line="$(getent group clusterjob || true)"
uid_occupied="$(getent passwd "$uid" || true)"
gid_occupied="$(getent group "$gid" || true)"
printf '%s\n--\n%s\n--\n%s\n--\n%s\n--\n%s\n' "$passwd_line" "$group_line" "$uid_occupied" "$gid_occupied"
REMOTE_ACCOUNT
)" || die "kon de clusterjob-account op $alias niet controleren."
    mapfile -t account_fields < <(printf '%s\n' "$account_info" | awk 'BEGIN{n=1} /^--$/{n++;next} {if (n==1) a=a $0; else if (n==2) b=b $0; else if (n==3) c=c $0; else if (n==4) d=d $0} END{print a;print b;print c;print d}')
    passwd_line="${account_fields[0]:-}"
    group_line="${account_fields[1]:-}"
    uid_occupied="${account_fields[2]:-}"
    gid_occupied="${account_fields[3]:-}"
  fi
  if [[ -n "$passwd_line" ]]; then
    actual_uid="$(cut -d: -f3 <<< "$passwd_line")"
    actual_gid="$(cut -d: -f4 <<< "$passwd_line")"
    group_gid="$(cut -d: -f3 <<< "$group_line")"
    [[ "$actual_uid" == "$JOB_UID" && "$actual_gid" == "$JOB_GID" && "$group_gid" == "$JOB_GID" ]] \
      || die "clusterjob op ${NODE_NAMES[$i]} heeft niet de verwachte UID/GID $JOB_UID/$JOB_GID."
  else
    [[ -z "$group_line" && -z "$uid_occupied" && -z "$gid_occupied" ]] \
      || die "UID/GID $JOB_UID/$JOB_GID of groepsnaam clusterjob is al bezet op ${NODE_NAMES[$i]}."
  fi
done

printf '\nSlurm wordt ingericht voor %s machines via tailscale0:\n' "${#NODE_IDS[@]}"
total_cpus=0
for i in "${!NODE_IDS[@]}"; do
  total_cpus=$(( total_cpus + NODE_CPUS[$i] ))
  printf '  %-16s %s  %s CPU-threads, %s MiB RAM\n' "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}" "${NODE_CPUS[$i]}" "${NODE_MEMORY[$i]}"
done
printf 'Jobaccount: clusterjob (UID:GID %s:%s), wachtwoord vergrendeld\n' "$JOB_UID" "$JOB_GID"
printf 'Slurm: Debian-pakketten, MUNGE, PMIx; verwachte totale CPU-threads: %s\n' "$total_cpus"
printf 'Firewall/NIC/Tailscale-ACL: bestaande regels blijven ongewijzigd\n'
read -r -p 'Typ START om de Slurm-pakketten en services op alle actieve machines in te richten: ' answer
[[ "$answer" == START ]] || { printf 'Afgebroken; er zijn nog geen clusterwijzigingen uitgevoerd.\n'; exit 0; }

install -d -o root -g root -m 0755 "$SLURM_STATE_DIR"
printf 'username=clusterjob\nuid=%s\ngid=%s\n' "$JOB_UID" "$JOB_GID" > "$JOB_USER_FILE"
chown root:root "$JOB_USER_FILE"
chmod 0644 "$JOB_USER_FILE"
if [[ ! -s "$MUNGE_KEY" ]]; then
  key_tmp="$(mktemp "$SLURM_STATE_DIR/munge.key.XXXXXX")"
  (umask 077; dd if=/dev/urandom of="$key_tmp" bs=1024 count=1 status=none)
  [[ "$(stat -c '%s' "$key_tmp")" == 1024 ]] || die 'kon geen geldige MUNGE-sleutel van 1024 bytes maken.'
  install -o root -g root -m 0400 "$key_tmp" "$MUNGE_KEY"
  rm -f "$key_tmp"
fi
[[ "$(stat -c '%s' "$MUNGE_KEY")" == 1024 ]] || die 'bestaande MUNGE-sleutel heeft een onverwachte grootte.'

memory_reserve() {
  local total="$1"
  local reserve=$(( total / 10 ))
  (( reserve >= 512 )) || reserve=512
  (( total - reserve >= 512 )) || die "onvoldoende RAM om Slurm veilig in te stellen: ${total} MiB."
  printf '%s' "$(( total - reserve ))"
}

node_list=""
inventory_data=""
for i in "${!NODE_NAMES[@]}"; do
  node_list+="${node_list:+,}${NODE_NAMES[$i]}"
  inventory_data+="${NODE_IDS[$i]}\t${NODE_NAMES[$i]}\t${NODE_IPS[$i]}\n"
done
config_tmp="$SLURM_STATE_DIR/slurm.conf.tmp.$$"
{
  printf '# COMPUTECLUSTER-MANAGED: generated by lab/slurm/setup.sh\n'
  printf 'ClusterName=computecluster\n'
  printf 'SlurmctldHost=%s(%s)\n' "$ROOT_NAME" "$ROOT_IP"
  printf 'SlurmUser=slurm\nAuthType=auth/munge\nCredType=cred/munge\n'
  printf 'SlurmctldPort=6817\nSlurmdPort=6818\n'
  printf 'StateSaveLocation=/var/spool/slurmctld\nSlurmdSpoolDir=/var/spool/slurmd\n'
  printf 'SwitchType=switch/none\nMpiDefault=pmix\n'
  printf 'SchedulerType=sched/backfill\nSelectType=select/cons_tres\nSelectTypeParameters=CR_CPU_Memory\n'
  printf 'DefMemPerCPU=256\nTaskPlugin=task/affinity\nJobAcctGatherType=jobacct_gather/linux\n'
  printf 'ReturnToService=2\nSlurmctldDebug=info\nSlurmdDebug=info\n'
  for i in "${!NODE_NAMES[@]}"; do
    safe_memory="$(memory_reserve "${NODE_MEMORY[$i]}")"
    printf 'NodeName=%s NodeAddr=%s CPUs=%s RealMemory=%s State=UNKNOWN\n' \
      "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}" "${NODE_CPUS[$i]}" "$safe_memory"
  done
  printf 'PartitionName=compute Nodes=%s Default=YES MaxTime=INFINITE State=UP\n' "$node_list"
} > "$config_tmp"
install -o root -g root -m 0644 "$config_tmp" "$SLURM_CONF"
rm -f "$config_tmp"

inventory_hash="$(printf '%b' "$inventory_data" | sort -n -k1,1 | sha256sum | awk '{print $1}')"
printf '%s\n' "$inventory_hash" > "$INVENTORY_HASH_FILE"
chmod 0644 "$INVENTORY_HASH_FILE"

local_tmp="$(mktemp -d /tmp/computecluster-slurm-setup.XXXXXX)"
declare -a STAGED_ALIASES=()
cleanup() {
  local alias
  for alias in "${STAGED_ALIASES[@]:-}"; do
    ssh -o BatchMode=yes "$alias" 'rm -f /tmp/computecluster-slurm-node-setup.sh /tmp/computecluster-slurm.conf /tmp/computecluster-munge.key' >/dev/null 2>&1 || true
  done
  rm -f /tmp/computecluster-slurm-node-setup.sh /tmp/computecluster-slurm.conf /tmp/computecluster-munge.key
  rm -rf -- "$local_tmp"
}
trap cleanup EXIT
install -m 0755 "$SCRIPT_DIR/node-setup.sh" "$local_tmp/node-setup.sh"
install -m 0644 "$SLURM_CONF" "$local_tmp/slurm.conf"
install -m 0600 "$MUNGE_KEY" "$local_tmp/munge.key"

note 'Slurm installeren op cluster001'
install -m 0755 "$local_tmp/node-setup.sh" /tmp/computecluster-slurm-node-setup.sh
install -m 0644 "$local_tmp/slurm.conf" /tmp/computecluster-slurm.conf
install -m 0600 "$local_tmp/munge.key" /tmp/computecluster-munge.key
bash /tmp/computecluster-slurm-node-setup.sh "$JOB_UID" "$JOB_GID" root
SLURM_UID="$(id -u slurm)"
SLURM_GID="$(id -g slurm)"
MUNGE_UID="$(id -u munge)"
MUNGE_GID="$(id -g munge)"

note 'Slurm installeren op actieve workers'
for i in "${!NODE_IDS[@]}"; do
  alias="${NODE_ALIASES[$i]}"
  [[ "$alias" != local ]] || continue
  STAGED_ALIASES+=("$alias")
  printf '\n%s (%s): pakketten, jobaccount, MUNGE en slurmd installeren.\n' "$alias" "${NODE_NAMES[$i]}"
  scp -p "$local_tmp/node-setup.sh" "$alias:/tmp/computecluster-slurm-node-setup.sh" \
    || die "Slurm-helper kopiëren naar $alias is mislukt."
  scp -p "$local_tmp/slurm.conf" "$alias:/tmp/computecluster-slurm.conf" \
    || die "Slurm-configuratie kopiëren naar $alias is mislukt."
  scp -p "$local_tmp/munge.key" "$alias:/tmp/computecluster-munge.key" \
    || die "MUNGE-sleutel kopiëren naar $alias is mislukt."
  ssh -tt "$alias" "bash /tmp/computecluster-slurm-node-setup.sh $JOB_UID $JOB_GID worker $SLURM_UID $SLURM_GID $MUNGE_UID $MUNGE_GID" \
    || die "Slurm installeren op $alias is mislukt."
done

note 'Controller en nodes controleren'
controller_ready=0
for attempt in {1..20}; do
  if scontrol ping 2>&1 | grep -q 'is UP'; then controller_ready=1; break; fi
  sleep 2
done
(( controller_ready == 1 )) || { systemctl --no-pager --full status slurmctld.service; die 'slurmctld reageert niet.'; }

nodes_ready=0
for attempt in {1..30}; do
  node_status="$(sinfo -N -h -o '%N|%T' 2>/dev/null || true)"
  ready_count=0
  for node in "${NODE_NAMES[@]}"; do
    if awk -F'|' -v wanted="$node" '$1 == wanted && $2 ~ /^(idle|mixed|mix)$/ {found=1} END {exit !found}' <<< "$node_status"; then
      ready_count=$(( ready_count + 1 ))
    fi
  done
  if (( ready_count == ${#NODE_NAMES[@]} )); then nodes_ready=1; break; fi
  sleep 2
done
if (( nodes_ready != 1 )); then
  printf '\nSlurm-nodestatus:\n%s\n' "$node_status" >&2
  scontrol show nodes || true
  die 'niet alle actieve machines zijn als Slurm-node gereed.'
fi

note 'Lage-belasting smoke job over alle nodes'
runuser -u clusterjob -- env HOME=/home/clusterjob USER=clusterjob LOGNAME=clusterjob \
  /usr/bin/srun --partition=compute --mpi=none --nodes="${#NODE_NAMES[@]}" \
  --ntasks="${#NODE_NAMES[@]}" --ntasks-per-node=1 --distribution=block hostname \
  || die 'de Slurm-smoke-job is mislukt.'

install -d -o root -g root -m 0755 /opt/computecluster-slurm
install -o root -g root -m 0755 "$SCRIPT_DIR/mpi-test.sh" /opt/computecluster-slurm/mpi-test.sh
wrapper_tmp="$(mktemp /tmp/cluster-slurm-mpi-test.XXXXXX)"
cat > "$wrapper_tmp" <<'EOF'
#!/usr/bin/env bash
exec /opt/computecluster-slurm/mpi-test.sh "$@"
EOF
install -o root -g root -m 0755 "$wrapper_tmp" /usr/local/bin/cluster-slurm-mpi-test
rm -f "$wrapper_tmp"

printf '\nKlaar: Slurm ziet %s actieve machines en %s logische CPU-threads.\n' "${#NODE_NAMES[@]}" "$total_cpus"
printf 'MPI-test via Slurm: cluster-slurm-mpi-test --all-cores --steps 1000000000\n'
printf 'Na toevoegen van een worker: werk eerst de MPI-SSH-alias bij met bash lab/mpi/setup.sh, voer daarna dit Slurm-script opnieuw uit.\n'

