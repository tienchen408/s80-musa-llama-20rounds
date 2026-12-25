#!/usr/bin/env bash
# Guard for s80-9b.service: wait until the GNOME desktop has really come up
# before llama-server grabs its ~10 GB of VRAM.
#
# Why: with linger enabled the user manager starts at boot, before anyone logs
# in. If s80-9b starts first, GNOME Shell fails to allocate VRAM after login
# ("mtgpu: alloc segment_id(1) vram failed") and segfaults (signal 11), which
# shows up as "no desktop after reboot".
#
# Behaviour: wait until a gnome-shell owned by this user has been running, then
# settle 10 seconds and re-check, then release. There is deliberately NO
# timeout: if nobody logs in locally the service simply stays "activating"
# (start it by hand after logging in, or see comment below for headless use).
set -u

while :; do
  if pgrep -u "$(id -u)" -x gnome-shell >/dev/null 2>&1; then
    sleep 10
    if pgrep -u "$(id -u)" -x gnome-shell >/dev/null 2>&1; then
      echo "wait-desktop: gnome-shell is up, starting llama-server"
      exit 0
    fi
  fi
  sleep 2
done
