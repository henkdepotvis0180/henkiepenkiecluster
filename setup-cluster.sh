#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="/opt/computecluster"
LOG_FILE="/var/log/computecluster-setup.log"

fail() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }

if [[ "$EUID" -ne 0 ]]; then
  printf 'Start eerst een root-shell (su - of sudo -i) en voer dit script opnieuw uit.\n' >&2
  exit 1
fi
install -d -m 0755 /var/log
exec > >(tee -a "$LOG_FILE") 2>&1

[[ -r /etc/os-release ]] || fail '/etc/os-release ontbreekt.'
# shellcheck disable=SC1091
source /etc/os-release

for required in clusterctl.sh install.sh health_server.py os-support.sh; do
  [[ -f "$SOURCE_DIR/$required" ]] || fail "Bestand $required ontbreekt naast setup-cluster.sh."
done
[[ -d "$SOURCE_DIR/templates" ]] || fail 'De templates-map ontbreekt naast setup-cluster.sh.'
command -v ip >/dev/null 2>&1 || fail 'iproute2 ontbreekt. Installeer dit met: apt-get update && apt-get install iproute2'
command -v hostnamectl >/dev/null 2>&1 || fail 'hostnamectl ontbreekt; installeer een systemd-server.'

install -d -m 0755 "$APP_DIR" "$APP_DIR/templates"
install -m 0644 "$SOURCE_DIR/clusterctl.sh" "$SOURCE_DIR/install.sh" "$SOURCE_DIR/health_server.py" "$SOURCE_DIR/os-support.sh" "$APP_DIR/"
install -m 0755 "$SOURCE_DIR/install.sh" "$SOURCE_DIR/clusterctl.sh" "$SOURCE_DIR/setup-cluster.sh" "$APP_DIR/"
cp -a "$SOURCE_DIR/templates/." "$APP_DIR/templates/"
[[ -x "$APP_DIR/install.sh" && -x "$APP_DIR/clusterctl.sh" && -f "$APP_DIR/health_server.py" && -f "$APP_DIR/os-support.sh" ]] || fail 'ComputeCluster-bestanden konden niet naar /opt/computecluster worden gekopieerd.'
# shellcheck disable=SC1091
source "$APP_DIR/os-support.sh"
cc_require_supported_os || fail "Vereist Debian 13 of Ubuntu Server 26.04 LTS amd64 met AVX2; gevonden: ${CC_OS_LABEL:-onbekend}."
# shellcheck disable=SC1091
source "$APP_DIR/clusterctl.sh"

node_name="$(hostname -s 2>/dev/null || true)"
[[ "$node_name" =~ ^[a-z]([a-z0-9-]{0,30}[a-z0-9])?$ ]] || fail "De hostnaam '$node_name' is ongeldig. Stel tijdens Debian/Ubuntu Server installeren een unieke hostnaam met kleine letters, cijfers en streepjes in."
printf 'Hostnaam voor deze node: %s\n' "$node_name"
read -r -p 'Is dit de juiste, unieke naam? [J/n]: ' answer
case "${answer,,}" in n|nee) fail 'Stel de juiste hostnaam in (bijvoorbeeld: hostnamectl set-hostname worker1) en start dit script opnieuw.' ;; esac

printf '\nKies de rol van deze machine:\n  1) root (eerste machine)\n  2) worker (extra machine)\n'
read -r -p 'Keuze [1]: ' answer
case "${answer:-1}" in
  1) role='root'; node_id=1 ;;
  2) role='worker'; node_id='' ;;
  *) fail 'Kies 1 voor root of 2 voor worker.' ;;
esac

printf '\nKies het netwerk voor clusterverkeer:\n  1) Tailscale (bestaande tailnet-verbinding)\n  2) NIC 2 (geïsoleerde, bekabelde P2P-link)\n'
read -r -p 'Keuze [1]: ' answer
case "${answer:-1}" in
  1) transport='tailscale' ;;
  2) transport='nic2' ;;
  *) fail 'Kies 1 voor Tailscale of 2 voor NIC 2.' ;;
esac

root_ip=''
subnet=''
p2p_if=''
p2p_ip=''
if [[ "$transport" == 'tailscale' ]]; then
  command -v tailscale >/dev/null 2>&1 || fail 'Tailscale ontbreekt. Installeer Tailscale en meld deze machine aan bij hetzelfde tailnet voordat je ComputeCluster start.'
  ip link show dev tailscale0 >/dev/null 2>&1 || fail 'tailscale0 ontbreekt. Controleer met: tailscale status'
  p2p_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  cc_valid_tailscale_ipv4 "$p2p_ip" || fail 'Tailscale heeft geen geldig 100.64.0.0/10-adres. Meld deze machine eerst aan bij het tailnet.'
  ip -4 -o addr show dev tailscale0 | awk -v wanted="$p2p_ip/32" '$4 == wanted {found=1} END {exit !found}' || fail "Tailscale-IP $p2p_ip staat nog niet op tailscale0. Controleer tailscale status."
  p2p_if='tailscale0'
  subnet='100.64.0.0/10'
  if [[ "$role" == 'worker' ]]; then
    read -r -p 'Uniek worker-ID (2 t/m 254) [2]: ' answer
    node_id="${answer:-2}"
    [[ "$node_id" =~ ^[0-9]{1,3}$ ]] && (( 10#$node_id >= 2 && 10#$node_id <= 254 )) || fail 'Worker-ID moet tussen 2 en 254 liggen.'
    node_id=$((10#$node_id))
    read -r -p 'Tailscale-IP van de root (100.x.x.x): ' root_ip
    cc_valid_tailscale_ipv4 "$root_ip" || fail 'Het root-IP moet een geldig Tailscale-adres in 100.64.0.0/10 zijn.'
    [[ "$root_ip" != "$p2p_ip" ]] || fail 'Root-IP en worker-IP mogen niet gelijk zijn.'
  fi
else
  subnet='10.10.10.0/24'
  read -r -p "Geïsoleerd P2P-subnet [$subnet]: " answer
  subnet="${answer:-$subnet}"
  cc_valid_private_subnet24 "$subnet" || fail 'Gebruik een ongebruikt privé IPv4 /24-subnet, bijvoorbeeld 10.10.10.0/24.'
  if [[ "$role" == 'worker' ]]; then
    read -r -p 'Uniek worker-ID (2 t/m 254) [2]: ' answer
    node_id="${answer:-2}"
    [[ "$node_id" =~ ^[0-9]{1,3}$ ]] && (( 10#$node_id >= 2 && 10#$node_id <= 254 )) || fail 'Worker-ID moet tussen 2 en 254 liggen.'
    node_id=$((10#$node_id))
    root_default="$(node_ipv4_for_id "$subnet" 1)"
    read -r -p "IP-adres van de root [$root_default]: " answer
    root_ip="${answer:-$root_default}"
    cc_valid_ipv4 "$root_ip" || fail 'Het root-IP-adres is geen geldig IPv4-adres.'
  fi

  default_iface="$(ip -4 route show default 2>/dev/null | awk 'NR==1 {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
  [[ -n "$default_iface" ]] || fail 'Geen internet-default-route gevonden. Verbind NIC 1 met internet en controleer DHCP.'
  mapfile -t links < <(ip -o link show | awk -F': ' '$2 != "lo" {sub(/@.*/, "", $2); print $2}')
  choices=()
  printf '\nDefault route (internet): %s\nKies de andere netwerkkaart voor NIC 2 / P2P:\n' "$default_iface"
  for iface in "${links[@]}"; do
    [[ -n "$iface" && "$iface" != "$default_iface" ]] || continue
    mac="$(ip -o link show dev "$iface" | awk '{for(i=1;i<=NF;i++) if($i=="link/ether") {print $(i+1); exit}}')"
    state="$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || printf unknown)"
    ip4="$(ip -4 -o addr show dev "$iface" | awk '{print $4}' | paste -sd, -)"
    [[ -n "$mac" ]] || mac='geen MAC-adres'
    [[ -n "$ip4" ]] || ip4='geen IPv4-adres'
    choices+=("$iface")
    printf '  %d) %s | MAC %s | link %s | IPv4 %s\n' "${#choices[@]}" "$iface" "$mac" "$state" "$ip4"
  done
  (( ${#choices[@]} > 0 )) || fail 'Er is geen tweede netwerkkaart gevonden. Controleer of deze machine twee Ethernet-NICs heeft.'
  read -r -p 'Nummer van NIC 2 [1]: ' answer
  choice="${answer:-1}"
  [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#choices[@]} )) || fail 'Ongeldige NIC-keuze.'
  p2p_if="${choices[$((choice - 1))]}"
fi

default_route="$(ip -4 route show default 2>/dev/null | head -n1 || true)"
[[ -n "$default_route" ]] || fail 'Er is geen default route. De installer heeft internet nodig om Distributed Llama en het model op te halen.'
printf '\nSamenvatting:\n  Hostnaam: %s\n  Rol: %s\n  ID: %s\n  Transport: %s\n  Cluster-IP: %s\n' \
  "$node_name" "$role" "$node_id" "$transport" "${p2p_ip:-wordt via NIC 2 ingesteld}"
if [[ "$transport" == 'nic2' ]]; then printf '  NIC 2: %s\n  P2P-subnet: %s\n' "$p2p_if" "$subnet"; fi
if [[ "$role" == 'worker' ]]; then printf '  Root-IP: %s\n' "$root_ip"; fi
read -r -p 'ComputeCluster installeren? [J/n]: ' answer
case "${answer,,}" in n|nee) printf 'Afgebroken; het besturingssysteem blijft ongewijzigd.\n'; exit 0 ;; esac

args=(--role "$role" --transport "$transport" --node-id "$node_id" --node-name "$node_name")
if [[ "$transport" == 'tailscale' ]]; then
  args+=(--p2p-ip "$p2p_ip" --subnet "$subnet")
else
  args+=(--p2p-if "$p2p_if" --subnet "$subnet")
fi
if [[ "$role" == 'worker' ]]; then args+=(--root-ip "$root_ip"); fi
"$APP_DIR/install.sh" "${args[@]}"

printf '\nComputeCluster is klaar op %s. Logbestand: %s\n' "$node_name" "$LOG_FILE"
