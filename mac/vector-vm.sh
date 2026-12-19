#!/bin/bash
# Mac (MacBook Air): predani Vector interfacu do OrbStack VM "ubuntu" a start mostu na vcan0..3
# pouziti: vector-vm.sh start | stop | status
VM=${VECTOR_VM:-ubuntu}
ids() { orb usb list | awk 'tolower($0) ~ /1248:/ {print $1}'; }
case "${1:-start}" in
  start)
    rm -f "$HOME/.vector-vm-off"
    for id in $(ids); do orb usb attach -m "$VM" "$id"; done
    sleep 2
    orb -m "$VM" lsusb | grep -i 1248
    orb -m "$VM" sudo systemctl restart vn1640d
    sleep 4; orb -m "$VM" systemctl --no-pager -n 5 status vn1640d | tail -6 ;;
  stop)
    touch "$HOME/.vector-vm-off"
    orb -m "$VM" sudo systemctl stop vn1640d
    for id in $(ids); do orb usb detach "$id"; done ;;
  status)
    orb usb list | grep -i 1248; orb -m "$VM" systemctl --no-pager status vn1640d | head -5; orb -m "$VM" ip -br link | grep vcan ;;
esac
