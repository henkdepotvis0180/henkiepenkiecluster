#!/usr/bin/env bash
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

JOB_UID="${1:-}"
JOB_GID="${2:-}"
ROLE="${3:-}"
EXPECTED_SLURM_UID="${4:-0}"
EXPECTED_SLURM_GID="${5:-0}"
EXPECTED_MUNGE_UID="${6:-0}"
EXPECTED_MUNGE_GID="${7:-0}"
STAGED_CONFIG=/tmp/computecluster-slurm.conf
STAGED_KEY=/tmp/computecluster-munge.key
STAGED_HELPER=/tmp/computecluster-slurm-node-setup.sh
STATE_DIR=/etc/computecluster/slurm
MANAGED_MARKER="$STATE_DIR/managed-by-computecluster"

die() { printf 'FOUT: %s\n' "$*" >&2; exit 1; }

[[ "$JOB_UID" =~ ^[0-9]{4,5}$ && "$JOB_GID" =~ ^[0-9]{4,5}$ ]] || die 'ongeldige UID/GID voor clusterjob.'
[[ "$ROLE" == root || "$ROLE" == worker ]] || die 'rol moet root of worker zijn.'
[[ "$EXPECTED_SLURM_UID" =~ ^[0-9]+$ && "$EXPECTED_SLURM_GID" =~ ^[0-9]+$ \
  && "$EXPECTED_MUNGE_UID" =~ ^[0-9]+$ && "$EXPECTED_MUNGE_GID" =~ ^[0-9]+$ ]] \
  || die 'ongeldige verwachte UID/GID voor de Slurm- of MUNGE-serviceaccount.'

if (( EUID != 0 )); then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -- bash "$0" "$JOB_UID" "$JOB_GID" "$ROLE" \
      "$EXPECTED_SLURM_UID" "$EXPECTED_SLURM_GID" "$EXPECTED_MUNGE_UID" "$EXPECTED_MUNGE_GID"
  elif command -v su >/dev/null 2>&1; then
    printf 'Voer het rootwachtwoord van deze machine in voor de Slurm-installatie.\n'
    exec su -c "bash $STAGED_HELPER $JOB_UID $JOB_GID $ROLE $EXPECTED_SLURM_UID $EXPECTED_SLURM_GID $EXPECTED_MUNGE_UID $EXPECTED_MUNGE_GID" root
  else
    die 'geen sudo of su gevonden; voer node-setup.sh als root uit.'
  fi
fi

[[ -s "$STAGED_CONFIG" && -s "$STAGED_KEY" ]] || die 'de tijdelijke Slurm-configuratie of MUNGE-sleutel ontbreekt.'
[[ "$(stat -c '%s' "$STAGED_KEY")" == 1024 ]] || die 'de tijdelijke MUNGE-sleutel heeft een onverwachte grootte.'

if [[ ! -f "$MANAGED_MARKER" ]]; then
  if [[ -e /etc/slurm/slurm.conf || -e /etc/munge/munge.key ]] \
    || systemctl is-active --quiet slurmctld.service \
    || systemctl is-active --quiet slurmd.service \
    || systemctl is-active --quiet munge.service; then
    die 'er bestaat al een Slurm/MUNGE-configuratie die niet door ComputeCluster wordt beheerd; niets overschreven.'
  fi
fi

install -d -o root -g root -m 0755 "$STATE_DIR"
printf 'managed-by=ComputeCluster lab/slurm/setup.sh\n' > "$MANAGED_MARKER"
chown root:root "$MANAGED_MARKER"
chmod 0644 "$MANAGED_MARKER"

export DEBIAN_FRONTEND=noninteractive
apt-get update
packages=(munge slurmd slurm-client slurm-wlm-basic-plugins openmpi-bin libopenmpi-dev)
if [[ "$ROLE" == root ]]; then
  packages+=(slurmctld)
fi
apt-get install -y --no-install-recommends "${packages[@]}"

# Debian package hooks can start services before the shared key and config are installed.
systemctl stop slurmctld.service slurmd.service munge.service >/dev/null 2>&1 || true

[[ -x /usr/bin/srun || -x /usr/bin/srun-wlm ]] || die 'srun ontbreekt na het installeren van slurm-client.'
getent passwd munge >/dev/null || die 'het pakket munge heeft geen munge-gebruiker aangemaakt.'
getent group munge >/dev/null || die 'het pakket munge heeft geen munge-groep aangemaakt.'
getent passwd slurm >/dev/null || die 'de Slurm-pakketten hebben geen slurm-gebruiker aangemaakt.'
getent group slurm >/dev/null || die 'de Slurm-pakketten hebben geen slurm-groep aangemaakt.'

slurm_uid="$(id -u slurm)"
slurm_gid="$(id -g slurm)"
munge_uid="$(id -u munge)"
munge_gid="$(id -g munge)"
if [[ "$EXPECTED_SLURM_UID" != 0 ]]; then
  [[ "$slurm_uid" == "$EXPECTED_SLURM_UID" && "$slurm_gid" == "$EXPECTED_SLURM_GID" ]] \
    || die "Slurm-serviceaccount op $(hostname -s) heeft UID/GID $slurm_uid:$slurm_gid; cluster001 heeft $EXPECTED_SLURM_UID:$EXPECTED_SLURM_GID."
  [[ "$munge_uid" == "$EXPECTED_MUNGE_UID" && "$munge_gid" == "$EXPECTED_MUNGE_GID" ]] \
    || die "MUNGE-serviceaccount op $(hostname -s) heeft UID/GID $munge_uid:$munge_gid; cluster001 heeft $EXPECTED_MUNGE_UID:$EXPECTED_MUNGE_GID."
fi

group_line="$(getent group clusterjob || true)"
if [[ -n "$group_line" ]]; then
  existing_gid="$(cut -d: -f3 <<< "$group_line")"
  [[ "$existing_gid" == "$JOB_GID" ]] || die "groep clusterjob heeft GID $existing_gid; verwacht $JOB_GID."
else
  getent group "$JOB_GID" >/dev/null && die "GID $JOB_GID is al bezet op $(hostname -s)."
  groupadd --gid "$JOB_GID" clusterjob
fi

passwd_line="$(getent passwd clusterjob || true)"
if [[ -n "$passwd_line" ]]; then
  existing_uid="$(cut -d: -f3 <<< "$passwd_line")"
  existing_primary_gid="$(cut -d: -f4 <<< "$passwd_line")"
  [[ "$existing_uid" == "$JOB_UID" && "$existing_primary_gid" == "$JOB_GID" ]] \
    || die "gebruiker clusterjob heeft UID/GID $existing_uid/$existing_primary_gid; verwacht $JOB_UID/$JOB_GID."
else
  getent passwd "$JOB_UID" >/dev/null && die "UID $JOB_UID is al bezet op $(hostname -s)."
  useradd --uid "$JOB_UID" --gid "$JOB_GID" --create-home --home-dir /home/clusterjob --shell /bin/bash clusterjob
fi
passwd --lock clusterjob >/dev/null

install -d -o root -g root -m 0755 /etc/slurm
if [[ -e /etc/slurm/slurm.conf && ! -e "$STATE_DIR/slurm.conf.before-computecluster" ]]; then
  cp -a /etc/slurm/slurm.conf "$STATE_DIR/slurm.conf.before-computecluster"
fi
install -o root -g root -m 0644 "$STAGED_CONFIG" /etc/slurm/slurm.conf
install -o munge -g munge -m 0400 "$STAGED_KEY" /etc/munge/munge.key

printf 'username=clusterjob\nuid=%s\ngid=%s\n' "$JOB_UID" "$JOB_GID" > "$STATE_DIR/job-user.conf"
chown root:root "$STATE_DIR/job-user.conf"
chmod 0644 "$STATE_DIR/job-user.conf"

install -d -o root -g root -m 0755 /var/spool/slurmd
if [[ "$ROLE" == root ]]; then
  install -d -o slurm -g slurm -m 0755 /var/spool/slurmctld
fi

systemctl enable munge.service >/dev/null
systemctl restart munge.service
munge -n | unmunge >/dev/null || die 'MUNGE kon geen lokaal token valideren.'

if [[ "$ROLE" == root ]]; then
  systemctl enable slurmctld.service >/dev/null
  if systemctl is-active --quiet slurmctld.service; then
    systemctl restart slurmctld.service
  else
    systemctl start slurmctld.service
  fi
  systemctl enable slurmd.service >/dev/null
  if systemctl is-active --quiet slurmd.service; then
    systemctl restart slurmd.service
  else
    systemctl start slurmd.service
  fi
else
  systemctl enable slurmd.service >/dev/null
  if systemctl is-active --quiet slurmd.service; then
    systemctl restart slurmd.service
  else
    systemctl start slurmd.service
  fi
fi

rm -f -- "$STAGED_KEY" "$STAGED_CONFIG" "$STAGED_HELPER"
printf 'Slurm %s en MUNGE zijn ingericht op %s; clusterjob=%s:%s.\n' "$ROLE" "$(hostname -s)" "$JOB_UID" "$JOB_GID"

