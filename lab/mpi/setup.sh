#!/usr/bin/env bash
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
STATE_DIR="${COMPUTECLUSTER_STATE_DIR:-/etc/computecluster}"
INSTALL_DIR="/opt/computecluster-mpi-lab"
ACTIVE_FILE="$STATE_DIR/active.tsv"
NODE_FILE="$STATE_DIR/node.conf"
USER_MAP="$STATE_DIR/mpi-users.tsv"
HOSTFILE="$STATE_DIR/mpi-hostfile"
FINGERPRINT_FILE="$STATE_DIR/mpi-inventory.sha256"

die() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }
note() { printf '\n== %s ==\n' "$*"; }
cfg() { awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$1"; }

[[ "$EUID" -eq 0 ]] || die 'start dit script in een root-shell op cluster001.'
[[ -f "$NODE_FILE" && -f "$ACTIVE_FILE" ]] || die "node.conf of active.tsv ontbreekt in $STATE_DIR."
[[ "$(cfg "$NODE_FILE" role)" == root ]] || die 'deze machine is niet als root-node ingesteld.'
[[ "$(cfg "$NODE_FILE" transport)" == tailscale && "$(cfg "$NODE_FILE" p2p_if)" == tailscale0 ]] || die 'deze MPI-configuratie verwacht het bestaande Tailscale-netwerk op tailscale0.'
for tool in apt-get awk bash chmod date grep head hostname install mktemp nproc rm scp sha256sum sort ssh ssh-copy-id ssh-keygen tr; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool ontbreekt op cluster001."
done
[[ -f "$SCRIPT_DIR/mpi_pi.c" && -f "$SCRIPT_DIR/run.sh" ]] || die 'MPI-bronbestanden ontbreken; haal de volledige repository op.'
if command -v clusterctl >/dev/null 2>&1; then
  clusterctl check || die 'clusterctl check is niet gezond; herstel de actieve cluster eerst.'
elif [[ -f "$REPO_DIR/clusterctl.sh" ]]; then
  bash "$REPO_DIR/clusterctl.sh" check || die 'clusterctl check is niet gezond; herstel de actieve cluster eerst.'
else
  die 'clusterctl ontbreekt; installeer eerst de ComputeCluster-tools.'
fi

declare -a NODE_IDS=() NODE_NAMES=() NODE_IPS=() NODE_USERS=() NODE_ALIASES=() NODE_SLOTS=()
declare -A SEEN_IDS=()
root_seen=0
while IFS=$'\t' read -r id name ip state extra || [[ -n "${id:-}${name:-}${ip:-}${state:-}${extra:-}" ]]; do
  [[ "${state:-}" == active ]] || continue
  [[ -z "${extra:-}" && "${id:-}" =~ ^[0-9]{1,3}$ ]] || die 'active.tsv bevat een ongeldige actieve rij.'
  [[ "$name" =~ ^[a-z]([a-z0-9-]{0,30}[a-z0-9])?$ ]] || die "ongeldige node-naam in active.tsv: $name"
  [[ -z "${SEEN_IDS[$id]+x}" ]] || die "dubbel node-ID in active.tsv: $id"
  SEEN_IDS[$id]=1
  if (( 10#$id == 1 )); then
    root_seen=1
    continue
  fi
  (( 10#$id >= 2 && 10#$id <= 254 )) || die "node-ID buiten bereik in active.tsv: $id"
  [[ "$ip" =~ ^100\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || die "geen geldig Tailscale-IPv4-adres voor node $id: $ip"
  second_octet="${BASH_REMATCH[1]}"
  third_octet="${BASH_REMATCH[2]}"
  fourth_octet="${BASH_REMATCH[3]}"
  (( 10#$second_octet >= 64 && 10#$second_octet <= 127 && 10#$third_octet <= 255 && 10#$fourth_octet <= 255 )) || die "IP van node $id valt niet binnen het Tailscale-bereik: $ip"
  NODE_IDS+=("$id")
  NODE_NAMES+=("$name")
  NODE_IPS+=("$ip")
done < "$ACTIVE_FILE"
(( root_seen == 1 )) || die 'active.tsv bevat geen actieve root-node met ID 1.'
(( ${#NODE_IDS[@]} > 0 )) || die 'active.tsv bevat geen actieve workers.'

ROOT_SLOTS="$(nproc)"
[[ "$ROOT_SLOTS" =~ ^[1-9][0-9]*$ ]] || die 'kan het aantal CPU-slots van cluster001 niet bepalen.'

saved_user() {
  local wanted_id="$1" wanted_name="$2" wanted_ip="$3"
  [[ -f "$USER_MAP" ]] || return 0
  awk -F '\t' -v id="$wanted_id" -v name="$wanted_name" -v ip="$wanted_ip" \
    '$1 == id && $2 == name && $3 == ip {print $4; exit}' "$USER_MAP"
}
valid_user() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}$ ]]; }

note 'SSH-gebruikers controleren'
for i in "${!NODE_IDS[@]}"; do
  id="${NODE_IDS[$i]}" name="${NODE_NAMES[$i]}" ip="${NODE_IPS[$i]}"
  default_user="$(printf 'cluster%03d' "$((10#$id))")"
  user="$(saved_user "$id" "$name" "$ip" || true)"
  if [[ -z "$user" ]]; then
    read -r -p "SSH-gebruiker voor node $id ($name, $ip) [$default_user]: " answer
    user="${answer:-$default_user}"
  fi
  valid_user "$user" || die "ongeldige SSH-gebruikersnaam voor node $id: $user"
  NODE_USERS+=("$user")
  NODE_ALIASES+=("ccmpi-$id")
  printf 'Node %s %-16s %s@%s via alias %s\n' "$id" "$name" "$user" "$ip" "ccmpi-$id"
done

printf '\nRoot-node: %s CPU-slots\n' "$ROOT_SLOTS"
printf 'Actieve workers: %s\n' "${#NODE_IDS[@]}"
printf 'SSH-sleutel: %s/.ssh/id_ed25519_computecluster_mpi\n' "$HOME"
printf 'Pakketinstallatie: Open MPI op root en workers\n'
printf 'Firewall: bestaande regels blijven ongewijzigd\n'
read -r -p 'Typ START om de SSH-sleutels en MPI-test in te richten: ' answer
[[ "$answer" == START ]] || { printf 'Afgebroken; er zijn nog geen clusterwijzigingen uitgevoerd.\n'; exit 0; }

SSH_DIR="$HOME/.ssh"
SSH_CONFIG="$SSH_DIR/config"
SSH_INCLUDE="$SSH_DIR/computecluster-mpi.conf"
KEY_FILE="$SSH_DIR/id_ed25519_computecluster_mpi"
install -d -m 0700 "$SSH_DIR"
chmod 0700 "$SSH_DIR"
if [[ ! -f "$KEY_FILE" ]]; then
  ssh-keygen -q -t ed25519 -N '' -C "ComputeCluster MPI $(hostname -s)" -f "$KEY_FILE" || die 'kon de SSH-sleutel niet aanmaken.'
fi
[[ -f "$KEY_FILE.pub" ]] || ssh-keygen -y -f "$KEY_FILE" > "$KEY_FILE.pub" || die 'publieke SSH-sleutel kon niet worden hersteld.'
ssh-keygen -y -P '' -f "$KEY_FILE" >/dev/null 2>&1 || die 'de MPI-sleutel heeft een wachtwoordzin; maak of gebruik een aparte sleutel zonder wachtwoordzin voor batchstarts.'
chmod 0600 "$KEY_FILE"
chmod 0644 "$KEY_FILE.pub"

config_tmp="$(mktemp "$SSH_DIR/computecluster-mpi.conf.XXXXXX")"
{
  printf '# Beheerd door ComputeCluster lab/mpi/setup.sh.\n'
  for i in "${!NODE_IDS[@]}"; do
    cat <<EOF
Host ${NODE_ALIASES[$i]}
  HostName ${NODE_IPS[$i]}
  User ${NODE_USERS[$i]}
  IdentityFile $KEY_FILE
  IdentitiesOnly yes
  BatchMode yes
  StrictHostKeyChecking accept-new
  ConnectTimeout 12
  ServerAliveInterval 30
  ServerAliveCountMax 3

EOF
  done
} > "$config_tmp"
install -m 0600 "$config_tmp" "$SSH_INCLUDE"
rm -f "$config_tmp"
if [[ ! -f "$SSH_CONFIG" ]] || ! grep -Fqx "Include $SSH_INCLUDE" "$SSH_CONFIG"; then
  config_tmp="$(mktemp "$SSH_DIR/config.XXXXXX")"
  printf 'Include %s\n' "$SSH_INCLUDE" > "$config_tmp"
  [[ ! -f "$SSH_CONFIG" ]] || cat "$SSH_CONFIG" >> "$config_tmp"
  install -m 0600 "$config_tmp" "$SSH_CONFIG"
  rm -f "$config_tmp"
fi

note 'Publieke SSH-sleutel naar workers kopiëren'
for alias in "${NODE_ALIASES[@]}"; do
  printf '\n%s: voer zo nodig het normale SSH-wachtwoord van deze worker in.\n' "$alias"
  ssh-copy-id -i "$KEY_FILE.pub" -o BatchMode=no "$alias" || die "SSH-sleutel installeren op $alias is mislukt."
  ssh -o BatchMode=yes "$alias" 'true' || die "sleutelaanmelding naar $alias werkt nog niet."
done

note 'Open MPI op cluster001 installeren'
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends build-essential openmpi-bin libopenmpi-dev openssh-client
command -v mpicc >/dev/null 2>&1 || die 'mpicc ontbreekt na installatie van libopenmpi-dev.'
command -v mpirun >/dev/null 2>&1 || die 'mpirun ontbreekt na installatie van openmpi-bin.'

build_dir="$(mktemp -d /tmp/computecluster-mpi-build.XXXXXX)"
trap 'rm -rf -- "$build_dir"' EXIT
mpicc -O3 -std=c11 -Wall -Wextra -Werror -o "$build_dir/mpi-pi" "$SCRIPT_DIR/mpi_pi.c"
install -d -o root -g root -m 0755 "$INSTALL_DIR"
install -o root -g root -m 0755 "$build_dir/mpi-pi" "$INSTALL_DIR/mpi-pi"
install -o root -g root -m 0644 "$SCRIPT_DIR/mpi_pi.c" "$INSTALL_DIR/mpi_pi.c"
install -o root -g root -m 0755 "$SCRIPT_DIR/run.sh" "$INSTALL_DIR/run.sh"

map_tmp="$(mktemp "$STATE_DIR/mpi-users.tsv.XXXXXX")"
host_tmp="$(mktemp "$STATE_DIR/mpi-hostfile.XXXXXX")"
map_hash_tmp="$(mktemp "$STATE_DIR/mpi-inventory.sha256.XXXXXX")"
trap 'rm -rf -- "$build_dir"; rm -f -- "$map_tmp" "$host_tmp" "$map_hash_tmp"' EXIT
printf '# Generated by ComputeCluster lab/mpi/setup.sh\nlocalhost slots=%s\n' "$ROOT_SLOTS" > "$host_tmp"
: > "$map_tmp"

note 'Open MPI op workers installeren'
for i in "${!NODE_IDS[@]}"; do
  id="${NODE_IDS[$i]}" name="${NODE_NAMES[$i]}" ip="${NODE_IPS[$i]}" user="${NODE_USERS[$i]}" alias="${NODE_ALIASES[$i]}"
  remote_tmp="/tmp/computecluster-mpi-pi-$(date +%s)-$$-$id"
  printf '\n%s: MPI-programma klaarzetten en pakketten installeren.\n' "$alias"
  scp -p "$build_dir/mpi-pi" "$alias:$remote_tmp" || die "programma kopiëren naar $alias is mislukt."
  remote_command="
if [ \"\$(id -u)\" -eq 0 ]; then
  DEBIAN_FRONTEND=noninteractive apt-get update &&
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openmpi-bin libopenmpi-dev openssh-client &&
  install -d -o root -g root -m 0755 /opt/computecluster-mpi-lab &&
  install -o root -g root -m 0755 '$remote_tmp' /opt/computecluster-mpi-lab/mpi-pi &&
  rm -f '$remote_tmp'
elif command -v sudo >/dev/null 2>&1; then
  sudo -v && sudo sh -c \"DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openmpi-bin libopenmpi-dev openssh-client && install -d -o root -g root -m 0755 /opt/computecluster-mpi-lab && install -o root -g root -m 0755 '$remote_tmp' /opt/computecluster-mpi-lab/mpi-pi && rm -f '$remote_tmp'\"
elif command -v su >/dev/null 2>&1; then
  su -c \"DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openmpi-bin libopenmpi-dev openssh-client && install -d -o root -g root -m 0755 /opt/computecluster-mpi-lab && install -o root -g root -m 0755 '$remote_tmp' /opt/computecluster-mpi-lab/mpi-pi && rm -f '$remote_tmp'\" root
else
  printf 'FOUT: voer deze stap als root uit, of zorg voor sudo of su.\n' >&2
  exit 127
fi"
  ssh -tt "$alias" "$remote_command" || die "Open MPI installeren op $alias is mislukt."
  remote_slots="$(ssh -o BatchMode=yes "$alias" 'nproc' | tr -d '\r')"
  [[ "$remote_slots" =~ ^[1-9][0-9]*$ ]] || die "kan het aantal CPU-slots van $alias niet bepalen."
  NODE_SLOTS+=("$remote_slots")
  printf '%s\t%s\t%s\t%s\n' "$id" "$name" "$ip" "$user" >> "$map_tmp"
  printf '%s slots=%s\n' "$alias" "$remote_slots" >> "$host_tmp"
  ssh -o BatchMode=yes "$alias" 'command -v mpirun >/dev/null && command -v mpicc >/dev/null' || die "Open MPI is niet beschikbaar op $alias."
done

inventory_fingerprint="$(awk -F '\t' '$4 == "active" {print $1 "\t" $2 "\t" $3}' "$ACTIVE_FILE" | sort -n -k1,1 | sha256sum | awk '{print $1}')"
printf '%s\n' "$inventory_fingerprint" > "$map_hash_tmp"
install -m 0600 "$map_tmp" "$USER_MAP"
install -m 0644 "$host_tmp" "$HOSTFILE"
install -m 0644 "$map_hash_tmp" "$FINGERPRINT_FILE"

wrapper_tmp="$(mktemp /tmp/cluster-mpi-test.XXXXXX)"
cat > "$wrapper_tmp" <<'EOF'
#!/usr/bin/env bash
exec /opt/computecluster-mpi-lab/run.sh "$@"
EOF
install -o root -g root -m 0755 "$wrapper_tmp" /usr/local/bin/cluster-mpi-test
rm -f "$wrapper_tmp"

printf '\nOpen MPI %s geïnstalleerd; hostfile bevat %s machines.\n' "$(mpirun --version | head -n1 | sed 's/^mpirun (Open MPI) //')" "$(( ${#NODE_IDS[@]} + 1 ))"
printf 'De private SSH-sleutel bleef op cluster001. Wachtwoorden zijn niet opgeslagen.\n'
note 'MPI-rekentest starten'
"$INSTALL_DIR/run.sh" "$@"
