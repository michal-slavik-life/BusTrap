# BusTap: Vector CAN and FlexRay interfaces on Linux and macOS

Vector VN1640A, VN7610, VN5620 and VN7600 interfaces have Windows drivers only. BusTap runs them
on Linux: small user-space bridges talk to the devices over USB (libusb) and expose their CAN
channels as SocketCAN interfaces (`vcan`). Everything that speaks SocketCAN works with them:
can-utils, python-can, Wireshark, and the BusTap monitor apps for Linux and macOS.

CAN and FlexRay run at the same time on one device, from one bridge process.

```
Vector VN1640A ─┐                      ┌─ vcan0..3   ─┐
Vector VN7610  ─┤  USB   bridges       ├─ vcan5      ─┤   can-utils, python-can, Wireshark
Vector VN5620  ─┼──────► vn1640d ──────┼─ vcan6      ─┼─► BusTap for Linux (Qt)
Vector VN7600  ─┤        vn7600d       ├─ vcan7..9   ─┤
PEAK PCAN-USB  ─┘        pcand         └─ vcan4      ─┴─► socketcand :29536 ─► BusTap for macOS
                                           FlexRay: UDP text events and TX commands
```

## Status

| Interface | Bridge | CAN | FlexRay |
|---|---|---|---|
| VN1640A (4× CAN, CANpiggy) | `vn1640d` → vcan0..3 | receive + transmit | – |
| VN7610 | `vn1640d -d VN7610` → vcan5 | receive + transmit | channels A, B, A+B: spy, normal, sync, coldstart; receive, transmit static and dynamic slots, restbus from FIBEX/ARXML |
| VN5620 | `vn1640d -d VN5620` → vcan6 | receive + transmit | – (Ethernet: see below) |
| VN7600 | `vn7600d` → vcan7..9 | receive + transmit | channels A, B, A+B (`-C`): coldstart helper (starts a cluster alone), coldstart, sync, normal; receive |
| PEAK PCAN-USB | `pcand` → vcan4 | receive + transmit | – |

Tested on Ubuntu 26.04 (arm64) in an [OrbStack](https://orbstack.dev) VM on a MacBook, with
the devices passed through over USB. Any Linux with libusb should work.

FlexRay (cluster configuration `vm/vn7600d/fr10m5ms.cfg`: 10 Mbit/s, 5 ms cycle, 60 static
slots of 16 bytes):
- Events as UDP text lines (VN7610 → 127.0.0.1:29601, VN7600 → 127.0.0.1:29600):
  `FR VN7610 A rx slot=5 cycle=12 flags=0x0100 len=16 data=…` and `FR VN7610 status 0x02 NORMAL_ACTIVE`.
- Transmit on the VN7610 with UDP text commands to 127.0.0.1:29611:
  `TX slot=5 data=11223344 [mode=cyclic|single]`, `STOP slot=5` (the slot then sends null frames),
  `REMOVE slot=5` (the slot is free again). Optional `ch=A|B|AB` per command (default A).
- Operating modes (`-M spy|normal|sync|cold|cold-helper`, key slot `-K`): `docs/flexray-modes.md`.
- Cycle multiplexing per frame: `TX slot=23 base=1 rep=4 data=…`; `mode=single` sends once; dynamic segment
  slots with variable length (`TX slot=70 data=…`, needs pMaxPayloadLengthDynamic > 0 in the VN7610 configuration).
- Restbus simulation from FIBEX (`vnfibex restbus file.xml --ecu ECU`): frames of missing ECUs with their slot
  and cycle schedule, signal values, alive counters and AUTOSAR E2E (profiles 1 and 2), values changeable at
  runtime, fault injection (missing frames, wrong E2E CRC, frozen or jumping counter); cluster configuration from
  FIBEX (`vnfibex cfg`). AUTOSAR ARXML (4.x) works the same way as FIBEX. Details: `docs/flexray-restbus.md`.
- Piggyback / transceiver detection: the bridges log the plug-in transceiver of each channel at start
  (VN1640A, VN5620, VN7600), e.g. `PB_CAN_1051_CAP`. Details: `docs/piggy-detection.md`.
- The command protocol is documented in `docs/vn7610-flexray-tx-re.md`.

## Time synchronization

Interfaces connected with the Vector SYNC cable share one time base (tested: VN1640A + VN7600):
- `vn1640d -S 1000` makes the VN1640A send a sync pulse every second.
- The bridges report pulses and frames with the device time; the `vnsync` service measures each
  interface's drift and constant offset and re-stamps CAN **and FlexRay** frames onto the master's
  clock (TCP 127.0.0.1:29621, status in `/run/vector/sync.json`).
- Measured: the same CAN frame on VN1640A and VN7600 agrees within ±25 ns; FlexRay cycle jitter on the
  common axis 30 ns. Vector specifies 1 µs.
- BusTap for macOS, **Sync Setup**: connected interfaces, drift, offset, choice of the master,
  compensation of the received time stamps. Details: `docs/sync.md`.

## Ethernet (VN5620)

Not available. The VN5620 only enables its Ethernet part after a cryptographic authentication by
Vector's driver; this project does not reproduce it. Vector's own Linux driver supports the VN5650
over an Ethernet host connection, not the VN5620 over USB. Details: `docs/ethernet.md`.

## Install (Ubuntu)

```bash
sudo apt install build-essential cmake git pkg-config libusb-1.0-0-dev can-utils \
                 meson ninja-build libconfig-dev libsocketcan-dev
# firmware from your own Vector driver installation, see docs/firmware.md
python3 tools/vector-fw-extract.py vn1640a /path/to/vn1640.sys fw/
python3 tools/vector-fw-extract.py vn7610  /path/to/vn7610.sys fw/
python3 tools/vector-fw-extract.py vn7600  /path/to/VN7600.sys fw/
sudo bash vm/scripts/install-all.sh fw/
```

The bridges start automatically when a device is plugged in (udev). Settings are in
`/etc/default/vn1640d`, `vn7610d`, `vn5620d`, `vn7600d` (bit rate, listen-only, FlexRay).

```bash
candump vcan0          # receive on VN1640A CH1
cansend vcan0 123#1122 # transmit
```

On a Mac, `mac/vector-autoattach.sh` passes Vector and PEAK devices into the OrbStack VM as soon
as they are plugged in (launchd: `mac/cz.slavik.vector-autoattach.plist`).

## Apps

- `linux/`: BusTap for Linux (Python, PySide6): receive, cyclic transmit in the kernel (CAN_BCM),
  DBC decoding, ASC and candump traces.
- `mac/BusTap/`: BusTap for macOS (Swift, no third-party packages) over socketcand: DBC, E2E,
  XCP/CCP with A2L, ASC/BLF/MF4/PCAP(NG)/candump traces.

## Repository

| Path | Content |
|---|---|
| `vm/vectord/` | `vn1640d` (VN1640A, VN7610, VN5620), fork of [jcan](https://github.com/ImArjunJ/jcan) (MIT) |
| `vm/vn7600d/` | `vn7600d` (VN7600 CAN + FlexRay) |
| `vm/pcand/` | `pcand` (PEAK PCAN-USB without the kernel driver) |
| `vm/system/` | systemd units, defaults, udev rules |
| `vm/scripts/` | install script, PEAK test tools |
| `tools/` | firmware extraction from the Vector driver |
| `docs/` | firmware, FlexRay modes and command protocol, time sync, Ethernet status |
| `linux/`, `mac/` | BusTap apps and Mac helper scripts |

Some of the detailed notes in subfolders are in Czech.

## Not included

The device firmware is Vector property and is not distributed here, neither in the source nor in
the binaries. `tools/vector-fw-extract.py` reads it from the Vector driver you installed yourself.
The USB protocol was worked out for interoperability. Vector, VN1640A, VN7610, VN5620 and VN7600
are names of Vector Informatik GmbH; this project is independent of Vector.

Never send flash or update commands to a device with modified tools: the bridges only use commands
that load firmware into RAM and run the bus.

## Roadmap

Trigger input/output, a hardware configuration tool, K-Line, FlexRay restbus simulation: see `TODO.md`.

## License

MIT, see `LICENSE`. Use it, change it, ship it.

## Contact

BusTap is made by **Michal Slavik**, engineering services for automotive E/E development:
project and program management from RFQ to SOP, CAN/FlexRay tooling and test setups,
local AI and Linux infrastructure for engineering teams.

Questions, support for other interfaces, or a project? Write to **michal@slavik.life** ·
[michal.slavik.life](https://michal.slavik.life)
