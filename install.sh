#!/usr/bin/env bash
set -Eeuo pipefail

DIST_LLAMA_TAG="v0.17.0"
UPSTREAM_URL="https://github.com/b4rtaz/distributed-llama.git"
APP_DIR="${COMPUTECLUSTER_APP_DIR:-/opt/computecluster}"
RUNTIME_DIR="${COMPUTECLUSTER_RUNTIME_DIR:-/opt/computecluster/distributed-llama}"
STATE_DIR="${COMPUTECLUSTER_STATE_DIR:-/etc/computecluster}"
DATA_DIR="${COMPUTECLUSTER_DATA_DIR:-/var/lib/computecluster/models}"
DEFAULT_SUBNET="10.10.10.0/24"
DEFAULT_MODEL="qwen3_1.7b_q40"
WORKER_PORT=9999
API_PORT=9998
HEALTH_PORT=9997
FIREWALL_LOADER='/usr/local/sbin/computecluster-firewall-load'
NFTABLES_CONF='/etc/nftables.conf'
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/clusterctl.sh"
source "$SCRIPT_DIR/os-support.sh"
# Resolve the distro-specific networkd filename for uninstall and fresh installs.
cc_detect_supported_os >/dev/null 2>&1 || true

cc_fail() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }
cc_note() { printf '\n== %s ==\n' "$*"; }
cc_backup_managed_file() {
  local destination="${1:?destination required}" key="${2:?backup key required}"
  if [[ -e "$STATE_DIR/backups/$key.original" || -e "$STATE_DIR/backups/$key.created" ]]; then return 0; fi
  if [[ -e "$destination" ]]; then cp -a "$destination" "$STATE_DIR/backups/$key.original"; else : > "$STATE_DIR/backups/$key.created"; fi
}
cc_restore_managed_file() {
  local destination="${1:?destination required}" key="${2:?backup key required}"
  if [[ -e "$STATE_DIR/backups/$key.original" ]]; then cp -a "$STATE_DIR/backups/$key.original" "$destination"
  elif [[ -e "$STATE_DIR/backups/$key.created" ]]; then rm -f "$destination"
  fi
}
cc_verify_managed_file() {
  local destination="${1:?destination required}" key="${2:?backup key required}"
  if [[ -e "$STATE_DIR/backups/$key.original" ]]; then
    [[ -e "$destination" ]] && cmp -s -- "$STATE_DIR/backups/$key.original" "$destination" || cc_fail "oorspronkelijk bestand $destination kon niet worden geverifieerd."
  elif [[ -e "$STATE_DIR/backups/$key.created" ]]; then
    [[ ! -e "$destination" ]] || cc_fail "door ComputeCluster gemaakt bestand $destination bleef na herstel bestaan."
  fi
}
cc_add_nftables_include() {
  local include_line='include "/etc/computecluster/firewall.nft"' count tmp
  [[ -f "$NFTABLES_CONF" ]] || cc_fail "$NFTABLES_CONF ontbreekt; ComputeCluster-firewall kan niet veilig aan nftables worden gekoppeld."
  count="$(grep -Fxc -- "$include_line" "$NFTABLES_CONF" || true)"
  [[ "$count" =~ ^[0-9]+$ ]] || cc_fail "aantal ComputeCluster-includes in $NFTABLES_CONF kon niet worden bepaald."
  (( count <= 1 )) || cc_fail "$NFTABLES_CONF bevat de ComputeCluster-firewall meerdere keren."
  if [[ ! -e "$STATE_DIR/backups/nftables-config.original" && ! -e "$STATE_DIR/backups/nftables-config.created" ]]; then
    (( count == 0 )) || cc_fail "$NFTABLES_CONF bevat al een niet-beheerde ComputeCluster-include; bestand wordt niet aangepast."
    cc_backup_managed_file "$NFTABLES_CONF" nftables-config
  fi
  if (( count == 0 )); then
    tmp="$NFTABLES_CONF.tmp.$$"
    cp -a -- "$NFTABLES_CONF" "$tmp"
    printf '\n%s\n' "$include_line" >> "$tmp"
    nft -c -f "$tmp" || { rm -f -- "$tmp"; cc_fail 'de samengevoegde nftables-configuratie is ongeldig; het actieve bestand is ongewijzigd.'; }
    mv -f -- "$tmp" "$NFTABLES_CONF"
  else
    nft -c -f "$NFTABLES_CONF" || cc_fail 'de bestaande nftables-configuratie is ongeldig; workers worden niet gestart.'
  fi
}
cc_remove_nftables_include() {
  local include_line='include "/etc/computecluster/firewall.nft"' count tmp grep_status
  [[ -e "$STATE_DIR/backups/nftables-config.original" || -e "$STATE_DIR/backups/nftables-config.created" ]] || return 0
  [[ -f "$NFTABLES_CONF" ]] || cc_fail "$NFTABLES_CONF ontbreekt; herstel gestopt en configuratie is bewaard in $STATE_DIR."
  count="$(grep -Fxc -- "$include_line" "$NFTABLES_CONF" || true)"
  [[ "$count" =~ ^[0-9]+$ ]] || cc_fail "aantal ComputeCluster-includes in $NFTABLES_CONF kon niet worden bepaald."
  (( count <= 1 )) || cc_fail "$NFTABLES_CONF bevat meerdere ComputeCluster-includes; configuratie is bewaard in $STATE_DIR."
  if (( count == 1 )); then
    tmp="$NFTABLES_CONF.tmp.$$"
    cp -a -- "$NFTABLES_CONF" "$tmp"
    awk -v line="$include_line" '$0 != line {print}' "$NFTABLES_CONF" > "$tmp"
    mv -f -- "$tmp" "$NFTABLES_CONF"
  fi
  if grep -Fqx -- "$include_line" "$NFTABLES_CONF"; then
    cc_fail "ComputeCluster-include staat na herstel nog in $NFTABLES_CONF."
  else
    grep_status=$?
    (( grep_status == 1 )) || cc_fail "ComputeCluster-include kon in $NFTABLES_CONF niet worden gecontroleerd."
  fi
  return 0
}
cc_record_unit_state() {
  local unit="${1:?unit required}" key="${2:?backup key required}"
  [[ ! -e "$STATE_DIR/backups/$key.state-recorded" ]] || return 0
  : > "$STATE_DIR/backups/$key.state-recorded" || return 1
  if systemctl is-active --quiet "$unit"; then : > "$STATE_DIR/backups/$key.was-active" || return 1; fi
  if [[ "$(systemctl is-enabled "$unit" 2>/dev/null || true)" == 'enabled' ]]; then : > "$STATE_DIR/backups/$key.was-enabled" || return 1; fi
  return 0
}
cc_restore_unit_state() {
  local unit="${1:?unit required}" key="${2:?backup key required}"
  [[ -f "$STATE_DIR/backups/$key.state-recorded" ]] || return 0
  if [[ -f "$STATE_DIR/backups/$key.was-enabled" ]]; then systemctl enable "$unit" || cc_fail "oorspronkelijke enabled-status van $unit kon niet worden hersteld."; else systemctl disable "$unit" >/dev/null 2>&1 || true; fi
  if [[ -f "$STATE_DIR/backups/$key.was-active" ]]; then systemctl start "$unit" || cc_fail "oorspronkelijke actieve status van $unit kon niet worden hersteld."; else systemctl stop "$unit" >/dev/null 2>&1 || true; fi
  if [[ -f "$STATE_DIR/backups/$key.was-enabled" ]]; then
    systemctl is-enabled --quiet "$unit" || cc_fail "oorspronkelijke enabled-status van $unit kon niet worden geverifieerd."
  else
    systemctl is-enabled --quiet "$unit" && cc_fail "$unit bleef enabled terwijl de oorspronkelijke status dat niet was." || true
  fi
  if [[ -f "$STATE_DIR/backups/$key.was-active" ]]; then
    systemctl is-active --quiet "$unit" || cc_fail "oorspronkelijke actieve status van $unit kon niet worden geverifieerd."
  else
    systemctl is-active --quiet "$unit" && cc_fail "$unit bleef actief terwijl de oorspronkelijke status dat niet was." || true
  fi
}
cc_on_error() {
  local status=$? line="${1:-unknown}"
  trap - ERR
  printf 'FOUT: installatieopdracht mislukt rond regel %s (exitcode %s). Log: /var/log/computecluster-setup.log\n' "$line" "$status" >&2
  if command -v dialog >/dev/null 2>&1; then
    dialog --title 'ComputeCluster installatie mislukt' --msgbox "Een installatieopdracht is mislukt rond regel $line (exitcode $status). Het besturingssysteem blijft staan. Controleer het logbestand en voer setup-cluster.sh opnieuw uit als de oorzaak is opgelost. Log: /var/log/computecluster-setup.log" 12 78 || true
  fi
  exit "$status"
}
trap 'cc_on_error "$LINENO"' ERR

cc_usage() {
  cat <<'EOF'
Gebruik:
  sudo ./install.sh --role root --node-id 1 --node-name NAAM --p2p-if IFACE [--p2p-ip IPV4] [--subnet IPV4/24] [--threads N]
  sudo ./install.sh --role worker --node-id N --node-name NAAM --p2p-if IFACE --root-ip IPV4 [--p2p-ip IPV4] [--subnet IPV4/24] [--threads N]
  sudo ./install.sh --role root --transport tailscale --node-id 1 --node-name NAAM [--threads N]
  sudo ./install.sh --role worker --transport tailscale --node-id N --node-name NAAM --root-ip TAILSCALE-IP [--threads N]
  sudo ./install.sh --uninstall

De eerste-startwizard roept dit script automatisch aan. Zonder --transport blijft
de bestaande NIC 2-modus actief. Tailscale moet in tailscale-modus al zijn
geïnstalleerd en aangemeld; ComputeCluster wijzigt tailscale0 niet.
EOF
}

cc_valid_host() { [[ "${1:-}" =~ ^[a-z]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; }
cc_valid_iface() { [[ "${1:-}" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]; }
cc_valid_port() { [[ "${1:-}" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
cc_ipv4_number() {
  local a b c d
  cc_valid_ipv4 "${1:-}" || return 1
  IFS=. read -r a b c d <<< "$1"
  printf '%u\n' "$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))"
}
cc_route_overlaps_subnet24() {
  local route="${1:-}" route_ip route_prefix wanted_ip wanted_prefix
  local route_number wanted_number compare_prefix mask
  [[ "$route" != 'default' && -n "$route" ]] || return 1
  if [[ "$route" == */* ]]; then route_ip="${route%/*}"; route_prefix="${route#*/}"; else route_ip="$route"; route_prefix=32; fi
  [[ "$route_prefix" =~ ^[0-9]{1,2}$ ]] && (( 10#$route_prefix <= 32 )) || return 1
  (( 10#$route_prefix > 0 )) || return 1
  wanted_ip="${subnet%/*}"
  wanted_prefix="${subnet#*/}"
  route_number="$(cc_ipv4_number "$route_ip")" || return 1
  wanted_number="$(cc_ipv4_number "$wanted_ip")" || return 1
  compare_prefix=$((10#$route_prefix < 10#$wanted_prefix ? 10#$route_prefix : 10#$wanted_prefix))
  mask=$((0xffffffff << (32 - compare_prefix) & 0xffffffff))
  (( (route_number & mask) == (wanted_number & mask) ))
}

cc_physical_cores() {
  local count
  if command -v lscpu >/dev/null 2>&1; then
    count="$(lscpu -p=CORE,SOCKET 2>/dev/null | awk -F, '!/^#/ {print $1 "," $2}' | sort -u | wc -l | tr -d ' ')"
  else
    count=0
  fi
  if [[ ! "$count" =~ ^[0-9]+$ ]] || (( count < 1 )); then count="$(nproc 2>/dev/null || printf '1')"; fi
  printf '%s\n' "$count"
}

cc_uninstall() {
  [[ "$EUID" -eq 0 ]] || cc_fail 'voer dit commando uit als root of met sudo.'
  [[ -f "$STATE_DIR/node.conf" ]] || cc_fail "geen ComputeCluster node.conf gevonden in $STATE_DIR."
  local transport p2p_if p2p_ip role api_port api_lock_fd listener_output network_file='' network_basename='' network_backup='' network_owned firewall_owned worker_owned health_owned
  transport="$(cc_config_get "$STATE_DIR/node.conf" transport 2>/dev/null || printf 'nic2')"
  p2p_if="$(cc_config_get "$STATE_DIR/node.conf" p2p_if 2>/dev/null || true)"
  p2p_ip="$(cc_config_get "$STATE_DIR/node.conf" p2p_ip 2>/dev/null || true)"
  role="$(cc_config_get "$STATE_DIR/node.conf" role 2>/dev/null || true)"
  api_port="$(cc_config_get "$STATE_DIR/node.conf" api_port 2>/dev/null || printf '%s' "$API_PORT")"
  p2p_ip="${p2p_ip%/*}"
  case "$transport" in
    nic2)
      cc_valid_iface "$p2p_if" || cc_fail 'node.conf bevat geen geldige P2P-interface; deconfiguratie is gestopt.'
      cc_valid_ipv4 "$p2p_ip" || cc_fail 'node.conf bevat geen geldig P2P-IP; deconfiguratie is gestopt.'
      network_basename="$(cc_resolve_network_basename)" || cc_fail 'ComputeCluster bevat een ongeldige networkd-bestandsnaam; herstel is gestopt.'
      network_file="/etc/systemd/network/$network_basename"
      network_backup="$STATE_DIR/backups/$network_basename"
      network_owned=0
      [[ -f "$network_backup" || -f "$STATE_DIR/backups/p2p-file-created" ]] && network_owned=1
      ;;
    tailscale)
      [[ "$p2p_if" == 'tailscale0' ]] || cc_fail 'Tailscale-node.conf verwijst niet naar tailscale0; herstel is gestopt.'
      cc_valid_tailscale_ipv4 "$p2p_ip" || cc_fail 'node.conf bevat geen geldig Tailscale-IP; deconfiguratie is gestopt.'
      network_owned=0
      ;;
    *) cc_fail "onbekend transport '$transport' in node.conf; herstel is gestopt." ;;
  esac
  cc_valid_port "$api_port" || cc_fail 'node.conf bevat geen geldige API-poort; deconfiguratie is gestopt.'
  if [[ "$role" == 'root' ]]; then
    command -v flock >/dev/null 2>&1 || cc_fail 'flock ontbreekt; uninstall wordt niet uitgevoerd zonder API-schrijverslot.'
    exec {api_lock_fd}> "$STATE_DIR/.api.lock" || cc_fail 'API-lock kon niet worden geopend.'
    flock -n -x "$api_lock_fd" || cc_fail 'de clusterctl api-server draait nog; stop die met Ctrl+C in diens terminal en start --uninstall opnieuw.'
    if command -v ss >/dev/null 2>&1; then
      listener_output="$(ss -H -ltn "sport = :$api_port" 2>/dev/null || true)"
      if awk -v expected="$p2p_ip:$api_port" -v port="$api_port" '$4 == expected || $4 == "0.0.0.0:" port || $4 == "*:" port || $4 == "[::]:" port {found=1} END {exit !found}' <<< "$listener_output"; then
        cc_fail "poort $api_port luistert op het root-P2P-IP; stop eerst de API-server en start --uninstall opnieuw."
      fi
    fi
  fi
  firewall_owned=0
  worker_owned=0
  health_owned=0
  [[ -f "$STATE_DIR/backups/firewall-service.created" || -f "$STATE_DIR/backups/firewall-service.original" ]] && firewall_owned=1
  [[ -f "$STATE_DIR/backups/worker-service.created" || -f "$STATE_DIR/backups/worker-service.original" ]] && worker_owned=1
  [[ -f "$STATE_DIR/backups/health-service.created" || -f "$STATE_DIR/backups/health-service.original" ]] && health_owned=1
  if (( health_owned == 1 )); then systemctl disable --now computecluster-health.service 2>/dev/null || true; fi
  if (( worker_owned == 1 )); then systemctl disable --now computecluster-worker.service 2>/dev/null || true; fi
  if (( firewall_owned == 1 )); then systemctl disable --now computecluster-firewall.service 2>/dev/null || true; fi
  if (( firewall_owned == 1 )) && command -v nft >/dev/null 2>&1 && nft list table inet computecluster >/dev/null 2>&1; then
    nft destroy table inet computecluster || cc_fail 'de ComputeCluster nftables-table kon niet worden verwijderd; configuratie is bewaard voor herstel.'
  fi
  cc_remove_nftables_include
  cc_restore_managed_file /etc/systemd/system/computecluster-worker.service worker-service
  cc_restore_managed_file /etc/systemd/system/computecluster-health.service health-service
  cc_restore_managed_file /etc/systemd/system/computecluster-firewall.service firewall-service
  cc_restore_managed_file "$APP_DIR/health_server.py" health-server
  cc_restore_managed_file "$FIREWALL_LOADER" firewall-loader

  if [[ "$transport" == 'nic2' ]]; then
    if [[ -f "$network_backup" ]]; then
      cp -a "$network_backup" "$network_file"
    elif [[ -f "$STATE_DIR/backups/p2p-file-created" ]]; then
      rm -f "$network_file"
    fi
    if (( network_owned == 1 )) && systemctl is-active --quiet systemd-networkd.service; then
      networkctl reload || cc_fail 'systemd-networkd kon de herstelde configuratie niet herladen; configuratie is bewaard voor herstel.'
      networkctl reconfigure "$p2p_if" || cc_fail "systemd-networkd kon $p2p_if niet opnieuw configureren; configuratie is bewaard voor herstel."
    fi
    if [[ ! -f "$STATE_DIR/backups/p2p-address-preexisting" ]] && ip -4 -o addr show dev "$p2p_if" 2>/dev/null | awk -v wanted="$p2p_ip/24" '$4 == wanted {found=1} END {exit !found}'; then
      ip address del "$p2p_ip/24" dev "$p2p_if" || cc_fail "het door ComputeCluster toegevoegde adres $p2p_ip/24 kon niet van $p2p_if worden verwijderd."
    fi
    cc_restore_unit_state systemd-networkd.service networkd
  fi
  systemctl daemon-reload
  cc_restore_managed_file /usr/local/bin/clusterctl clusterctl-bin
  if (( firewall_owned == 1 )); then cc_restore_unit_state computecluster-firewall.service firewall-service; fi
  if (( worker_owned == 1 )); then cc_restore_unit_state computecluster-worker.service worker-service; fi
  if (( health_owned == 1 )); then cc_restore_unit_state computecluster-health.service health-service; fi
  cc_verify_managed_file /etc/systemd/system/computecluster-firewall.service firewall-service
  cc_verify_managed_file /etc/systemd/system/computecluster-worker.service worker-service
  cc_verify_managed_file /etc/systemd/system/computecluster-health.service health-service
  cc_verify_managed_file "$APP_DIR/health_server.py" health-server
  cc_verify_managed_file "$FIREWALL_LOADER" firewall-loader
  if [[ "$transport" == 'nic2' ]]; then
    if ip -4 -o addr show dev "$p2p_if" 2>/dev/null | awk -v wanted="$p2p_ip/24" '$4 == wanted {found=1} END {exit !found}'; then
      [[ -f "$STATE_DIR/backups/p2p-address-preexisting" ]] || cc_fail "P2P-adres $p2p_ip/24 staat na herstel nog op $p2p_if; configuratie is bewaard voor herstel."
    else
      [[ ! -f "$STATE_DIR/backups/p2p-address-preexisting" ]] || cc_fail "het eerder bestaande adres $p2p_ip/24 staat na herstel niet meer op $p2p_if; configuratie is bewaard voor herstel."
    fi
  fi
  local archive="$STATE_DIR-uninstalled-$(date +%Y%m%d%H%M%S)"
  mv -- "$STATE_DIR" "$archive"
  printf 'ComputeCluster netwerk en services zijn verwijderd. Broncode/model blijven staan. Configuratie bewaard in %s.\n' "$archive"
}

role=''
transport='nic2'
node_id=''
node_name=''
p2p_if=''
p2p_ip=''
root_ip=''
subnet="$DEFAULT_SUBNET"
threads=''
model="$DEFAULT_MODEL"
uninstall=0

while (( $# > 0 )); do
  case "$1" in
    --role) (( $# >= 2 )) || cc_fail '--role verwacht root of worker'; role="$2"; shift 2 ;;
    --transport) (( $# >= 2 )) || cc_fail '--transport verwacht nic2 of tailscale'; transport="$2"; shift 2 ;;
    --node-id) (( $# >= 2 )) || cc_fail '--node-id verwacht een getal'; node_id="$2"; shift 2 ;;
    --node-name) (( $# >= 2 )) || cc_fail '--node-name verwacht een hostnaam'; node_name="$2"; shift 2 ;;
    --p2p-if) (( $# >= 2 )) || cc_fail '--p2p-if verwacht een Linux-interface'; p2p_if="$2"; shift 2 ;;
    --p2p-ip) (( $# >= 2 )) || cc_fail '--p2p-ip verwacht een IPv4-adres'; p2p_ip="$2"; shift 2 ;;
    --root-ip) (( $# >= 2 )) || cc_fail '--root-ip verwacht een IPv4-adres'; root_ip="$2"; shift 2 ;;
    --subnet) (( $# >= 2 )) || cc_fail '--subnet verwacht een IPv4 /24'; subnet="$2"; shift 2 ;;
    --threads) (( $# >= 2 )) || cc_fail '--threads verwacht een positief getal'; threads="$2"; shift 2 ;;
    --model) (( $# >= 2 )) || cc_fail '--model verwacht een upstream Distributed Llama modelnaam'; model="$2"; shift 2 ;;
    --guided) shift ;;
    --uninstall) uninstall=1; shift ;;
    -h|--help) cc_usage; exit 0 ;;
    *) cc_fail "onbekende optie: $1" ;;
  esac
done

if (( uninstall == 1 )); then cc_uninstall; exit 0; fi
[[ -f "$SCRIPT_DIR/health_server.py" ]] || cc_fail 'health_server.py ontbreekt naast install.sh; de readiness-service kan niet worden geïnstalleerd.'
[[ "$role" == 'root' || "$role" == 'worker' ]] || { cc_usage; cc_fail '--role moet root of worker zijn.'; }
[[ "$node_id" =~ ^[0-9]{1,3}$ ]] || cc_fail 'node-ID moet een getal van 1 t/m 254 zijn.'
(( 10#$node_id >= 1 && 10#$node_id <= 254 )) || cc_fail 'node-ID moet tussen 1 en 254 liggen.'
if [[ "$role" == 'root' ]]; then (( 10#$node_id == 1 )) || cc_fail 'de root-machine moet node-ID 1 hebben.'; else (( 10#$node_id >= 2 )) || cc_fail 'workers gebruiken node-ID 2 t/m 254.'; fi
node_id=$((10#$node_id))
[[ -n "$node_name" ]] || node_name="$(hostname -s)"
cc_valid_host "$node_name" || cc_fail 'ongeldige hostnaam; gebruik kleine letters, cijfers en streepjes, beginnend met een letter.'
[[ "$model" == "$DEFAULT_MODEL" ]] || cc_fail "dit script staat op dit moment het geteste standaardmodel $DEFAULT_MODEL toe."

case "$transport" in
  nic2)
    cc_valid_iface "$p2p_if" || cc_fail 'ongeldige Linux-interface; gebruik de getoonde naam van NIC 2.'
    cc_valid_private_subnet24 "$subnet" || cc_fail 'kies een ongebruikt privé IPv4 /24-subnet, bijvoorbeeld 10.10.10.0/24.'
    if [[ -z "$p2p_ip" ]]; then p2p_ip="$(node_ipv4_for_id "$subnet" "$node_id")"; fi
    cc_valid_ipv4 "$p2p_ip" || cc_fail 'ongeldig P2P IPv4-adres.'
    if [[ -z "$root_ip" ]]; then root_ip="$(node_ipv4_for_id "$subnet" 1)"; fi
    cc_valid_ipv4 "$root_ip" || cc_fail 'ongeldig root IPv4-adres.'
    subnet_prefix="${subnet%/*}"
    subnet_prefix="${subnet_prefix%.*}"
    [[ "${p2p_ip%.*}" == "$subnet_prefix" && "${root_ip%.*}" == "$subnet_prefix" ]] || cc_fail 'P2P-IP en root-IP moeten in het ingestelde /24-subnet vallen.'
    root_last_octet="${root_ip##*.}"
    [[ "$root_last_octet" =~ ^[0-9]{1,3}$ ]] && (( 10#$root_last_octet >= 1 && 10#$root_last_octet <= 254 )) || cc_fail 'root-IP moet een bruikbaar hostadres in het /24-subnet zijn.'
    if [[ "$role" == 'root' ]]; then root_ip="$p2p_ip"; fi
    ;;
  tailscale)
    p2p_if='tailscale0'
    subnet='100.64.0.0/10'
    command -v tailscale >/dev/null 2>&1 || cc_fail 'tailscale ontbreekt; installeer en meld deze machine aan bij het tailnet voordat je ComputeCluster installeert.'
    ip link show dev tailscale0 >/dev/null 2>&1 || cc_fail 'tailscale0 ontbreekt; controleer de Tailscale-service en meld deze machine aan.'
    local_tailscale_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
    cc_valid_tailscale_ipv4 "$local_tailscale_ip" || cc_fail 'Tailscale heeft geen geldig 100.64.0.0/10-adres; controleer tailscale status.'
    if [[ -n "$p2p_ip" && "$p2p_ip" != "$local_tailscale_ip" ]]; then cc_fail "opgegeven P2P-IP $p2p_ip wijkt af van het lokale Tailscale-IP $local_tailscale_ip."; fi
    p2p_ip="$local_tailscale_ip"
    ip -4 -o addr show dev tailscale0 | awk -v wanted="$p2p_ip/32" '$4 == wanted {found=1} END {exit !found}' || cc_fail "Tailscale-IP $p2p_ip staat nog niet op tailscale0."
    if [[ "$role" == 'root' ]]; then root_ip="$p2p_ip"; fi
    cc_valid_tailscale_ipv4 "$root_ip" || cc_fail 'workers vereisen het Tailscale-IP van de root in 100.64.0.0/10.'
    ;;
  *) cc_fail '--transport moet nic2 of tailscale zijn.' ;;
esac
[[ "$role" != 'worker' || "$p2p_ip" != "$root_ip" ]] || cc_fail 'worker-IP en root-IP mogen niet gelijk zijn.'
if [[ -z "$threads" ]]; then threads="$(cc_physical_cores)"; fi
[[ "$threads" =~ ^[0-9]{1,3}$ ]] && (( 10#$threads >= 1 && 10#$threads <= 256 )) || cc_fail 'threads moet tussen 1 en 256 liggen.'

[[ "$EUID" -eq 0 ]] || cc_fail 'voer dit commando uit als root of met sudo.'
cc_require_supported_os || cc_fail "Vereist Debian 13 of Ubuntu Server 26.04 LTS amd64 met AVX2; gevonden: ${CC_OS_LABEL:-onbekend}."
command -v ip >/dev/null 2>&1 || cc_fail 'iproute2 ontbreekt; installeer Ubuntu Server CLI vanaf de ComputeCluster-USB.'
ip link show dev "$p2p_if" >/dev/null 2>&1 || cc_fail "interface $p2p_if bestaat niet."
network_basename=''
network_file=''
if [[ "$transport" == 'nic2' ]]; then
  network_basename="$(cc_resolve_network_basename)" || cc_fail 'ComputeCluster bevat een ongeldige networkd-bestandsnaam.'
  network_file="/etc/systemd/network/$network_basename"
fi

internet_if="$(ip -4 route show default | awk 'NR==1 {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
[[ -n "$internet_if" ]] || cc_fail 'geen default route gevonden; NIC 1 moet internet/DHCP hebben.'
if [[ "$transport" == 'nic2' ]]; then
  [[ "$internet_if" != "$p2p_if" ]] || cc_fail "de gekozen P2P-interface $p2p_if is ook de default route; kies de tweede NIC."
  route_conflict=''
  while IFS= read -r route_line; do
    route_dest="${route_line%% *}"
    if cc_route_overlaps_subnet24 "$route_dest"; then
      route_dev="$(awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' <<< "$route_line")"
      if [[ "$route_dest" == "$subnet" && "$route_dev" == "$p2p_if" ]]; then continue; fi
      route_conflict="$route_line"
      break
    fi
  done < <(ip -4 -o route show table main)
  [[ -z "$route_conflict" ]] || cc_fail "routeconflict: $route_conflict. Kies een ander P2P-subnet."
  address_conflict="$(ip -4 -o addr show dev "$p2p_if" | awk -v wanted="$p2p_ip/24" '$4 !~ /^169\.254\./ && $4 != wanted {print $4}')"
  [[ -z "$address_conflict" ]] || cc_fail "$p2p_if heeft al een ander IPv4-adres ($address_conflict). Verwijder eerst de conflicterende configuratie of kies de juiste NIC."
  if command -v nmcli >/dev/null 2>&1; then
    managed="$(nmcli -g GENERAL.MANAGED device show "$p2p_if" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
    [[ "$managed" != 'yes' ]] || cc_fail "NetworkManager beheert $p2p_if al; zet die interface eerst vrij voordat ComputeCluster hem overneemt."
  fi
  for interfaces_file in /etc/network/interfaces /etc/network/interfaces.d/*; do
    [[ -f "$interfaces_file" ]] || continue
    if awk -v iface="$p2p_if" '$1 == "iface" && $2 == iface {found=1} END {exit !found}' "$interfaces_file"; then
      cc_fail "ifupdown beheert $p2p_if al in $interfaces_file; wijzig de netwerkmanager niet automatisch."
    fi
  done
  for network_file in /etc/systemd/network/*.network; do
    [[ -f "$network_file" ]] || continue
    [[ "$network_file" == "/etc/systemd/network/$network_basename" ]] && continue
    if grep -Fq "Name=$p2p_if" "$network_file"; then
      cc_fail "bestaande systemd-networkd-configuratie in $network_file matcht $p2p_if."
    fi
  done
  if ! systemctl is-active --quiet systemd-networkd.service; then
    for network_file in /etc/systemd/network/*.network; do
      [[ -f "$network_file" ]] || continue
      [[ "$network_file" == "/etc/systemd/network/$network_basename" ]] && continue
      cc_fail "systemd-networkd is niet actief maar $network_file bestaat. De installer start networkd niet zolang NIC 1-configuratie daarin niet veilig is beoordeeld."
    done
  fi
fi

if [[ -f "$STATE_DIR/node.conf" ]]; then
  for key in transport role node_id node_name p2p_if p2p_ip root_ip subnet threads; do
    old_value="$(cc_config_get "$STATE_DIR/node.conf" "$key" 2>/dev/null || true)"
    if [[ "$key" == 'transport' && -z "$old_value" ]]; then old_value='nic2'; fi
    case "$key" in
      transport) expected_value="$transport" ;;
      role) expected_value="$role" ;;
      node_id) expected_value="$node_id" ;;
      node_name) expected_value="$node_name" ;;
      p2p_if) expected_value="$p2p_if" ;;
      p2p_ip) expected_value="$p2p_ip" ;;
      root_ip) expected_value="$root_ip" ;;
      subnet) expected_value="$subnet" ;;
      threads) expected_value="$threads" ;;
    esac
    [[ "$old_value" == "$expected_value" ]] || cc_fail "bestaande node.conf heeft een andere waarde voor $key; voer eerst install.sh --uninstall uit voordat je herconfigureert."
  done
fi

free_kb="$(df -Pk /var/lib | awk 'NR==2 {print $4}')"
[[ "$free_kb" =~ ^[0-9]+$ ]] && (( free_kb >= 5000000 )) || cc_fail 'minder dan 5 GB vrije ruimte op /var/lib; maak ruimte voordat je bouwt/downloadt.'

cc_note 'Hostcontrole'
printf 'Host: %s | rol: %s | ID: %s | CPU-threads: %s\n' "$node_name" "$role" "$node_id" "$threads"
printf 'Default route: %s | transport: %s | cluster-interface: %s | cluster-IP: %s | root: %s\n' "$internet_if" "$transport" "$p2p_if" "$p2p_ip" "$root_ip"
if [[ "$transport" == 'nic2' && "$(cat "/sys/class/net/$p2p_if/operstate" 2>/dev/null || true)" != 'up' ]]; then
  printf 'Waarschuwing: %s heeft nog geen link; netwerkconfiguratie wordt alvast klaargezet.\n' "$p2p_if"
fi

cc_note 'Ubuntu/Debian-afhankelijkheden installeren'
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends passwd git build-essential python3 iproute2 curl nftables systemd dialog ca-certificates
firewall_table_exists=0
if nft list table inet computecluster >/dev/null 2>&1; then firewall_table_exists=1; fi
if (( firewall_table_exists == 1 )) && [[ ! -f "$STATE_DIR/firewall.nft" ]]; then
  cc_fail 'nftables-table inet computecluster bestaat al en is niet van deze installer; wordt niet overschreven.'
fi

cc_note "Distributed Llama $DIST_LLAMA_TAG bouwen"
mkdir -p /opt/computecluster "$DATA_DIR" "$STATE_DIR/backups"
if [[ -e "$RUNTIME_DIR" ]]; then
  [[ -d "$RUNTIME_DIR/.git" ]] || cc_fail "$RUNTIME_DIR bestaat maar is geen Git-checkout."
  checked_tag="$(git -C "$RUNTIME_DIR" describe --tags --exact-match 2>/dev/null || true)"
  [[ "$checked_tag" == "$DIST_LLAMA_TAG" ]] || cc_fail "runtime heeft tag '$checked_tag', verwacht $DIST_LLAMA_TAG."
else
  git clone --branch "$DIST_LLAMA_TAG" --depth 1 "$UPSTREAM_URL" "$RUNTIME_DIR"
fi
if [[ -d "$RUNTIME_DIR/models" && ! -L "$RUNTIME_DIR/models" ]]; then
  if [[ -n "$(find "$RUNTIME_DIR/models" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    cc_fail "$RUNTIME_DIR/models bevat bestanden; verplaats modeldata handmatig voordat je de gedeelde modelmap koppelt."
  fi
  rmdir "$RUNTIME_DIR/models"
fi
if [[ ! -e "$RUNTIME_DIR/models" ]]; then ln -s "$DATA_DIR" "$RUNTIME_DIR/models"; fi
[[ "$(readlink -f "$RUNTIME_DIR/models")" == "$(readlink -f "$DATA_DIR")" ]] || cc_fail 'models-symlink wijst niet naar de ComputeCluster-modelmap.'
make -C "$RUNTIME_DIR" dllama
[[ -x "$RUNTIME_DIR/dllama" ]] || cc_fail 'make dllama is geëindigd zonder uitvoerbaar bestand.'
if [[ "$role" == 'root' ]]; then
  make -C "$RUNTIME_DIR" dllama-api
  [[ -x "$RUNTIME_DIR/dllama-api" ]] || cc_fail 'make dllama-api is geëindigd zonder uitvoerbaar bestand.'
  model_dir="$DATA_DIR/$model"
  model_file="$model_dir/dllama_model_${model}.m"
  tokenizer_file="$model_dir/dllama_tokenizer_${model}.t"
  if [[ ! -s "$model_file" || ! -s "$tokenizer_file" ]]; then
    cc_note "Model $model downloaden via NIC 1"
    (cd "$RUNTIME_DIR" && python3 ./launch.py "$model" -skip-run -skip-script -y)
  fi
  [[ -s "$model_file" && -s "$tokenizer_file" ]] || cc_fail 'model of tokenizer ontbreekt na download; root is niet als klaar gemarkeerd.'
fi

cc_note 'Nodeconfiguratie en P2P-netwerk toepassen'
install -d -m 0755 "$STATE_DIR/backups" /etc/systemd/system
if [[ "$transport" == 'nic2' ]]; then install -d -m 0755 /etc/systemd/network; fi
cc_backup_managed_file /usr/local/bin/clusterctl clusterctl-bin
install -m 0755 "$SCRIPT_DIR/clusterctl.sh" /usr/local/bin/clusterctl
if ! id -u computecluster >/dev/null 2>&1; then
  /usr/sbin/useradd --system --home-dir /var/lib/computecluster --create-home --shell /usr/sbin/nologin computecluster
fi
install -d -o computecluster -g computecluster -m 0750 /var/lib/computecluster

node_tmp="$STATE_DIR/node.conf.tmp.$$"
if [[ "$transport" == 'tailscale' ]]; then p2p_cidr="$p2p_ip/32"; else p2p_cidr="$p2p_ip/24"; fi
cat > "$node_tmp" <<EOF
schema_version=1
transport=$transport
role=$role
node_id=$node_id
node_name=$node_name
p2p_if=$p2p_if
p2p_ip=$p2p_ip
p2p_cidr=$p2p_cidr
root_ip=$root_ip
subnet=$subnet
threads=$threads
worker_port=$WORKER_PORT
api_port=$API_PORT
EOF
chmod 0640 "$node_tmp"
cc_backup_managed_file "$STATE_DIR/node.conf" node-conf
mv -f "$node_tmp" "$STATE_DIR/node.conf"

if [[ "$transport" == 'nic2' ]]; then
  network_file="/etc/systemd/network/$network_basename"
  if [[ ! -e "$STATE_DIR/backups/p2p-file-created" && ! -e "$STATE_DIR/backups/$network_basename" ]]; then
    if [[ -e "$network_file" ]]; then cp -a "$network_file" "$STATE_DIR/backups/$network_basename"; else : > "$STATE_DIR/backups/p2p-file-created"; fi
  fi
  printf '%s\n' "$network_basename" > "$STATE_DIR/backups/p2p-network-file-name.tmp.$$"
  mv -f "$STATE_DIR/backups/p2p-network-file-name.tmp.$$" "$STATE_DIR/backups/p2p-network-file-name"
  sed -e "s|@P2P_IF@|$p2p_if|g" -e "s|@P2P_CIDR@|$p2p_cidr|g" "$SCRIPT_DIR/templates/computecluster-p2p.network" > "$network_file.tmp.$$"
  install -m 0644 "$network_file.tmp.$$" "$network_file"
  rm -f "$network_file.tmp.$$"
  firewall_template="$SCRIPT_DIR/templates/computecluster-firewall.nft"
  network_service='systemd-networkd.service'
else
  firewall_template="$SCRIPT_DIR/templates/computecluster-firewall-tailscale.nft"
  network_service='tailscaled.service'
fi

sed -e "s|@P2P_IF@|$p2p_if|g" -e "s|@P2P_IP@|${p2p_ip%/*}|g" -e "s|@ROOT_IP@|$root_ip|g" -e "s|@SUBNET@|$subnet|g" "$firewall_template" > "$STATE_DIR/firewall.nft.tmp.$$"
install -m 0644 "$STATE_DIR/firewall.nft.tmp.$$" "$STATE_DIR/firewall.nft"
rm -f "$STATE_DIR/firewall.nft.tmp.$$"
if (( firewall_table_exists == 1 )) && [[ ! -f "$STATE_DIR/firewall.nft" ]]; then
  cc_fail 'nftables-table inet computecluster bestaat al en is niet van deze installer; wordt niet overschreven.'
fi
if grep -Fq 'table inet computecluster' "$NFTABLES_CONF"; then
  cc_fail "$NFTABLES_CONF definieert al een inet computecluster-tabel; naamconflict, configuratie wordt niet overschreven."
fi
nft -c -f "$STATE_DIR/firewall.nft" || cc_fail 'gegenereerde ComputeCluster-nftables-configuratie is ongeldig.'
if [[ -e "$FIREWALL_LOADER" && ! -e "$STATE_DIR/backups/firewall-loader.original" && ! -e "$STATE_DIR/backups/firewall-loader.created" ]]; then
  cc_fail "$FIREWALL_LOADER bestaat al en is niet van ComputeCluster; bestand wordt niet overschreven."
fi
cc_add_nftables_include
cc_record_unit_state computecluster-firewall.service firewall-service
cc_backup_managed_file /etc/systemd/system/computecluster-firewall.service firewall-service
install -m 0644 "$SCRIPT_DIR/templates/computecluster-firewall.service" /etc/systemd/system/computecluster-firewall.service
cc_backup_managed_file "$FIREWALL_LOADER" firewall-loader
install -m 0755 "$SCRIPT_DIR/templates/computecluster-firewall-load.sh" "$FIREWALL_LOADER"

if [[ "$role" == 'worker' ]]; then
  cc_backup_managed_file "$APP_DIR/health_server.py" health-server
  install -m 0644 "$SCRIPT_DIR/health_server.py" "$APP_DIR/health_server.py"
  cc_record_unit_state computecluster-worker.service worker-service
  cc_backup_managed_file /etc/systemd/system/computecluster-worker.service worker-service
  sed -e "s|@P2P_IP@|$p2p_ip|g" -e "s|@WORKER_PORT@|$WORKER_PORT|g" -e "s|@THREADS@|$threads|g" -e "s|@NETWORK_SERVICE@|$network_service|g" "$SCRIPT_DIR/templates/computecluster-worker.service" > /etc/systemd/system/computecluster-worker.service
  cc_record_unit_state computecluster-health.service health-service
  cc_backup_managed_file /etc/systemd/system/computecluster-health.service health-service
  sed -e "s|@P2P_IP@|${p2p_ip%/*}|g" -e "s|@WORKER_PORT@|$WORKER_PORT|g" -e "s|@HEALTH_PORT@|$HEALTH_PORT|g" -e "s|@NETWORK_SERVICE@|$network_service|g" "$SCRIPT_DIR/templates/computecluster-health.service" > /etc/systemd/system/computecluster-health.service
fi

systemctl daemon-reload
if [[ "$transport" == 'nic2' ]]; then
  cc_record_unit_state systemd-networkd.service networkd
  if [[ ! -e "$STATE_DIR/backups/p2p-address-state-recorded" ]]; then
    : > "$STATE_DIR/backups/p2p-address-state-recorded"
    if ip -4 -o addr show dev "$p2p_if" | awk -v wanted="$p2p_cidr" '$4 == wanted {found=1} END {exit !found}'; then : > "$STATE_DIR/backups/p2p-address-preexisting"; fi
  fi
  systemctl enable --now systemd-networkd.service
  networkctl reload
  networkctl reconfigure "$p2p_if" || cc_fail "systemd-networkd kon NIC $p2p_if niet configureren."
  sleep 2
  ip -4 addr show dev "$p2p_if" | grep -Fq "$p2p_ip/" || cc_fail "P2P-adres $p2p_cidr is niet op $p2p_if verschenen."
else
  ip -4 -o addr show dev tailscale0 | awk -v wanted="$p2p_ip/32" '$4 == wanted {found=1} END {exit !found}' || cc_fail "Tailscale-IP $p2p_ip ontbreekt op tailscale0."
fi

systemctl enable --now computecluster-firewall.service
if [[ "$role" == 'worker' ]]; then
  systemctl enable --now computecluster-worker.service
  systemctl enable --now computecluster-health.service
else
  if [[ ! -f "$STATE_DIR/nodes.tsv" ]]; then
    COMPUTECLUSTER_STATE_DIR="$STATE_DIR" /usr/local/bin/clusterctl init
  fi
fi

cc_note 'Klaar'
printf 'Rol %s, node %s (%s), transport %s, cluster-IP %s via %s, default route via %s.\n' "$role" "$node_id" "$node_name" "$transport" "$p2p_ip" "$p2p_if" "$internet_if"
if [[ "$role" == 'root' ]]; then
  printf 'Model staat in %s/%s. ' "$DATA_DIR" "$model"
  if [[ "$transport" == 'tailscale' ]]; then
    printf 'Voeg workers toe met: clusterctl add-node --id 2 --name NAAM --ip TAILSCALE-IP; daarna clusterctl apply.\n'
  else
    printf 'Voeg workers toe met: clusterctl add-node --id 2 --name NAAM; daarna clusterctl apply.\n'
  fi
else
  printf 'Worker-service luistert op %s:%s. Registreer deze machine daarna op root met clusterctl add-node --id %s --name %s --ip %s.\n' "$p2p_ip" "$WORKER_PORT" "$node_id" "$node_name" "$p2p_ip"
fi
