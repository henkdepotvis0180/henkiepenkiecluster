#!/bin/sh
set -eu
/usr/sbin/nft -f /etc/computecluster/firewall.nft
