#!/usr/bin/env bash
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STATE_DIR="${COMPUTECLUSTER_STATE_DIR:-/etc/computecluster}"
SLURM_STATE_DIR="$STATE_DIR/slurm"
ACTIVE_FILE="$STATE_DIR/active.tsv"
JOB_USER_FILE="$SLURM_STATE_DIR/job-user.conf"
MPI_BIN=/opt/computecluster-mpi-lab/mpi-pi
STEPS=100000000
MODE=one-per-node
RANKS_PER_NODE=1

die() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }
cfg() { awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$1"; }
positive_integer() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

usage() {
  cat <<'EOF'
Gebruik: cluster-slurm-mpi-test [--all-cores | --ranks-per-node N] [--steps N]

Standaard draait één MPI-rank per actieve node.
  --all-cores                 gebruik één rank per Slurm-CPU-thread op alle nodes
  --ranks-per-node N          gebruik N ranks op iedere actieve node
  --steps N                   aantal pi-integratiestappen (standaard 100000000)
  -h, --help                  toon deze hulp
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --steps)
      (( $# >= 2 )) || die '--steps verwacht een positief geheel getal.'
      positive_integer "$2" || die '--steps verwacht een positief geheel getal.'
      STEPS="$2"; shift 2 ;;
    --all-cores)
      [[ "$MODE" == one-per-node ]] || die 'kies --all-cores of --ranks-per-node, niet allebei.'
      MODE=all-cores; shift ;;
    --ranks-per-node)
      (( $# >= 2 )) || die '--ranks-per-node verwacht een positief geheel getal.'
      positive_integer "$2" || die '--ranks-per-node verwacht een positief geheel getal.'
      [[ "$MODE" == one-per-node ]] || die 'kies --all-cores of --ranks-per-node, niet allebei.'
      MODE=per-node; RANKS_PER_NODE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "onbekende optie: $1" ;;
  esac
done

[[ "$EUID" -eq 0 ]] || die 'voer deze opdracht uit als root op cluster001; de berekening zelf draait als clusterjob.'
[[ -f "$ACTIVE_FILE" && -f "$JOB_USER_FILE" && -f "$SLURM_STATE_DIR/managed-by-computecluster" ]] \
  || die 'Slurm of de actieve ComputeCluster-inventaris ontbreekt; voer eerst bash lab/slurm/setup.sh uit.'
[[ -x "$MPI_BIN" ]] || die 'MPI-pi-programma ontbreekt; voer bash lab/mpi/setup.sh uit.'
for tool in awk grep runuser sinfo srun scontrol timeout; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool ontbreekt op cluster001."
done

JOB_USER="$(cfg "$JOB_USER_FILE" username)"
JOB_UID="$(cfg "$JOB_USER_FILE" uid)"
JOB_GID="$(cfg "$JOB_USER_FILE" gid)"
[[ "$JOB_USER" == clusterjob && "$JOB_UID" =~ ^[0-9]{4,5}$ && "$JOB_GID" =~ ^[0-9]{4,5}$ ]] \
  || die "ongeldige clusterjob-configuratie: $JOB_USER_FILE"
[[ "$(id -u "$JOB_USER")" == "$JOB_UID" && "$(id -g "$JOB_USER")" == "$JOB_GID" ]] \
  || die 'clusterjob UID/GID wijkt af van de opgeslagen Slurm-configuratie.'

declare -a NODE_NAMES=() TASK_HOSTS=()
declare -A ACTIVE_NODE=() AVAILABLE_CPUS=() NODE_STATE=()
while IFS=$'\t' read -r id name ip_addr state extra || [[ -n "${id:-}${name:-}${ip_addr:-}${state:-}${extra:-}" ]]; do
  [[ "${state:-}" == active ]] || continue
  [[ -z "${extra:-}" && "${id:-}" =~ ^[0-9]{1,3}$ && "$name" =~ ^[a-z]([a-z0-9-]{0,30}[a-z0-9])?$ ]] \
    || die 'active.tsv bevat een ongeldige actieve regel.'
  [[ -z "${ACTIVE_NODE[$name]+x}" ]] || die "dubbele actieve node in active.tsv: $name"
  ACTIVE_NODE[$name]=1
  NODE_NAMES+=("$name")
done < "$ACTIVE_FILE"
(( ${#NODE_NAMES[@]} >= 2 )) || die 'active.tsv moet cluster001 en minstens één worker bevatten.'

node_status="$(sinfo -N -h -o '%N|%c|%T')" || die 'sinfo kan de Slurm-node-inventaris niet uitlezen.'
while IFS='|' read -r name cpus state; do
  [[ -n "${name:-}" && -n "${cpus:-}" ]] || continue
  [[ -n "${ACTIVE_NODE[$name]+x}" ]] || continue
  [[ "$cpus" =~ ^[1-9][0-9]*$ ]] || die "Slurm meldt een ongeldig CPU-aantal voor $name: $cpus"
  AVAILABLE_CPUS[$name]="$cpus"
  NODE_STATE[$name]="$state"
done <<< "$node_status"

TOTAL_CPUS=0
for name in "${NODE_NAMES[@]}"; do
  [[ -n "${AVAILABLE_CPUS[$name]:-}" ]] || die "Slurm ziet actieve node $name niet; controleer met sinfo -N -l."
  [[ "${NODE_STATE[$name]}" == idle ]] || die "node $name heeft Slurm-status '${NODE_STATE[$name]}'; wacht tot alle clusterjobs klaar zijn."
  if [[ "$MODE" == per-node ]] && (( AVAILABLE_CPUS[$name] < RANKS_PER_NODE )); then
    die "$name heeft ${AVAILABLE_CPUS[$name]} CPU-threads; gevraagd: $RANKS_PER_NODE ranks."
  fi
  TOTAL_CPUS=$(( TOTAL_CPUS + AVAILABLE_CPUS[$name] ))
done

case "$MODE" in
  one-per-node)
    PROCESS_COUNT="${#NODE_NAMES[@]}"
    for name in "${NODE_NAMES[@]}"; do TASK_HOSTS+=("$name"); done
    ;;
  all-cores)
    PROCESS_COUNT="$TOTAL_CPUS"
    for name in "${NODE_NAMES[@]}"; do
      for ((rank=0; rank<AVAILABLE_CPUS[$name]; rank++)); do TASK_HOSTS+=("$name"); done
    done
    ;;
  per-node)
    PROCESS_COUNT=$(( ${#NODE_NAMES[@]} * RANKS_PER_NODE ))
    for name in "${NODE_NAMES[@]}"; do
      for ((rank=0; rank<RANKS_PER_NODE; rank++)); do TASK_HOSTS+=("$name"); done
    done
    ;;
esac

MPI_TYPES="$(runuser -u "$JOB_USER" -- /usr/bin/srun --mpi=list 2>&1 || true)"
if grep -qw 'pmix_v5' <<< "$MPI_TYPES"; then
  MPI_TYPE=pmix_v5
elif grep -qw 'pmix' <<< "$MPI_TYPES"; then
  MPI_TYPE=pmix
else
  printf 'Beschikbare Slurm-MPI-plugins:\n%s\n' "$MPI_TYPES" >&2
  die 'Slurm heeft geen PMIx-plugin beschikbaar; MPI wordt niet gestart.'
fi

TASK_HOSTLIST="$(IFS=,; printf '%s' "${TASK_HOSTS[*]}")"
printf '\nSlurm/MPI-rekentest: %s machines, %s processen, %s iteraties, PMIx=%s\n' \
  "${#NODE_NAMES[@]}" "$PROCESS_COUNT" "$STEPS" "$MPI_TYPE"
printf 'Slurm verdeelt en reserveert de CPU-resources; taakverdeling: %s\n' "$MODE"
printf 'Open MPI-verkeer gebruikt tailscale0.\n'
printf 'Llama-worker-services kunnen de CPU-belasting beïnvloeden; stop ze eerst als je alleen de rekentest wilt meten.\n\n'

set +e
timeout --signal=INT --kill-after=15 "${COMPUTECLUSTER_SLURM_TIMEOUT:-600}" \
  runuser -u "$JOB_USER" -- env HOME=/home/clusterjob USER=clusterjob LOGNAME=clusterjob \
  OMPI_MCA_btl_tcp_if_include=tailscale0 OMPI_MCA_btl_tcp_disable_family=6 \
  PRTE_MCA_oob_tcp_if_include=tailscale0 \
  /usr/bin/srun --partition=compute --mpi="$MPI_TYPE" --nodes="${#NODE_NAMES[@]}" \
  --ntasks="$PROCESS_COUNT" --nodelist="$TASK_HOSTLIST" --distribution=arbitrary \
  --cpu-bind=threads --time=00:10:00 "$MPI_BIN" "$STEPS"
status=$?
set -e
if (( status == 124 || status == 137 )); then
  die 'de Slurm-MPI-test liep langer dan de ingestelde tijdslimiet.'
fi
exit "$status"

