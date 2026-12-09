#!/usr/bin/env bash

# ComputeCluster control tool. Safe to source for the pure inventory helpers.

# Non-login SSH shells may omit the system administration directories.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

CC_DEFAULT_STATE_DIR="${COMPUTECLUSTER_STATE_DIR:-/etc/computecluster}"
CC_DEFAULT_RUNTIME_DIR="${COMPUTECLUSTER_RUNTIME_DIR:-/opt/computecluster/distributed-llama}"
CC_DEFAULT_DATA_DIR="${COMPUTECLUSTER_DATA_DIR:-/var/lib/computecluster/models}"
CC_DEFAULT_SUBNET="10.10.10.0/24"
CC_DEFAULT_WORKER_PORT=9999
CC_DEFAULT_API_PORT=9998
CC_DEFAULT_HEALTH_PORT=9997
CC_DEFAULT_MODEL="qwen3_1.7b_q40"
CC_DEFAULT_MAX_NODES=8

cc_error() {
  printf 'FOUT: %s\n' "$*" >&2
  return 1
}

cc_valid_uint() {
  [[ "${1:-}" =~ ^[0-9]{1,3}$ ]] || return 1
  (( 10#$1 <= 255 ))
}

cc_valid_ipv4() {
  local ip="${1:-}" a b c d octet
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r a b c d <<< "$ip"
  for octet in "$a" "$b" "$c" "$d"; do
    cc_valid_uint "$octet" || return 1
  done
}

cc_valid_tailscale_ipv4() {
  local ip="${1:-}" a b c d
  cc_valid_ipv4 "$ip" || return 1
  IFS=. read -r a b c d <<< "$ip"
  (( 10#$a == 100 && 10#$b >= 64 && 10#$b <= 127 ))
}

cc_valid_node_ipv4() {
  local ip="${1:-}" transport="${2:-nic2}" subnet="${3:-$CC_DEFAULT_SUBNET}" prefix
  case "$transport" in
    tailscale) [[ "$subnet" == '100.64.0.0/10' ]] && cc_valid_tailscale_ipv4 "$ip" ;;
    nic2)
      cc_valid_ipv4 "$ip" && cc_valid_subnet24 "$subnet" || return 1
      prefix="${subnet%/*}"
      prefix="${prefix%.*}"
      [[ "${ip%.*}" == "$prefix" ]]
      ;;
    *) return 1 ;;
  esac
}

cc_valid_subnet24() {
  local subnet="${1:-}" a b c zero mask octet
  [[ "$subnet" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/24$ ]] || return 1
  IFS='./' read -r a b c zero mask <<< "$subnet"
  for octet in "$a" "$b" "$c" "$zero"; do
    cc_valid_uint "$octet" || return 1
  done
  (( 10#$zero == 0 && 10#$mask == 24 ))
}

cc_valid_private_subnet24() {
  local subnet="${1:-}" a b c zero mask
  cc_valid_subnet24 "$subnet" || return 1
  IFS='./' read -r a b c zero mask <<< "$subnet"
  (( 10#$a == 10 || (10#$a == 172 && 10#$b >= 16 && 10#$b <= 31) || (10#$a == 192 && 10#$b == 168) ))
}

valid_cluster_size() {
  local count="${1:-}" max_nodes="${2:-$CC_DEFAULT_MAX_NODES}"
  [[ "$count" =~ ^[0-9]+$ && "$max_nodes" =~ ^[0-9]+$ ]] || return 1
  (( count > 0 && count <= max_nodes && (count & (count - 1)) == 0 ))
}

node_ipv4_for_id() {
  local subnet="${1:-$CC_DEFAULT_SUBNET}" node_id="${2:-}"
  local a b c zero mask
  cc_valid_subnet24 "$subnet" || { cc_error "alleen een geldig IPv4 /24-subnet wordt ondersteund: $subnet"; return 1; }
  [[ "$node_id" =~ ^[0-9]{1,3}$ ]] || { cc_error "ongeldig node-ID: $node_id"; return 1; }
  (( 10#$node_id >= 1 && 10#$node_id <= 254 )) || { cc_error "node-ID moet tussen 1 en 254 liggen"; return 1; }
  IFS='./' read -r a b c zero mask <<< "$subnet"
  printf '%d.%d.%d.%d\n' "$((10#$a))" "$((10#$b))" "$((10#$c))" "$((10#$node_id))"
}

cc_valid_node_name() {
  [[ "${1:-}" =~ ^[A-Za-z0-9._-]{1,32}$ ]]
}

cc_config_get() {
  local file="${1:-}" wanted="${2:-}" key value
  [[ -f "$file" ]] || return 1
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    [[ "$key" == "$wanted" ]] && { printf '%s\n' "$value"; return 0; }
  done < "$file"
  return 1
}

cc_nodes_file() {
  printf '%s/nodes.tsv\n' "${1:?state directory required}"
}

cc_active_file() {
  printf '%s/active.tsv\n' "${1:?state directory required}"
}

stage_add_node() {
  local state_dir="${1:?state directory required}" node_id="${2:-}" name="${3:-}" ip="${4:-}"
  local nodes_file subnet subnet_prefix last_octet transport existing_id existing_name existing_ip existing_state tmp
  nodes_file="$(cc_nodes_file "$state_dir")"
  [[ -f "$nodes_file" ]] || { cc_error "geen nodes.tsv gevonden in $state_dir; voer eerst clusterctl init uit"; return 1; }
  [[ "$node_id" =~ ^[0-9]{1,3}$ ]] && (( 10#$node_id >= 2 && 10#$node_id <= 254 )) || { cc_error "worker-ID moet tussen 2 en 254 liggen"; return 1; }
  node_id=$((10#$node_id))
  cc_valid_node_name "$name" || { cc_error "ongeldige naam; gebruik maximaal 32 letters, cijfers, punt, streepje of underscore"; return 1; }
  transport="$(cc_config_get "$state_dir/node.conf" transport 2>/dev/null || printf 'nic2')"
  subnet="$(cc_config_get "$state_dir/cluster.conf" subnet 2>/dev/null || cc_local_config subnet 2>/dev/null || printf '%s' "$CC_DEFAULT_SUBNET")"
  if [[ -z "$ip" ]]; then
    [[ "$transport" == 'nic2' ]] || { cc_error 'geef op Tailscale-transport altijd het adres mee met --ip'; return 1; }
    ip="$(node_ipv4_for_id "$subnet" "$node_id")" || return 1
  fi
  cc_valid_node_ipv4 "$ip" "$transport" "$subnet" || { cc_error "IP-adres $ip past niet bij transport $transport"; return 1; }
  if [[ "$transport" == 'nic2' ]]; then
    last_octet="${ip##*.}"
    (( 10#$last_octet >= 1 && 10#$last_octet <= 254 )) || { cc_error "P2P-IP moet een bruikbaar hostadres in $subnet zijn"; return 1; }
  fi

  while IFS=$'\t' read -r existing_id existing_name existing_ip existing_state; do
    [[ -z "$existing_id" ]] && continue
    [[ "$existing_id" != "$node_id" ]] || { cc_error "node-ID $node_id bestaat al"; return 1; }
    [[ "$existing_name" != "$name" ]] || { cc_error "node-naam $name bestaat al"; return 1; }
    [[ "$existing_ip" != "$ip" ]] || { cc_error "cluster-IP $ip bestaat al (node $existing_id)"; return 1; }
  done < "$nodes_file"

  tmp="$nodes_file.tmp.$$"
  cp -- "$nodes_file" "$tmp" || return 1
  printf '%s\t%s\t%s\tpending_add\n' "$node_id" "$name" "$ip" >> "$tmp"
  mv -f -- "$tmp" "$nodes_file" || { rm -f -- "$tmp"; return 1; }
  printf 'Node %s (%s, %s) toegevoegd als pending_add.\n' "$node_id" "$name" "$ip"
}

stage_remove_node() {
  local state_dir="${1:?state directory required}" node_id="${2:-}"
  local nodes_file tmp found=0 id name ip state
  nodes_file="$(cc_nodes_file "$state_dir")"
  [[ -f "$nodes_file" ]] || { cc_error "geen nodes.tsv gevonden in $state_dir"; return 1; }
  [[ "$node_id" =~ ^[0-9]{1,3}$ ]] && (( 10#$node_id >= 2 && 10#$node_id <= 254 )) || { cc_error "alleen worker-ID 2..254 kan worden verwijderd"; return 1; }
  node_id=$((10#$node_id))
  tmp="$nodes_file.tmp.$$"
  : > "$tmp"
  while IFS=$'\t' read -r id name ip state; do
    [[ -z "$id" ]] && continue
    if [[ "$id" == "$node_id" ]]; then
      found=1
      if [[ "$state" == "pending_add" ]]; then
        continue
      elif [[ "$state" == "active" ]]; then
        state="pending_remove"
      else
        cc_error "node $node_id heeft status $state en kan niet worden verwijderd"
        rm -f -- "$tmp"
        return 1
      fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$id" "$name" "$ip" "$state" >> "$tmp"
  done < "$nodes_file"
  (( found == 1 )) || { rm -f -- "$tmp"; cc_error "node $node_id bestaat niet"; return 1; }
  mv -f -- "$tmp" "$nodes_file" || { rm -f -- "$tmp"; return 1; }
  printf 'Node %s gemarkeerd voor verwijdering. De actieve cluster verandert pas na clusterctl apply.\n' "$node_id"
}

cc_proposed_member_count() {
  local nodes_file="${1:?nodes file required}" id name ip state count=0
  while IFS=$'\t' read -r id name ip state; do
    [[ -z "$id" ]] && continue
    case "$state" in
      active|pending_add) ((count += 1)) ;;
      pending_remove) ;;
      *) cc_error "onbekende node status '$state' in $nodes_file"; return 1 ;;
    esac
  done < "$nodes_file"
  printf '%s\n' "$count"
}

cc_health_reachable() {
  local ip="${1:-}" iface="${2:-}" port="${3:-$CC_DEFAULT_HEALTH_PORT}" response
  cc_valid_ipv4 "$ip" || return 1
  [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] || return 1
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
  command -v curl >/dev/null 2>&1 || return 1
  response="$(curl --interface "$iface" --connect-timeout 2 --max-time 3 --fail --silent "http://$ip:$port/health" 2>/dev/null)" || return 1
  [[ "$response" == "healthy" ]]
}

cc_write_active_workers() {
  local state_dir="${1:?state directory required}" active_file id name ip state tmp port
  active_file="$(cc_active_file "$state_dir")"
  [[ -f "$active_file" ]] || { cc_error "active.tsv ontbreekt in $state_dir"; return 1; }
  port="$(cc_config_get "$state_dir/cluster.conf" worker_port 2>/dev/null || printf '%s' "$CC_DEFAULT_WORKER_PORT")"
  tmp="$state_dir/workers.txt.tmp.$$"
  : > "$tmp"
  while IFS=$'\t' read -r id name ip state; do
    [[ "$state" == "active" && "$id" != "1" ]] && printf '%s:%s\n' "$ip" "$port" >> "$tmp"
  done < "$active_file"
  mv -f -- "$tmp" "$state_dir/workers.txt"
}

cc_recover_inventory() {
  local state_dir="${1:?state directory required}" active_file marker next backup tmp backup_tmp
  active_file="$(cc_active_file "$state_dir")"
  marker="$state_dir/.apply-in-progress"
  next="$state_dir/.apply-next.tsv"
  backup="$state_dir/.apply-backup.tsv"
  [[ -f "$marker" ]] || return 0
  [[ -f "$active_file" && -f "$next" && -f "$backup" ]] || { cc_error 'onvolledige inventory-transactie; active.tsv en transactionele herstelbestanden zijn bewaard'; return 1; }
  if cmp -s -- "$active_file" "$next"; then
    backup_tmp="$active_file.bak.recover.$$"
    cp -- "$backup" "$backup_tmp" && mv -f -- "$backup_tmp" "$active_file.bak" || { rm -f -- "$backup_tmp"; cc_error 'rollback-snapshot kon na een onderbroken apply niet worden hersteld'; return 1; }
    tmp="$state_dir/nodes.tsv.recover.$$"
    cp -- "$active_file" "$tmp" && mv -f -- "$tmp" "$state_dir/nodes.tsv" || { rm -f -- "$tmp"; cc_error 'nodes.tsv kon na een onderbroken apply niet worden hersteld'; return 1; }
  fi
  rm -f -- "$marker" "$next" "$backup"
  cc_write_active_workers "$state_dir" || printf 'Waarschuwing: workers.txt-cache kon niet worden vernieuwd; active.tsv blijft leidend.\n' >&2
  printf 'Onderbroken inventariswijziging hersteld vanaf de vastgelegde active.tsv.\n' >&2
}

cc_apply_inventory() {
  local state_dir="${1:?state directory required}" skip_probe="${2:-0}"
  local nodes_file active_file cluster_file node_file max_nodes port health_port count id name ip state root_seen=0 tmp next marker marker_tmp backup backup_tmp p2p_if transport subnet
  nodes_file="$(cc_nodes_file "$state_dir")"
  active_file="$(cc_active_file "$state_dir")"
  cluster_file="$state_dir/cluster.conf"
  node_file="$state_dir/node.conf"
  [[ -f "$nodes_file" && -f "$active_file" && -f "$cluster_file" ]] || { cc_error "cluster.conf, active.tsv of nodes.tsv ontbreekt in $state_dir"; return 1; }
  max_nodes="$(cc_config_get "$cluster_file" max_nodes 2>/dev/null || printf '%s' "$CC_DEFAULT_MAX_NODES")"
  port="$(cc_config_get "$cluster_file" worker_port 2>/dev/null || printf '%s' "$CC_DEFAULT_WORKER_PORT")"
  health_port="$(cc_config_get "$cluster_file" health_port 2>/dev/null || printf '%s' "$CC_DEFAULT_HEALTH_PORT")"
  p2p_if="$(cc_config_get "$node_file" p2p_if 2>/dev/null || true)"
  transport="$(cc_config_get "$node_file" transport 2>/dev/null || printf 'nic2')"
  subnet="$(cc_config_get "$cluster_file" subnet 2>/dev/null || printf '%s' "$CC_DEFAULT_SUBNET")"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || { cc_error 'ongeldige workerpoort in cluster.conf'; return 1; }
  [[ "$health_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$health_port >= 1 && 10#$health_port <= 65535 )) || { cc_error 'ongeldige health-poort in cluster.conf'; return 1; }
  [[ "$max_nodes" =~ ^[0-9]+$ ]] && (( max_nodes >= 1 && max_nodes <= CC_DEFAULT_MAX_NODES )) || { cc_error "max_nodes moet tussen 1 en $CC_DEFAULT_MAX_NODES liggen voor de huidige runtime/modelconfiguratie"; return 1; }
  count="$(cc_proposed_member_count "$nodes_file")" || return 1
  valid_cluster_size "$count" "$max_nodes" || { cc_error "totaal $count is ongeldig voor dit model; geldige aantallen tot $max_nodes zijn 1, 2, 4 of 8"; return 1; }

  while IFS=$'\t' read -r id name ip state; do
    [[ -z "$id" ]] && continue
    cc_valid_node_ipv4 "$ip" "$transport" "$subnet" || { cc_error "node $id heeft een ongeldig cluster-IP voor transport $transport"; return 1; }
    if [[ "$id" == "1" && ( "$state" == "active" || "$state" == "pending_add" ) ]]; then root_seen=1; fi
    [[ "$state" == "pending_remove" ]] && continue
    [[ "$id" == "1" ]] && continue
    if [[ "$skip_probe" != "1" ]] && ! cc_health_reachable "$ip" "$p2p_if" "$health_port"; then
      cc_error "worker $id ($ip) heeft geen gezonde readiness-service via cluster-interface $p2p_if; actieve inventaris blijft ongewijzigd"
      return 1
    fi
  done < "$nodes_file"
  (( root_seen == 1 )) || { cc_error "root node ID 1 ontbreekt"; return 1; }

  next="$state_dir/.apply-next.tsv"
  marker="$state_dir/.apply-in-progress"
  backup="$state_dir/.apply-backup.tsv"
  tmp="$next.tmp.$$"
  : > "$tmp"
  while IFS=$'\t' read -r id name ip state; do
    [[ -z "$id" || "$state" == "pending_remove" ]] && continue
    printf '%s\t%s\t%s\tactive\n' "$id" "$name" "$ip" >> "$tmp"
  done < "$nodes_file"
  mv -f -- "$tmp" "$next" || { rm -f -- "$tmp"; return 1; }
  if cmp -s -- "$active_file" "$next"; then
    rm -f -- "$next"
    tmp="$nodes_file.tmp.$$"
    cp -- "$active_file" "$tmp" && mv -f -- "$tmp" "$nodes_file" || { rm -f -- "$tmp"; return 1; }
    cc_write_active_workers "$state_dir" || printf 'Waarschuwing: workers.txt-cache kon niet worden vernieuwd; active.tsv blijft leidend.\n' >&2
    printf 'De voorgestelde inventaris is gelijk aan de actieve cluster; rollback-snapshot blijft ongewijzigd.\n'
    return 0
  fi
  backup_tmp="$backup.tmp.$$"
  cp -- "$active_file" "$backup_tmp" && mv -f -- "$backup_tmp" "$backup" || { rm -f -- "$backup_tmp" "$next"; return 1; }
  marker_tmp="$marker.tmp.$$"
  printf 'started\n' > "$marker_tmp" && mv -f -- "$marker_tmp" "$marker" || { rm -f -- "$marker_tmp" "$next" "$backup"; return 1; }
  tmp="$active_file.commit.$$"
  cp -- "$next" "$tmp" && mv -f -- "$tmp" "$active_file" || { rm -f -- "$tmp"; return 1; }
  backup_tmp="$active_file.bak.commit.$$"
  cp -- "$backup" "$backup_tmp" && mv -f -- "$backup_tmp" "$active_file.bak" || { rm -f -- "$backup_tmp"; cc_error 'active.tsv is committed; rollback-snapshot recovery follows at the next clusterctl command'; return 1; }
  tmp="$nodes_file.tmp.$$"
  cp -- "$active_file" "$tmp" && mv -f -- "$tmp" "$nodes_file" || { rm -f -- "$tmp"; cc_error 'active.tsv is committed; nodes.tsv herstel volgt bij de volgende clusterctl-opdracht'; return 1; }
  rm -f -- "$marker" "$next" "$backup"
  cc_write_active_workers "$state_dir" || printf 'Waarschuwing: workers.txt-cache kon niet worden vernieuwd; active.tsv blijft leidend.\n' >&2
  printf 'Actieve cluster bijgewerkt naar %s nodes. Herstart de root-inferentie om deze workerlijst te gebruiken.\n' "$count"
}

cc_rollback_inventory() {
  local state_dir="${1:?state directory required}" nodes_file active_file tmp next marker marker_tmp backup backup_tmp
  nodes_file="$(cc_nodes_file "$state_dir")"
  active_file="$(cc_active_file "$state_dir")"
  if [[ -f "$nodes_file" && -f "$active_file" ]] && ! cmp -s -- "$nodes_file" "$active_file"; then
    tmp="$nodes_file.tmp.$$"
    cp -- "$active_file" "$tmp" || return 1
    mv -f -- "$tmp" "$nodes_file" || { rm -f -- "$tmp"; return 1; }
    cc_write_active_workers "$state_dir" || printf 'Waarschuwing: workers.txt-cache kon niet worden vernieuwd; active.tsv blijft leidend.\n' >&2
    printf 'Openstaande wijzigingen verwijderd; de vastgelegde cluster is ongewijzigd.\n'
    return 0
  fi
  [[ -f "$active_file.bak" ]] || { cc_error "geen eerdere actieve inventaris gevonden"; return 1; }
  next="$state_dir/.apply-next.tsv"
  marker="$state_dir/.apply-in-progress"
  backup="$state_dir/.apply-backup.tsv"
  tmp="$next.tmp.$$"
  cp -- "$active_file.bak" "$tmp" && mv -f -- "$tmp" "$next" || { rm -f -- "$tmp"; return 1; }
  backup_tmp="$backup.tmp.$$"
  cp -- "$active_file" "$backup_tmp" && mv -f -- "$backup_tmp" "$backup" || { rm -f -- "$backup_tmp" "$next"; return 1; }
  marker_tmp="$marker.tmp.$$"
  printf 'rollback\n' > "$marker_tmp" && mv -f -- "$marker_tmp" "$marker" || { rm -f -- "$marker_tmp" "$next" "$backup"; return 1; }
  tmp="$active_file.rollback.$$"
  cp -- "$next" "$tmp" && mv -f -- "$tmp" "$active_file" || { rm -f -- "$tmp"; return 1; }
  backup_tmp="$active_file.bak.rollback.$$"
  cp -- "$backup" "$backup_tmp" && mv -f -- "$backup_tmp" "$active_file.bak" || { rm -f -- "$backup_tmp"; return 1; }
  tmp="$nodes_file.tmp.$$"
  cp -- "$active_file" "$tmp" && mv -f -- "$tmp" "$nodes_file" || { rm -f -- "$tmp"; return 1; }
  rm -f -- "$marker" "$next" "$backup"
  cc_write_active_workers "$state_dir" || printf 'Waarschuwing: workers.txt-cache kon niet worden vernieuwd; active.tsv blijft leidend.\n' >&2
  printf 'Vorige vastgelegde clusterinventaris hersteld; openstaande wijzigingen zijn verwijderd.\n'
}

cc_local_config() {
  local key="${1:?key required}"
  cc_config_get "${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}/node.conf" "$key"
}

cc_local_transport() {
  cc_local_config transport 2>/dev/null || printf 'nic2\n'
}

cc_root_only() {
  [[ "$(cc_local_config role 2>/dev/null || true)" == "root" ]] || { cc_error "dit commando kan alleen op de root-node worden gebruikt"; return 1; }
}

cc_require_runtime() {
  [[ -x "${CC_RUNTIME_DIR:-$CC_DEFAULT_RUNTIME_DIR}/dllama" ]] || { cc_error "dllama ontbreekt; voer de ComputeCluster-installatie uit"; return 1; }
}

cc_worker_args() {
  local state_dir="${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}" active_file cluster_file node_file
  local worker_port subnet transport node_ip id name ip state extra root_seen=0
  active_file="$(cc_active_file "$state_dir")"
  cluster_file="$state_dir/cluster.conf"
  node_file="$state_dir/node.conf"
  [[ -f "$active_file" && -f "$cluster_file" ]] || { cc_error 'active.tsv of cluster.conf ontbreekt; veilige workerlijst kan niet worden bepaald'; return 1; }
  worker_port="$(cc_config_get "$cluster_file" worker_port 2>/dev/null || printf '%s' "$CC_DEFAULT_WORKER_PORT")"
  subnet="$(cc_config_get "$cluster_file" subnet 2>/dev/null || printf '%s' "$CC_DEFAULT_SUBNET")"
  transport="$(cc_config_get "$node_file" transport 2>/dev/null || printf 'nic2')"
  [[ "$worker_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$worker_port >= 1 && 10#$worker_port <= 65535 )) || { cc_error 'ongeldige workerpoort in cluster.conf'; return 1; }
  if [[ "$transport" == 'nic2' ]]; then
    cc_valid_subnet24 "$subnet" || { cc_error 'ongeldig P2P-subnet in cluster.conf'; return 1; }
  elif [[ "$transport" == 'tailscale' ]]; then
    [[ "$subnet" == '100.64.0.0/10' ]] || { cc_error 'ongeldig Tailscale-bereik in cluster.conf'; return 1; }
  else
    cc_error "onbekend transport '$transport' in node.conf"
    return 1
  fi
  node_ip="$(cc_config_get "$node_file" p2p_ip 2>/dev/null || true)"
  node_ip="${node_ip%/*}"
  cc_valid_node_ipv4 "$node_ip" "$transport" "$subnet" || { cc_error 'lokaal cluster-IP past niet bij het opgeslagen transport'; return 1; }
  while IFS=$'\t' read -r id name ip state extra || [[ -n "$id$name$ip$state$extra" ]]; do
    [[ -n "$id" ]] || continue
    [[ -z "$extra" && "$state" == 'active' && "$id" =~ ^[0-9]{1,3}$ ]] || { cc_error 'active.tsv bevat een ongeldige of niet-actieve rij'; return 1; }
    (( 10#$id >= 1 && 10#$id <= 254 )) || { cc_error "active.tsv bevat ongeldig node-ID $id"; return 1; }
    cc_valid_node_name "$name" || { cc_error "active.tsv bevat een ongeldige naam voor node $id"; return 1; }
    cc_valid_node_ipv4 "$ip" "$transport" "$subnet" || { cc_error "active.tsv bevat een IP buiten transportbereik $subnet"; return 1; }
    if (( 10#$id == 1 )); then
      (( root_seen == 0 )) || { cc_error 'active.tsv bevat meerdere root-rijen'; return 1; }
      [[ -z "$node_ip" || "${node_ip%/*}" == "$ip" ]] || { cc_error 'root-IP in active.tsv wijkt af van node.conf'; return 1; }
      root_seen=1
    else
      printf '%s:%s\n' "$ip" "$worker_port"
    fi
  done < "$active_file"
  (( root_seen == 1 )) || { cc_error 'active.tsv bevat geen actieve root-node ID 1'; return 1; }
}

cc_require_firewall() {
  local iface ip subnet rules transport root_ip
  command -v nft >/dev/null 2>&1 || { cc_error 'nftables ontbreekt; ComputeCluster-verkeer wordt niet gestart'; return 1; }
  iface="$(cc_local_config p2p_if 2>/dev/null || true)"
  transport="$(cc_local_config transport 2>/dev/null || printf 'nic2')"
  ip="$(cc_local_config p2p_ip 2>/dev/null || true)"
  ip="${ip%/*}"
  subnet="$(cc_config_get "${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}/cluster.conf" subnet 2>/dev/null || cc_local_config subnet 2>/dev/null || true)"
  [[ -n "$iface" && -n "$ip" && -n "$subnet" ]] || { cc_error 'node.conf of cluster.conf mist netwerkidentiteit'; return 1; }
  if [[ "$transport" == 'tailscale' ]]; then
    [[ "$iface" == 'tailscale0' && "$subnet" == '100.64.0.0/10' ]] && cc_valid_tailscale_ipv4 "$ip" || { cc_error 'ongeldige Tailscale-identiteit in clusterconfiguratie'; return 1; }
  else
    [[ "$iface" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] && cc_valid_ipv4 "$ip" && cc_valid_subnet24 "$subnet" || { cc_error 'ongeldige netwerkidentiteit in clusterconfiguratie'; return 1; }
  fi
  rules="$(nft list chain inet computecluster input 2>/dev/null)" || { cc_error 'actieve ComputeCluster nftables-filter ontbreekt'; return 1; }
  if [[ "$transport" == 'tailscale' ]]; then
    grep -Fq "iifname \"$iface\" ip daddr $ip ip saddr 100.64.0.0/10 tcp dport 9999 accept" <<< "$rules" || { cc_error 'actieve Tailscale-worker-toestaanregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip ip saddr 100.64.0.0/10 tcp dport 9998 accept" <<< "$rules" || { cc_error 'actieve Tailscale-API-toestaanregel ontbreekt in het nftables-filter'; return 1; }
    root_ip="$(cc_local_config root_ip 2>/dev/null || true)"
    cc_valid_tailscale_ipv4 "$root_ip" || { cc_error 'ongeldig root-Tailscale-IP in node.conf'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip ip saddr $root_ip tcp dport 9997 accept" <<< "$rules" || { cc_error 'actieve Tailscale-health-toestaanregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname != \"lo\" iifname != \"$iface\" tcp dport { 9997, 9998, 9999 } drop" <<< "$rules" || { cc_error 'actieve niet-Tailscale-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip tcp dport 9999 drop" <<< "$rules" || { cc_error 'actieve Tailscale-worker-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip tcp dport 9998 drop" <<< "$rules" || { cc_error 'actieve Tailscale-API-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip tcp dport 9997 drop" <<< "$rules" || { cc_error 'actieve Tailscale-health-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
  else
    grep -Fq "iifname \"$iface\" ip daddr $ip ip saddr $subnet tcp dport 9999 accept" <<< "$rules" || { cc_error 'actieve worker-toestaanregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip tcp dport 9999 drop" <<< "$rules" || { cc_error 'actieve worker-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip tcp dport 9998 drop" <<< "$rules" || { cc_error 'actieve API-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname \"$iface\" ip daddr $ip tcp dport 9997 drop" <<< "$rules" || { cc_error 'actieve health-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
    grep -Fq "iifname != \"lo\" iifname != \"$iface\" tcp dport { 9997, 9998, 9999 } drop" <<< "$rules" || { cc_error 'actieve NIC1-blokkeerregel ontbreekt in het nftables-filter'; return 1; }
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet computecluster-firewall.service || { cc_error 'computecluster-firewall.service is niet actief'; return 1; }
  fi
}

cc_root_model_args() {
  local state_dir="${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}" cluster_file
  local model_name model_path tokenizer_path buffer_type max_seq threads
  cluster_file="$state_dir/cluster.conf"
  model_name="$(cc_config_get "$cluster_file" model 2>/dev/null || printf '%s' "$CC_DEFAULT_MODEL")"
  model_path="$(cc_config_get "$cluster_file" model_path 2>/dev/null || printf '%s/%s/dllama_model_%s.m' "$CC_DEFAULT_DATA_DIR" "$model_name" "$model_name")"
  tokenizer_path="$(cc_config_get "$cluster_file" tokenizer_path 2>/dev/null || printf '%s/%s/dllama_tokenizer_%s.t' "$CC_DEFAULT_DATA_DIR" "$model_name" "$model_name")"
  buffer_type="$(cc_config_get "$cluster_file" buffer_float_type 2>/dev/null || printf 'q80')"
  max_seq="$(cc_config_get "$cluster_file" max_seq_len 2>/dev/null || printf '4096')"
  threads="$(cc_local_config threads 2>/dev/null || printf '1')"
  [[ -f "$model_path" && -f "$tokenizer_path" ]] || { cc_error "model of tokenizer ontbreekt; voer clusterctl model-download uit"; return 1; }
  printf '%s\n' "$model_path" "$tokenizer_path" "$buffer_type" "$max_seq" "$threads"
}

cc_run_llm() {
  local mode="${1:?mode required}" state_dir="${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}" runtime_dir="${CC_RUNTIME_DIR:-$CC_DEFAULT_RUNTIME_DIR}"
  shift
  cc_root_only || return 1
  cc_require_runtime || return 1
  if [[ "$mode" == 'api' ]]; then cc_require_firewall || return 1; fi
  local -a model_values worker_values cmd
  local model_output worker_output
  model_output="$(cc_root_model_args)" || return 1
  mapfile -t model_values <<< "$model_output"
  worker_output="$(cc_worker_args)" || return 1
  worker_values=()
  if [[ -n "$worker_output" ]]; then mapfile -t worker_values <<< "$worker_output"; fi
  cmd=("$runtime_dir/dllama")
  case "$mode" in
    api) cmd=("$runtime_dir/dllama-api") ;;
    infer) cmd+=(inference) ;;
    chat) cmd+=(chat) ;;
    *) cc_error "onbekende modelmodus: $mode"; return 1 ;;
  esac
  cmd+=(--model "${model_values[0]}" --tokenizer "${model_values[1]}" --buffer-float-type "${model_values[2]}" --nthreads "${model_values[4]}" --max-seq-len "${model_values[3]}")
  if (( ${#worker_values[@]} > 0 )); then cmd+=(--workers "${worker_values[@]}"); fi
  if [[ "$mode" == "infer" ]]; then
    local prompt='Hallo, vertel kort wat een CPU-cluster doet.' steps=32
    while (( $# > 0 )); do
      case "$1" in
        --prompt) (( $# >= 2 )) || { cc_error '--prompt verwacht tekst'; return 1; }; prompt="$2"; shift 2 ;;
        --steps) (( $# >= 2 )) || { cc_error '--steps verwacht een getal'; return 1; }; steps="$2"; shift 2 ;;
        *) cc_error "onbekende inferentieoptie: $1"; return 1 ;;
      esac
    done
    [[ "$steps" =~ ^[0-9]+$ ]] && (( steps > 0 )) || { cc_error 'steps moet een positief getal zijn'; return 1; }
    cmd+=(--steps "$steps" --prompt "$prompt")
  elif [[ "$mode" == "api" ]]; then
    local root_ip api_port
    root_ip="$(cc_local_config p2p_ip 2>/dev/null || true)"
    root_ip="${root_ip%/*}"
    api_port="$(cc_config_get "$state_dir/cluster.conf" api_port 2>/dev/null || printf '%s' "$CC_DEFAULT_API_PORT")"
    cc_valid_ipv4 "$root_ip" || { cc_error 'ongeldig lokaal cluster-IP in node.conf'; return 1; }
    cmd+=(--host "$root_ip" --port "$api_port")
  fi
  if [[ "$mode" == 'api' ]]; then
    local api_status
    command -v flock >/dev/null 2>&1 || { cc_error 'flock ontbreekt; API wordt niet gestart zonder uninstall-lock'; return 1; }
    if flock -n -x -E 75 "$state_dir/.api.lock" "${cmd[@]}"; then return 0; else api_status=$?; fi
    if (( api_status == 75 )); then cc_error 'er draait al een ComputeCluster API-server'; return 1; fi
    return "$api_status"
  fi
  exec "${cmd[@]}"
}

cc_show_status() {
  local state_dir="${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}" role node_id iface p2p_ip transport
  role="$(cc_local_config role 2>/dev/null || true)"
  node_id="$(cc_local_config node_id 2>/dev/null || true)"
  iface="$(cc_local_config p2p_if 2>/dev/null || true)"
  p2p_ip="$(cc_local_config p2p_ip 2>/dev/null || true)"
  transport="$(cc_local_transport)"
  printf 'Rol: %s\nNode-ID: %s\nTransport: %s\nCluster-interface: %s\nCluster-IP: %s\n' "$role" "$node_id" "$transport" "$iface" "$p2p_ip"
  if command -v ip >/dev/null 2>&1 && [[ -n "$iface" ]]; then
    printf '\nInterface:\n'
    ip -br addr show dev "$iface" || true
    printf '\nDefault route:\n'
    ip route show default || true
    printf '\nInterface-counters:\n'
    ip -s link show dev "$iface" || true
  fi
  if [[ "$transport" == 'tailscale' ]] && command -v tailscale >/dev/null 2>&1; then
    printf '\nTailscale-status:\n'
    tailscale status || true
  fi
  if command -v systemctl >/dev/null 2>&1 && [[ "$role" == "worker" ]]; then
    printf '\nWorker-service: '
    systemctl is-active computecluster-worker.service || true
  fi
  if [[ "$role" == "root" && -f "$state_dir/nodes.tsv" ]]; then
    printf '\nVoorgestelde nodes:\n'
    cat "$state_dir/nodes.tsv"
    printf '\nVastgelegde workers:\n'
    cc_worker_args || return 1
  fi
}

cc_check() {
  local state_dir="${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}" role iface expected_ip current_default health_port id name ip state extra transport subnet current_tailscale_ip
  role="$(cc_local_config role 2>/dev/null || true)"
  iface="$(cc_local_config p2p_if 2>/dev/null || true)"
  expected_ip="$(cc_local_config p2p_ip 2>/dev/null || true)"
  expected_ip="${expected_ip%/*}"
  transport="$(cc_local_transport)"
  subnet="$(cc_config_get "$state_dir/cluster.conf" subnet 2>/dev/null || cc_local_config subnet 2>/dev/null || printf '%s' "$CC_DEFAULT_SUBNET")"
  [[ -n "$role" && -n "$iface" && -n "$expected_ip" ]] || { cc_error 'node.conf mist rol, p2p_if of p2p_ip'; return 1; }
  command -v ip >/dev/null 2>&1 || { cc_error 'iproute2 ontbreekt'; return 1; }
  ip link show dev "$iface" >/dev/null 2>&1 || { cc_error "interface $iface ontbreekt"; return 1; }
  cc_valid_node_ipv4 "$expected_ip" "$transport" "$subnet" || { cc_error "ongeldig lokaal cluster-IP voor transport $transport"; return 1; }
  ip -4 addr show dev "$iface" | grep -Fq "$expected_ip/" || { cc_error "cluster-IP $expected_ip ontbreekt op $iface"; return 1; }
  if [[ "$transport" == 'tailscale' ]]; then
    command -v tailscale >/dev/null 2>&1 || { cc_error 'tailscale CLI ontbreekt'; return 1; }
    current_tailscale_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
    [[ "$current_tailscale_ip" == "$expected_ip" ]] || { cc_error "opgeslagen Tailscale-IP $expected_ip wijkt af van het huidige IP '${current_tailscale_ip:-geen}'"; return 1; }
  elif [[ "$transport" == 'nic2' ]]; then
    current_default="$(ip route show default | head -n1)"
    [[ "$current_default" != *" dev $iface"* ]] || { cc_error 'default route staat op P2P-interface; NIC 1 hoort default route te behouden'; return 1; }
  else
    cc_error "onbekend transport '$transport' in node.conf"
    return 1
  fi
  cc_require_firewall || return 1
  if [[ "$role" == "worker" ]]; then
    systemctl is-active --quiet computecluster-worker.service || { cc_error 'worker-service draait niet'; return 1; }
  elif [[ "$role" == "root" ]]; then
    [[ -f "$state_dir/active.tsv" ]] || { cc_error 'active.tsv ontbreekt'; return 1; }
    health_port="$(cc_config_get "$state_dir/cluster.conf" health_port 2>/dev/null || printf '%s' "$CC_DEFAULT_HEALTH_PORT")"
    while IFS=$'\t' read -r id name ip state extra; do
      [[ "$state" == "active" && "$id" != "1" ]] || continue
      cc_health_reachable "$ip" "$iface" "$health_port" || { cc_error "worker $id op $ip is niet healthy via ${transport}-interface $iface"; return 1; }
    done < "$state_dir/active.tsv"
  fi
  printf 'OK: transport %s, cluster-IP en actieve workers zijn bereikbaar.\n' "$transport"
}

cc_init() {
  local state_dir="${CC_STATE_DIR:-$CC_DEFAULT_STATE_DIR}" role node_id node_name p2p_ip subnet transport
  role="$(cc_local_config role 2>/dev/null || true)"
  node_id="$(cc_local_config node_id 2>/dev/null || true)"
  node_name="$(cc_local_config node_name 2>/dev/null || printf 'root')"
  p2p_ip="$(cc_local_config p2p_ip 2>/dev/null || true)"
  transport="$(cc_local_transport)"
  subnet="$(cc_config_get "$state_dir/cluster.conf" subnet 2>/dev/null || cc_local_config subnet 2>/dev/null || printf '%s' "$CC_DEFAULT_SUBNET")"
  [[ "$role" == "root" && "$node_id" == "1" ]] || { cc_error 'clusterctl init kan alleen op root node ID 1'; return 1; }
  [[ -n "$p2p_ip" ]] || { cc_error 'node.conf mist p2p_ip'; return 1; }
  p2p_ip="${p2p_ip%/*}"
  cc_valid_node_ipv4 "$p2p_ip" "$transport" "$subnet" || { cc_error 'root-IP past niet bij het opgeslagen transport'; return 1; }
  if [[ "$transport" == 'tailscale' ]]; then
    [[ "$subnet" == '100.64.0.0/10' ]] || { cc_error 'node.conf bevat een ongeldig Tailscale-bereik'; return 1; }
  fi
  mkdir -p -- "$state_dir"
  [[ ! -e "$state_dir/nodes.tsv" && ! -e "$state_dir/active.tsv" ]] || { cc_error 'clusterinventaris bestaat al; init overschrijft geen bestaande cluster'; return 1; }
  printf 'schema_version=1\nsubnet=%s\nworker_port=%s\napi_port=%s\nhealth_port=%s\nmodel=%s\nmodel_path=%s/%s/dllama_model_%s.m\ntokenizer_path=%s/%s/dllama_tokenizer_%s.t\nbuffer_float_type=q80\nmax_seq_len=4096\nmax_nodes=%s\n' \
    "$subnet" "$CC_DEFAULT_WORKER_PORT" "$CC_DEFAULT_API_PORT" "$CC_DEFAULT_HEALTH_PORT" "$CC_DEFAULT_MODEL" "$CC_DEFAULT_DATA_DIR" "$CC_DEFAULT_MODEL" "$CC_DEFAULT_MODEL" "$CC_DEFAULT_DATA_DIR" "$CC_DEFAULT_MODEL" "$CC_DEFAULT_MODEL" "$CC_DEFAULT_MAX_NODES" > "$state_dir/cluster.conf"
  printf '1\t%s\t%s\tactive\n' "$node_name" "${p2p_ip%/*}" > "$state_dir/nodes.tsv"
  cp -- "$state_dir/nodes.tsv" "$state_dir/active.tsv"
  : > "$state_dir/workers.txt"
  printf 'Root-inventaris aangemaakt voor %s (%s).\n' "$node_name" "${p2p_ip%/*}"
}

cc_usage() {
  cat <<'EOF'
ComputeCluster CLI

Gebruik:
  clusterctl init
  clusterctl list
  clusterctl add-node --id N --name NAAM [--ip IPV4]
  clusterctl remove-node --id N
  clusterctl apply
  clusterctl rollback
  clusterctl status
  clusterctl check
  clusterctl chat
  clusterctl infer [--prompt TEKST] [--steps N]
  clusterctl api

Clusterbeheercommando's moeten op de root-node worden uitgevoerd.
EOF
}

cc_dispatch() {
  local command="${1:-help}" state_dir="${COMPUTECLUSTER_STATE_DIR:-$CC_DEFAULT_STATE_DIR}" id name ip
  shift || true
  case "$command" in
    help|-h|--help) cc_usage ;;
    init) CC_STATE_DIR="$state_dir" cc_init ;;
    list)
      cc_root_only || return 1
      [[ -f "$state_dir/nodes.tsv" ]] || { cc_error 'nodes.tsv ontbreekt'; return 1; }
      printf 'ID\tNAAM\tCLUSTER-IP\tSTATUS\n'
      cat "$state_dir/nodes.tsv"
      ;;
    add-node)
      cc_root_only || return 1
      [[ "${1:-}" == "--id" && -n "${2:-}" && "${3:-}" == "--name" && -n "${4:-}" ]] || { cc_error 'gebruik: clusterctl add-node --id N --name NAAM [--ip IPV4]'; return 1; }
      id="$2"; name="$4"; shift 4; ip=""
      if [[ "${1:-}" == "--ip" && -n "${2:-}" ]]; then ip="$2"; shift 2; fi
      (( $# == 0 )) || { cc_error 'onverwacht extra argument'; return 1; }
      stage_add_node "$state_dir" "$id" "$name" "$ip"
      ;;
    remove-node)
      cc_root_only || return 1
      [[ "${1:-}" == "--id" && -n "${2:-}" ]] || { cc_error 'gebruik: clusterctl remove-node --id N'; return 1; }
      stage_remove_node "$state_dir" "$2"
      ;;
    apply)
      cc_root_only || return 1
      cc_apply_inventory "$state_dir"
      ;;
    rollback)
      cc_root_only || return 1
      cc_rollback_inventory "$state_dir"
      ;;
    status) CC_STATE_DIR="$state_dir" cc_show_status ;;
    check) CC_STATE_DIR="$state_dir" cc_check ;;
    chat|infer|api) CC_STATE_DIR="$state_dir" cc_run_llm "$command" "$@" ;;
    *) cc_error "onbekend commando: $command"; cc_usage; return 1 ;;
  esac
}

cc_main() {
  local command="${1:-help}" state_dir="${COMPUTECLUSTER_STATE_DIR:-$CC_DEFAULT_STATE_DIR}"
  local lock_fd result
  case "$command" in
    init|add-node|remove-node|apply|rollback)
      mkdir -p -- "$state_dir" || return 1
      command -v flock >/dev/null 2>&1 || { cc_error 'flock ontbreekt; inventory wordt niet gewijzigd zonder schrijverslot'; return 1; }
      exec {lock_fd}> "$state_dir/.inventory.lock" || { cc_error 'inventory-lock kon niet worden geopend'; return 1; }
      flock -x "$lock_fd" || { exec {lock_fd}>&-; cc_error 'inventory-lock kon niet worden verkregen'; return 1; }
      if ! cc_recover_inventory "$state_dir"; then
        flock -u "$lock_fd" || true
        exec {lock_fd}>&-
        return 1
      fi
      if cc_dispatch "$@"; then result=0; else result=$?; fi
      flock -u "$lock_fd" || true
      exec {lock_fd}>&-
      return "$result"
      ;;
    *) cc_dispatch "$@" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -Eeuo pipefail
  cc_main "$@"
fi
