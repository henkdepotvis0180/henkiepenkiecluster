#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/clusterctl.sh"

usage() {
  cat <<'EOF'
Gebruik:
  bash deploy-from-root.sh initial4   # root + workers 2 t/m 4
  bash deploy-from-root.sh add4       # bestaande cluster van 4 naar 8

Start dit script als root op cluster001. SSH/SCP naar workers moet werken.
EOF
}

die() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }
note() { printf '\n== %s ==\n' "$*"; }

mode="${1:-}"
[[ $# -eq 1 ]] || { usage; exit 2; }
case "$mode" in
  initial4) worker_start=2; worker_end=4 ;;
  add4) worker_start=5; worker_end=8 ;;
  -h|--help|help) usage; exit 0 ;;
  *) usage; die 'kies initial4 of add4.' ;;
esac

[[ "$EUID" -eq 0 ]] || die 'start dit script in een root-shell op cluster001.'
for tool in ssh scp tailscale awk; do command -v "$tool" >/dev/null 2>&1 || die "$tool ontbreekt op cluster001."; done
[[ -f "$SCRIPT_DIR/install.sh" && -d "$SCRIPT_DIR/templates" ]] || die 'install.sh of templates ontbreekt; pak de volledige ComputeCluster-Tools-map uit.'

root_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
cc_valid_tailscale_ipv4 "$root_ip" || die 'cluster001 heeft geen Tailscale-IP in 100.64.0.0/10; controleer tailscale status.'
root_name="$(cc_local_config node_name 2>/dev/null || hostname -s)"
if [[ "$mode" == 'initial4' ]]; then
  read -r -p "Naam voor root-node [$root_name]: " answer
  root_name="${answer:-$root_name}"
  [[ "$root_name" =~ ^[a-z]([a-z0-9-]{0,30}[a-z0-9])?$ ]] || die 'ongeldige root-naam; gebruik kleine letters, cijfers en streepjes.'
fi

state_dir="${COMPUTECLUSTER_STATE_DIR:-$CC_DEFAULT_STATE_DIR}"
if [[ "$mode" == 'add4' ]]; then
  [[ -f "$state_dir/node.conf" && -f "$state_dir/active.tsv" && -f "$state_dir/nodes.tsv" ]] || die 'add4 vereist een bestaande root-installatie.'
  [[ "$(cc_local_config role 2>/dev/null || true)" == 'root' ]] || die 'deze machine is niet als root-node ingesteld.'
  [[ "$(cc_local_transport)" == 'tailscale' ]] || die 'de bestaande root gebruikt geen Tailscale-transport.'
  [[ "$(cc_local_config p2p_ip 2>/dev/null || true)" == "$root_ip" ]] || die 'het opgeslagen root-Tailscale-IP wijkt af; herstel dat eerst.'
  active_count="$(awk -F '\t' '$4 == "active" {n++} END {print n+0}' "$state_dir/active.tsv")"
  [[ "$active_count" == '4' ]] || die "add4 verwacht precies 4 actieve nodes; gevonden: $active_count."
  active_ids="$(awk -F '\t' '$4 == "active" {print $1}' "$state_dir/active.tsv" | sort -n | tr '\n' ' ' | sed 's/ $//')"
  [[ "$active_ids" == '1 2 3 4' ]] || die "add4 verwacht actieve node-IDs 1 2 3 4; gevonden: $active_ids."
  clusterctl check || die 'de bestaande vier-nodecluster is niet gezond; herstel die eerst.'
fi

declare -a worker_ids worker_names worker_targets worker_ips
for ((node_id=worker_start; node_id<=worker_end; node_id++)); do
  default_name="$(printf 'cluster%03d' "$node_id")"
  default_target="$default_name@$default_name"
  read -r -p "SSH-doel voor worker $node_id [$default_target]: " target
  target="${target:-$default_target}"
  [[ "$target" =~ ^[A-Za-z0-9_][A-Za-z0-9_.@:-]{0,254}$ ]] || die "ongeldig SSH-doel: $target"
  read -r -p "Naam voor worker $node_id [$default_name]: " name
  name="${name:-$default_name}"
  [[ "$name" =~ ^[a-z]([a-z0-9-]{0,30}[a-z0-9])?$ ]] || die "ongeldige worker-naam: $name"
  [[ "$name" != "$root_name" ]] || die "worker-naam $name is gelijk aan de root-naam."
  worker_ids+=("$node_id")
  worker_names+=("$name")
  worker_targets+=("$target")
done

for ((index=0; index<${#worker_ids[@]}; index++)); do
  for ((other=0; other<index; other++)); do
    [[ "${worker_targets[index]}" != "${worker_targets[other]}" ]] || die 'gebruik voor iedere worker een uniek SSH-doel.'
    [[ "${worker_names[index]}" != "${worker_names[other]}" ]] || die 'gebruik voor iedere worker een unieke naam.'
  done
done

note 'Tailscale-adressen van workers ophalen'
for target in "${worker_targets[@]}"; do
  printf 'SSH %s ...\n' "$target"
  output="$(ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=30 "$target" 'tailscale ip -4' 2>&1)" || die "SSH/Tailscale-query op $target mislukt: $output. Gebruik zo nodig een root-SSH-doel."
  ip="$(printf '%s\n' "$output" | tr -d '\r' | awk '/^100\./ {print; exit}')"
  cc_valid_tailscale_ipv4 "$ip" || die "$target gaf geen geldig Tailscale-IP terug: ${output//$'\n'/ }"
  [[ "$ip" != "$root_ip" ]] || die "$target heeft hetzelfde Tailscale-IP als cluster001."
  for existing_ip in "${worker_ips[@]}"; do [[ "$ip" != "$existing_ip" ]] || die "dubbel Tailscale-IP: $ip"; done
  worker_ips+=("$ip")
done

nodes_file="$state_dir/nodes.tsv"
if [[ -f "$nodes_file" ]]; then
  for ((index=0; index<${#worker_ids[@]}; index++)); do
    node_id="${worker_ids[index]}"
    name="${worker_names[index]}"
    ip="${worker_ips[index]}"
    existing="$(awk -F '\t' -v id="$node_id" '$1 == id {print $2 "\t" $3 "\t" $4; exit}' "$nodes_file")"
    if [[ -n "$existing" ]]; then
      IFS=$'\t' read -r existing_name existing_ip existing_state <<< "$existing"
      [[ "$existing_name" == "$name" && "$existing_ip" == "$ip" && "$existing_state" != 'pending_remove' ]] || \
        die "inventarisconflict voor node $node_id; los die eerst op voordat workers worden geïnstalleerd."
    elif awk -F '\t' -v id="$node_id" -v wanted_name="$name" -v wanted_ip="$ip" \
      '$1 != id && ($2 == wanted_name || $3 == wanted_ip) {found=1} END {exit !found}' "$nodes_file"; then
      die "naam $name of IP $ip is al aan een andere node gekoppeld; inventaris niet gewijzigd."
    fi
  done
fi

printf '\nRoot: %s (%s)\n' "$root_name" "$root_ip"
for ((index=0; index<${#worker_ids[@]}; index++)); do
  printf 'Worker %s: %s (%s) via %s\n' \
    "${worker_ids[index]}" "${worker_names[index]}" "${worker_ips[index]}" "${worker_targets[index]}"
done
if [[ "$mode" == 'initial4' ]]; then
  printf '\nDit installeert Distributed Llama op vier machines; bouwen/modeldownload kunnen lang duren.\n'
else
  printf '\nDit voegt vier workers toe aan de bestaande vier-nodecluster.\n'
fi
read -r -p 'Typ START om door te gaan: ' answer
[[ "$answer" == 'START' ]] || { printf 'Afgebroken; er zijn nog geen clusterwijzigingen uitgevoerd.\n'; exit 0; }

copy_tools_to_worker() {
  local target="$1"
  ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=30 "$target" 'mkdir -p "$HOME/computecluster-tools"' || die "kan geen stagingmap maken op $target."
  scp -r -o ServerAliveInterval=30 -o ServerAliveCountMax=30 \
    "$SCRIPT_DIR/clusterctl.sh" \
    "$SCRIPT_DIR/health_server.py" \
    "$SCRIPT_DIR/install.sh" \
    "$SCRIPT_DIR/os-support.sh" \
    "$SCRIPT_DIR/templates" \
    "$target:computecluster-tools/" || die "kopiëren van ComputeCluster-tools naar $target mislukt."
}

remote_install_worker() {
  local target="$1" node_id="$2" name="$3" root_ip="$4" remote_command
  remote_command="install_script=\"\$HOME/computecluster-tools/install.sh\"; if [ \"\$(id -u)\" -eq 0 ]; then bash \"\$install_script\" --role worker --transport tailscale --node-id $node_id --node-name $name --root-ip $root_ip; elif command -v sudo >/dev/null 2>&1 && sudo -v; then sudo bash \"\$install_script\" --role worker --transport tailscale --node-id $node_id --node-name $name --root-ip $root_ip; elif command -v su >/dev/null 2>&1; then su -c \"bash '\$install_script' --role worker --transport tailscale --node-id $node_id --node-name $name --root-ip $root_ip\" root; else printf 'FOUT: voer de installatie uit als root, of zorg voor sudo of su.\\n' >&2; exit 127; fi"
  ssh -tt -o ServerAliveInterval=30 -o ServerAliveCountMax=30 "$target" "$remote_command" || die "installatie op $target is mislukt."
}

note 'Root installeren of controleren'
if [[ "$mode" == 'initial4' ]]; then
  if [[ -f "$state_dir/node.conf" ]]; then
    [[ "$(cc_local_config transport 2>/dev/null || printf 'nic2')" == 'tailscale' ]] || die 'cluster001 is al met een ander transport ingericht; niets overschreven.'
    [[ "$(cc_local_config role 2>/dev/null || true)" == 'root' && "$(cc_local_config node_id 2>/dev/null || true)" == '1' ]] || die 'bestaande node.conf is geen root-node; niets overschreven.'
    [[ "$(cc_local_config node_name 2>/dev/null || true)" == "$root_name" ]] || die 'root-naam wijkt af van node.conf; niets overschreven.'
    [[ "$(cc_local_config p2p_ip 2>/dev/null || true)" == "$root_ip" ]] || die 'opgeslagen root-IP wijkt af van tailscale ip -4; niets overschreven.'
    if clusterctl check; then
      printf 'Root is al gezond ingericht; installatie overgeslagen.\n'
    else
      bash "$SCRIPT_DIR/install.sh" --role root --transport tailscale --node-id 1 --node-name "$root_name" --p2p-ip "$root_ip"
    fi
  else
    bash "$SCRIPT_DIR/install.sh" --role root --transport tailscale --node-id 1 --node-name "$root_name" --p2p-ip "$root_ip"
  fi
fi

note 'Workers kopiëren en installeren'
for ((index=0; index<${#worker_ids[@]}; index++)); do
  target="${worker_targets[index]}"
  node_id="${worker_ids[index]}"
  name="${worker_names[index]}"
  ip="${worker_ips[index]}"
  printf '\nWorker %s (%s, %s)\n' "$node_id" "$name" "$ip"
  copy_tools_to_worker "$target"
  remote_install_worker "$target" "$node_id" "$name" "$root_ip"
done

note 'Workers op root registreren'
[[ -f "$nodes_file" ]] || die "root-inventaris ontbreekt: $nodes_file"
for ((index=0; index<${#worker_ids[@]}; index++)); do
  node_id="${worker_ids[index]}"
  name="${worker_names[index]}"
  ip="${worker_ips[index]}"
  existing="$(awk -F '\t' -v id="$node_id" '$1 == id {print $2 "\t" $3 "\t" $4; exit}' "$nodes_file")"
  if [[ -n "$existing" ]]; then
    IFS=$'\t' read -r existing_name existing_ip existing_state <<< "$existing"
    [[ "$existing_name" == "$name" && "$existing_ip" == "$ip" && "$existing_state" != 'pending_remove' ]] || die "node-ID $node_id bestaat al met andere naam/IP/status; inventaris niet gewijzigd."
    printf 'Node %s staat al geregistreerd; behouden.\n' "$node_id"
    continue
  fi
  if awk -F '\t' -v id="$node_id" -v wanted_name="$name" -v wanted_ip="$ip" \
    '$1 != id && ($2 == wanted_name || $3 == wanted_ip) {found=1} END {exit !found}' "$nodes_file"; then
    die "naam $name of IP $ip is al aan een andere node gekoppeld."
  fi
  clusterctl add-node --id "$node_id" --name "$name" --ip "$ip"
done

clusterctl apply
clusterctl check
printf '\nKlaar: cluster heeft nu %s actieve machines. Gebruik `clusterctl chat` of `clusterctl infer`.\n' \
  "$(awk -F '\t' '$4 == "active" {n++} END {print n+0}' "$state_dir/active.tsv")"
