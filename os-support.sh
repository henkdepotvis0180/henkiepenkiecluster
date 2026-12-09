#!/usr/bin/env bash

# Shared OS and NIC 2 filename selection for setup-cluster.sh and install.sh.
# Ubuntu Server's Netplan networkd files are named 10-netplan-*.network, so
# the cluster file must sort before them to take ownership of only the P2P NIC.

CC_P2P_NETWORK_BASENAME='20-computecluster-p2p.network'
CC_OS_LABEL=''

cc_detect_supported_os() {
  [[ -r /etc/os-release ]] || return 1
  # shellcheck disable=SC1091
  source /etc/os-release
  CC_OS_LABEL="${PRETTY_NAME:-${ID:-Linux} ${VERSION_ID:-}}"

  case "${ID:-}:${VERSION_ID:-}" in
    debian:13|debian:13.*)
      CC_P2P_NETWORK_BASENAME='20-computecluster-p2p.network'
      ;;
    ubuntu:26.04|ubuntu:26.04.*)
      CC_P2P_NETWORK_BASENAME='05-computecluster-p2p.network'
      ;;
    *) return 1 ;;
  esac

  return 0
}

cc_require_supported_os() {
  cc_detect_supported_os || return 1
  [[ "$(dpkg --print-architecture 2>/dev/null || true)" == 'amd64' ]] || return 1
  grep -qm1 -E '(^|[[:space:]])avx2([[:space:]]|$)' /proc/cpuinfo || return 1
}

# Keep old Debian installations working while allowing a fresh Ubuntu install.
# Only these two exact filenames are ever accepted from the state marker.
cc_resolve_network_basename() {
  local marker="$STATE_DIR/backups/p2p-network-file-name" recorded=''
  if [[ -f "$marker" ]]; then
    IFS= read -r recorded < "$marker" || true
    case "$recorded" in
      05-computecluster-p2p.network|20-computecluster-p2p.network) printf '%s\n' "$recorded"; return 0 ;;
      *) return 1 ;;
    esac
  fi
  if [[ -e "$STATE_DIR/backups/20-computecluster-p2p.network" ]]; then
    printf '%s\n' '20-computecluster-p2p.network'
    return 0
  fi
  if [[ -e "$STATE_DIR/backups/05-computecluster-p2p.network" ]]; then
    printf '%s\n' '05-computecluster-p2p.network'
    return 0
  fi
  if [[ -e "$STATE_DIR/backups/p2p-file-created" ]]; then
    if [[ -e /etc/systemd/network/20-computecluster-p2p.network && ! -e /etc/systemd/network/05-computecluster-p2p.network ]]; then
      printf '%s\n' '20-computecluster-p2p.network'
      return 0
    fi
    if [[ -e /etc/systemd/network/05-computecluster-p2p.network && ! -e /etc/systemd/network/20-computecluster-p2p.network ]]; then
      printf '%s\n' '05-computecluster-p2p.network'
      return 0
    fi
  fi
  printf '%s\n' "$CC_P2P_NETWORK_BASENAME"
}
