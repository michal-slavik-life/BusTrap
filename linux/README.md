# BusTap pro Linux

Linuxová verze BusTapu: Qt okno (PySide6), běží ve stejné Ubuntu VM jako ovladače a mluví přímo se SocketCAN.
socketcand pro ni není potřeba; ten zůstává jen pro macOS BusTap.

```
VN1640A ─► vn1640d ─► vcan0..3 (CH1..CH4) ─┐
PCAN-USB ─► pcand  ─► vcan4 (PEAK)        ─┴─► BusTap (Linux, CAN_RAW + CAN_BCM)
                                            └─► socketcand :29536 ─► BusTap (macOS)
```

Cílová VM: Ubuntu 26.04 (arm64), např. v OrbStacku.

## Instalace z release

```bash
tar xzf bustap-linux-<verze>.tar.gz && cd bustap-linux-<verze>
sudo ./install.sh                     # jen aplikace
sudo ./install.sh /cesta/k/firmwaru   # aplikace + vn1640d, pcand, socketcand
```

Firmware zařízení je vlastnictví Vectoru: není v repu ani v release. Vytáhne se z vlastní instalace ovladače Vectoru
nástrojem `tools/vector-fw-extract.py` (viz `docs/firmware.md`). Ovladače se sestaví přímo ve VM (`vm/scripts/install-all.sh`).

Spuštění: menu Development → BusTap, nebo `bustap` (`bustap --connect` se rovnou připojí).

## Funkce (0.8.x)

- Příjem z CH1–CH4, PEAK, VN7610 (vcan5, vn7610d), VN5620 (vcan6, vn5620d) a VN7600 CAN1–3 (vcan7–9, vn7600d) najednou; vn7610d, vn5620d a vn7600d BusTap nikdy nerestartuje: Ch, Dir, čas, Δt na ID, počet, ID, typ (STD/EXT/RTR/ERR), DLC, data, Message, Signals.
- Filtr Rx+Tx / Rx / Tx, hledání (ID, data, název), HEX/DEC, **By ID** (jeden řádek na kanál + ID + směr), autoscroll.
- Vysílání: řádky s kanálem, intervalem, ID, EXT, daty a názvem. ∞ = cyklus v jádře (CAN_BCM), **Send now** = jednou.
  Změna řádku za běhu cyklus rovnou přenastaví. Stejné ID smí na jednom kanálu běžet cyklicky jen jednou.
  Odpojení (Disconnect, zavření okna) zavře BCM sockety a jádro tím všechny cykly zastaví.
- Tx = rámec, který odpovídá vlastní úloze aplikace (stejná heuristika jako na macOS). Tx na kanálu, kde neběží démon, je červeně (na sběrnici se nedostal).
- DBC (tlačítko **DBC…** v horní liště nebo CAN › DBC Files…, Ctrl+Shift+D): názvy zpráv a dekódované signály, tooltip s komentáři. Seznam souborů se pamatuje.
- Trace: uložení Vector ASC a candump log, otevření ASC a candump.
- Seznam vysílání: JSON `bustap-tx-list`, kompatibilní s macOS BusTapem (E2E nastavení se zatím ignoruje).
- **Bitrate…**: běžící a nastavené rychlosti, listen-only, připojená USB zařízení; Apply přepíše `/etc/default/vn1640d` / `pcand` a restartuje démona (`sudo -n`, jinak `pkexec`).

Zatím jen na macOS: E2E profily, XCP/CCP podle A2L, BLF/MF4/PCAP(NG). Přijdou v dalším kroku.

## Vývoj

- Testy (ve VM): `python3 linux/tests/test_core.py -v`. Test BCM potřebuje izolovaný `vcan18`
  (`sudo ip link add vcan18 type vcan && sudo ip link set vcan18 up`); vcan0..9 patří démonům a testy na ně nevysílají.
- Spuštění ze zdroje: `cd linux && python3 -m bustap`.
- Release: `bash linux/packaging/build-release.sh` (ve VM) → `linux/dist/bustap-linux-<verze>.tar.gz` a `.deb`.
  Každé sestavení zvýší poslední číslo v `linux/VERSION` (`NO_BUMP=1` ponechá); verze je v názvu balíčku i v titulku okna.

## Ověřeno na sběrnici (2026-12-18 15:54)

PEAK ↔ Vector CH4 (500 kbit/s): PEAK → CH4 1/1, CH4 → PEAK 1/1, cyklus BCM na CH4 (100 ms) 10/10 na PEAK.
Po přesunu VN1640A z jiné VM (nebo když vn1640d hlásí `trying running firmware`) vysílání padá na USB TX timeout:
VN1640A je potřeba fyzicky odpojit a připojit, aby se firmware nahrál znovu. Restart démona ani `orb usb detach/attach` nestačí.
