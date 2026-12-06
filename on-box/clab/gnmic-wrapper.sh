#!/bin/sh
# Wrapper: loads secrets, fixes DNS for MGMT VRF, runs gnmic.
set -a
[ -f /mnt/flash/gnmic.env ] && . /mnt/flash/gnmic.env
set +a

# MGMT VRF uses dnsmasq on 127.0.0.1 (default VRF) — unreachable from ns-MGMT.
# Override resolv.conf to use public DNS.
echo "nameserver 8.8.8.8" > /etc/resolv.conf

exec /mnt/flash/gnmic subscribe --config /mnt/flash/gnmic-onbox.yml
