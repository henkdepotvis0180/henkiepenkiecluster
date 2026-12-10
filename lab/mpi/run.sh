#!/usr/bin/env bash
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STATE_DIR="${COMPUTECLUSTER_STATE_DIR:-/etc/computecluster}"
INSTALL_DIR="/opt/computecluster-mpi-lab"
HOSTFILE="$STATE_DIR/mpi-hostfile"
ACTIVE_FILE="$STATE_DIR/active.tsv"
FINGERPRINT_FILE="$STATE_DIR/mpi-inventory.sha256"
MPI_BIN="$INSTALL_DIR/mpi-pi"
STEPS=100000000
MODE=one-per-node
RANKS_PER_NODE=1
BIND_TO=core

usage() {
  cat <<'EOF'
Gebruik: cluster-mpi-test [--steps AANTAL] [--all-cores | --ranks-per-node AANTAL]

Standaard draait één MPI-proces op elke actieve machine.
  --all-cores                 gebruik alle logische CPU-threads uit het hostbestand
  --ranks-per-node AANTAL     gebruik hetzelfde aantal processen per machine
  --steps AANTAL              totaal aantal pi-integratiestappen (standaard 100000000)
  -h, --help                  toon deze hulp
EOF
}
die() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }
positive_integer() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

[[ "$EUID" -eq 0 ]] || die 'voer cluster-mpi-test uit vanuit een root-shell op cluster001.'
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

[[ -x "$MPI_BIN" && -f "$HOSTFILE" && -f "$ACTIVE_FILE" && -f "$FINGERPRINT_FILE" ]] || die 'MPI-installatie of hostfile ontbreekt; voer bash lab/mpi/setup.sh opnieuw uit.'
command -v mpirun >/dev/null 2>&1 || die 'mpirun ontbreekt op cluster001.'
command -v sha256sum >/dev/null 2>&1 || die 'sha256sum ontbreekt.'
command -v timeout >/dev/null 2>&1 || die 'timeout ontbreekt op cluster001.'
[[ "$(awk -F= '$1 == "role" {print $2; exit}' "$STATE_DIR/node.conf" 2>/dev/null || true)" == root ]] || die 'deze machine is niet als root-node ingesteld.'
[[ "$(awk -F= '$1 == "transport" {print $2; exit}' "$STATE_DIR/node.conf" 2>/dev/null || true)" == tailscale ]] || die 'MPI-test is ingesteld voor Tailscale, maar node.conf gebruikt een ander transport.'

expected_fingerprint="$(cat "$FINGERPRINT_FILE")"
current_fingerprint="$(awk -F '\t' '$4 == "active" {print $1 "\t" $2 "\t" $3}' "$ACTIVE_FILE" | sort -n -k1,1 | sha256sum | awk '{print $1}')"
[[ "$expected_fingerprint" == "$current_fingerprint" ]] || die 'actieve machines zijn gewijzigd; voer bash lab/mpi/setup.sh opnieuw uit om de hostfile bij te werken.'

HOST_COUNT=0
TOTAL_SLOTS=0
while read -r host slots extra; do
  [[ -n "${host:-}" && "$host" != \#* ]] || continue
  [[ -z "${extra:-}" && "${slots:-}" =~ ^slots=([1-9][0-9]*)$ ]] || die "ongeldige regel in $HOSTFILE: $host ${slots:-}"
  slot_count="${BASH_REMATCH[1]}"
  (( HOST_COUNT += 1 ))
  (( TOTAL_SLOTS += slot_count ))
  if [[ "$MODE" == per-node ]] && (( slot_count < RANKS_PER_NODE )); then
    die "$host heeft maar $slot_count CPU-slots; gevraagd: $RANKS_PER_NODE."
  fi
done < "$HOSTFILE"
(( HOST_COUNT >= 2 )) || die 'hostfile moet cluster001 en minstens één worker bevatten.'

if command -v clusterctl >/dev/null 2>&1; then
  clusterctl check || die 'clusterctl check is niet gezond; MPI wordt niet gestart.'
fi

case "$MODE" in
  one-per-node) PROCESS_COUNT="$HOST_COUNT"; MAP_BY='ppr:1:node' ;;
  all-cores)
    PROCESS_COUNT="$TOTAL_SLOTS"
    MAP_BY='hwthread:hwtcpus'
    BIND_TO=hwthread
    ;;
  per-node) PROCESS_COUNT="$(( HOST_COUNT * RANKS_PER_NODE ))"; MAP_BY="ppr:${RANKS_PER_NODE}:node" ;;
esac

printf '\nMPI-rekentest: %s machines, %s processen, %s iteraties, interface tailscale0\n' "$HOST_COUNT" "$PROCESS_COUNT" "$STEPS"
printf 'Open MPI start de worker-daemons vanaf cluster001; er wordt geen private sleutel naar workers gekopieerd.\n\n'
export OMPI_ALLOW_RUN_AS_ROOT=1
export OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1
set +e
timeout --signal=INT --kill-after=15 "${COMPUTECLUSTER_MPI_TIMEOUT:-600}" \
  mpirun --allow-run-as-root \
  --hostfile "$HOSTFILE" \
  --np "$PROCESS_COUNT" \
  --map-by "$MAP_BY" \
  --bind-to "$BIND_TO" \
  --mca btl_tcp_if_include tailscale0 \
  --mca btl_tcp_disable_family 6 \
  --prtemca oob_tcp_if_include tailscale0 \
  --prtemca plm ssh \
  --prtemca plm_ssh_no_tree_spawn 1 \
  "$MPI_BIN" "$STEPS"
mpi_status=$?
set -e
if (( mpi_status == 124 || mpi_status == 137 )); then
  die 'MPI duurde langer dan de tijdslimiet; controleer netwerk/firewall of verhoog COMPUTECLUSTER_MPI_TIMEOUT.'
fi
exit "$mpi_status"
