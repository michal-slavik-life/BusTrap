#!/bin/bash
# Build and install the BusTap bridges on Ubuntu (tested on Ubuntu 26.04 arm64 in OrbStack):
#   vn1640d  Vector VN1640A -> vcan0..3, VN7610 -> vcan5, VN5620 -> vcan6 (one binary, -d selects the device)
#   vn7600d  Vector VN7600 CAN1..3 -> vcan7..9 (+ FlexRay channel A)
#   pcand    PEAK PCAN-USB -> vcan4
#   socketcand  vcan0..9 over TCP :29536 (BusTap for macOS, python-can)
#
# The device firmware is NOT part of this project (Vector property). Extract it from your own
# Vector driver installation first, see docs/firmware.md:
#   python3 tools/vector-fw-extract.py vn1640a vn1640.sys fw/
#   python3 tools/vector-fw-extract.py vn7610  vn7610.sys fw/
#   python3 tools/vector-fw-extract.py vn7600  VN7600.sys fw/
#
# Usage (inside the VM, from the repository root):  sudo bash vm/scripts/install-all.sh fw/
# Prerequisites: apt install build-essential cmake git pkg-config libusb-1.0-0-dev can-utils
#                meson ninja-build libconfig-dev libsocketcan-dev
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
VM="$ROOT/vm"
FW=$(realpath "${1:?directory with the extracted firmware (see docs/firmware.md)}")
SRC=${SRC:-/usr/local/src/bustap}
mkdir -p "$SRC"

echo "== vn1640d (VN1640A, VN7610, VN5620)"
cmake -S "$VM/vectord" -B "$SRC/vectord-build" -DJCAN_HEADLESS=ON -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$SRC/vectord-build" -j"$(nproc)" --target vn1640d >/dev/null
install -D -m 0755 "$SRC/vectord-build/vn1640d" /usr/local/bin/vn1640d

echo "== vn7600d (VN7600)"
make -s -C "$VM/vn7600d" vn7600d
install -D -m 0755 "$VM/vn7600d/vn7600d" /usr/local/bin/vn7600d

echo "== pcand (PEAK PCAN-USB)"
g++ -std=c++20 -O2 -o "$SRC/pcand" "$VM/pcand/pcand.cpp" -lusb-1.0 -pthread
install -m 0755 "$SRC/pcand" /usr/local/bin/pcand

echo "== socketcand"
if [ ! -d "$SRC/socketcand" ]; then git clone -q https://github.com/linux-can/socketcand.git "$SRC/socketcand"; fi
(cd "$SRC/socketcand" && { [ -d build ] || meson setup build >/dev/null; } && ninja -C build >/dev/null)
install -m 0755 "$SRC/socketcand/build/src/socketcand" /usr/local/bin/socketcand

echo "== firmware"
inst_fw() { # file target
    if [ -f "$FW/$1" ]; then install -D -m 0644 "$FW/$1" "$2"; echo "  $2"; else echo "  (no $1: skipped)"; fi
}
inst_fw main_fw.bin           /usr/local/share/vn1640d/main_fw.bin
inst_fw fpga.bin              /usr/local/share/vn1640d/fpga.bin
inst_fw vn7610_main_fw.bin    /usr/local/share/vn7610d/vn7610_main_fw.bin
inst_fw vn7610_fpga.bin       /usr/local/share/vn7610d/vn7610_fpga.bin
inst_fw vn7600_fwblock.bin    /usr/local/share/vn7600d/vn7600_fwblock.bin
install -D -m 0644 "$VM/vn7600d/fr10m5ms.cfg" /usr/local/share/vn7600d/fr10m5ms.cfg
install -D -m 0644 "$VM/vn7600d/fr10m5ms.cfg" /usr/local/share/vn7610d/fr10m5ms.cfg
install -D -m 0644 "$VM/vectord/fr10m5ms-dyn.cfg" /usr/local/share/vn7610d/fr10m5ms-dyn.cfg

echo "== services, udev, vcan"
echo vcan > /etc/modules-load.d/vcan.conf
modprobe vcan
for i in 0 1 2 3 4 5 6 7 8 9; do ip link show vcan$i >/dev/null 2>&1 || ip link add vcan$i type vcan; ip link set vcan$i up; done
install -m 0755 "$VM/tools/vnsync.py" /usr/local/bin/vnsync
install -m 0755 "$VM/tools/vnfibex.py" /usr/local/bin/vnfibex
install -m 0644 "$VM/tools/vnarxml.py" /usr/local/bin/vnarxml.py   # ARXML parser, imported by vnfibex
for u in vn1640d vn7610d vn5620d vn7600d pcand socketcand vnsync; do
    install -m 0644 "$VM/system/$u.service" /etc/systemd/system/$u.service
    [ -f "$VM/system/default-$u" ] && { [ -f /etc/default/$u ] || install -m 0644 "$VM/system/default-$u" /etc/default/$u; }
done
for f in 60-vector-vn16xx.rules 61-vector-autostart.rules 62-peak-pcan.rules; do install -m 0644 "$VM/system/$f" /etc/udev/rules.d/$f; done
udevadm control --reload
systemctl daemon-reload
systemctl enable --now socketcand vnsync
# The bridges are started by udev when their device is plugged in. Start the ones already present:
has_usb() { grep -qx "$2" $(grep -lx "$1" /sys/bus/usb/devices/*/idVendor 2>/dev/null | sed 's/idVendor$/idProduct/') 2>/dev/null; }
has_usb 1248 1071 && systemctl restart vn1640d || true
has_usb 1248 1300 && systemctl restart vn7610d || true
has_usb 1248 1212 && systemctl restart vn5620d || true
has_usb 1248 1030 && systemctl restart vn7600d || true
has_usb 0c72 000c && systemctl restart pcand || true
sleep 5
systemctl --no-pager --lines=0 status vn1640d vn7610d vn5620d vn7600d pcand socketcand 2>/dev/null | grep -E '●|Active' || true
echo "DONE: bridges in /usr/local/bin, vcan0..9, socketcand on TCP :29536"
