#!/bin/bash
# Builds the BusTap Linux release (run in the Ubuntu VM, needs dpkg-deb and git):
#   linux/dist/bustap-linux-<version>.tar.gz  = bustap_<version>_all.deb + install.sh + drivers/ (source, no firmware)
# Tests run first. After a successful build the patch number in linux/VERSION goes up (NO_BUMP=1 keeps it),
# so every build has its own version in its name.
set -euo pipefail
L=$(cd "$(dirname "$0")/.." && pwd)
R=$(cd "$L/.." && pwd)
V=$(cat "$L/VERSION")
printf 'VERSION = "%s"\n' "$V" > "$L/bustap/version.py"
python3 "$L/tests/test_core.py" 2>&1 | tail -3

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
P="$W/pkg"
mkdir -p "$P/DEBIAN" "$P/usr/lib/bustap/bustap" "$P/usr/bin" "$P/usr/share/applications" "$P/usr/share/icons/hicolor/256x256/apps" "$P/usr/share/doc/bustap"
cp "$L"/bustap/*.py "$L/bustap/bustap.png" "$P/usr/lib/bustap/bustap/"
install -m 0755 "$L/packaging/bustap.sh" "$P/usr/bin/bustap"
cp "$L/packaging/bustap.desktop" "$P/usr/share/applications/"
cp "$L/bustap/bustap.png" "$P/usr/share/icons/hicolor/256x256/apps/bustap.png"
cp "$L/README.md" "$P/usr/share/doc/bustap/"
cat > "$P/DEBIAN/control" <<C
Package: bustap
Version: $V
Architecture: all
Maintainer: Michal Slavik <michal@slavik.life>
Depends: python3 (>= 3.10), python3-pyside6.qtwidgets, python3-pyside6.qtgui, python3-pyside6.qtcore
Recommends: can-utils
Section: electronics
Priority: optional
Description: BusTap - CAN monitor and transmitter
 Receives and sends CAN frames on vcan0..3 (Vector VN1640A via vn1640d) and
 vcan4 (PEAK PCAN-USB via pcand): cyclic sending in the kernel (CAN_BCM),
 DBC decoding, Vector ASC / candump traces, bitrate settings of the daemons.
C
find "$P" -type d -exec chmod 0755 {} +
find "$P/usr/lib" "$P/usr/share" -type f -exec chmod 0644 {} +
OUT="$W/bustap-linux-$V"
mkdir -p "$OUT/drivers"
dpkg-deb --root-owner-group --build "$P" "$OUT/bustap_${V}_all.deb" >/dev/null
(cd "$R" && git archive HEAD vm tools docs/firmware.md) | tar xf - -C "$OUT/drivers"
find "$OUT/drivers" -name '*.bin' -delete           # firmware never ships
cp "$L/packaging/install.sh" "$L/README.md" "$OUT/"
echo "$V" > "$OUT/VERSION"
mkdir -p "$L/dist"
tar czf "$L/dist/bustap-linux-$V.tar.gz" -C "$W" "bustap-linux-$V"
cp "$OUT/bustap_${V}_all.deb" "$L/dist/"
echo "built $L/dist/bustap-linux-$V.tar.gz and bustap_${V}_all.deb"
if [ "${NO_BUMP:-}" != 1 ]; then
  echo "$V" | awk -F. '{printf "%d.%d.%d\n", $1, $2, $3 + 1}' > "$L/VERSION"
fi
