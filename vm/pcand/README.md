# pcand – PEAK PCAN-USB do SocketCAN bez jaderného ovladače

Jádro OrbStack VM (7.2.12-orbstack) nemá `peak_usb`, proto `pcand` mluví s PCAN-USB (0c72:000c) přes libusb a přeposílá rámce na `vcan4` – stejně jako `vn1640d` pro Vector na vcan0..3.

- Formát USB zpráv podle linuxového ovladače `drivers/net/can/usb/peak_usb/pcan_usb.c` (přepsáno, ne zkopírováno).
- Rychlosti 10k–1M (standardní BTR0/BTR1 PEAKu), `-l` listen-only, chybové rámce (warning / passive / bus-off, čítače TX/RX), po bus-off restart za 1 s.
- Stav pro BusTap: `/run/vector/pcan-vcan4.json`.
- Jen PCAN-USB (ne PCAN-USB FD / Pro, ty mají jiný protokol).

Překlad ve VM: `g++ -std=c++20 -O2 -o pcand pcand.cpp -lusb-1.0 -pthread`.
Instalace (služba, udev, vcan4 v socketcand): `sudo bash ../scripts/setup-pcand.sh ..`.

Stav 2026-12-18 14:35: ověřeno na sběrnici s Vector CH4 (500 kbit/s): PEAK → CH4 10/10 (0x123, 7 B), CH4 → PEAK 12/12 (EXT 0x1BC0FFEE, RTR 0x456, prázdný 0x7FF), pcand rx=12 tx=10 tx_err=0, žádné chybové rámce. 14:36 nainstalováno ve VM (setup-pcand.sh, pcand.service enabled, udev 62-peak-pcan.rules, socketcand s vcan4).
