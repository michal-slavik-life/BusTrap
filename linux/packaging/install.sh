#!/bin/bash
# BusTap for Linux: installs the app (.deb) and, optionally, the bridge daemons.
# Usage (in the Ubuntu VM, from the unpacked release folder):
#   sudo ./install.sh                      app only
#   sudo ./install.sh /path/to/firmware    app + bridges (vn1640d, vn7600d, pcand, socketcand)
# The firmware dir is made with drivers/tools/vector-fw-extract.py from your own Vector driver (drivers/docs/firmware.md).
set -euo pipefail
cd "$(dirname "$0")"
apt-get install -y ./bustap_*_all.deb
if [ $# -ge 1 ]; then
  apt-get install -y build-essential cmake git pkg-config libusb-1.0-0-dev can-utils meson ninja-build libconfig-dev libsocketcan-dev
  bash drivers/vm/scripts/install-all.sh "$1"
fi
echo "BusTap $(cat VERSION) installed: start it from the menu (Development > BusTap) or run: bustap"
