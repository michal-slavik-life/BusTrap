#!/bin/bash
# Mac: kazdych 5 s preda nove pripojena Vector (VID 1248) a PEAK (VID 0c72) zarizeni do OrbStack VM.
# Jina VM: VECTOR_VM=nazev v prostredi launchd agenta.
# Vypnuti (nativni macOS): touch ~/.vector-vm-off  | zapnuti: rm ~/.vector-vm-off
VM=${VECTOR_VM:-ubuntu}
ORB=/opt/homebrew/bin/orb; [ -x "$ORB" ] || ORB=$(command -v orb)
while true; do
  if [ ! -e "$HOME/.vector-vm-off" ] && "$ORB" status >/dev/null 2>&1; then
    "$ORB" usb list 2>/dev/null | awk '/ (1248|0c72):/ && !/attached/ {print $1}' | while read -r id; do
      echo "$(date '+%F %T') attach $id"; "$ORB" usb attach -m "$VM" "$id"
    done
  fi
  sleep 5
done
