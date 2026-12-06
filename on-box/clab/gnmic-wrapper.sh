#!/bin/sh
# Wrapper: loads secrets, fixes DNS for MGMT VRF, runs gnmic.
set -a
[ -f /mnt/flash/gnmic.env ] && . /mnt/flash/gnmic.env
set +a

echo "nameserver 8.8.8.8" > /etc/resolv.conf

exec /mnt/flash/gnmic subscribe --config /mnt/flash/gnmic-onbox.yml
