#!/bin/bash
# pcand: preklad, instalace binarky, sluzby a udev pravidla; vcan4 pridat do socketcand.
# Spustit ve VM: sudo bash setup-pcand.sh /cesta/k/repu/vm
set -e
VM=${1:-$(dirname "$0")/..}
g++ -std=c++20 -O2 -o /tmp/pcand-build "$VM/pcand/pcand.cpp" -lusb-1.0 -pthread
install -D -m 0755 /tmp/pcand-build /usr/local/bin/pcand && rm -f /tmp/pcand-build
install -m 0644 "$VM/system/pcand.service" /etc/systemd/system/pcand.service
[ -f /etc/default/pcand ] || install -m 0644 "$VM/system/default-pcand" /etc/default/pcand
install -m 0644 "$VM/system/62-peak-pcan.rules" /etc/udev/rules.d/62-peak-pcan.rules
sed -i 's/for i in 0 1 2 3;/for i in 0 1 2 3 4;/; s/-i vcan0,vcan1,vcan2,vcan3 /-i vcan0,vcan1,vcan2,vcan3,vcan4 /' /etc/systemd/system/socketcand.service
systemctl daemon-reload
udevadm control --reload
echo "HOTOVO: pcand nainstalovan. socketcand se zmeni az po: systemctl restart socketcand (odpoji klienty na :29536)"
