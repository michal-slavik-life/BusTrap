# Device firmware

The VN1640A, VN7610 and VN7600 run their firmware from RAM: the host loads it into the
device every time the device is powered. On Windows the Vector driver does this. On Linux the
bridges of this project do it, and they need the firmware files for that.

The firmware belongs to Vector Informatik. It is **not** part of this repository and the
binaries built from it do not contain it. You take it from the Vector driver you installed
yourself (Vector Driver Setup for Windows, free download from Vector for owners of the hardware).

The VN5620 keeps its firmware in flash and needs no file. The bridges never write flash: update the
VN5620 firmware with the Vector Driver Setup on Windows if it is old (tested with the version in our device).
The other devices need no Windows at all, their firmware is loaded into RAM by the bridge at every power-up.

## Extract

Copy the driver files from a Windows installation or from the unpacked Vector Driver Setup
(`x64/vn16xx/vn1640.sys`, `x64/vn7610/vn7610.sys`, and the VN7600 driver `VN7600.sys`), then:

```bash
python3 tools/vector-fw-extract.py vn1640a vn1640.sys fw/
python3 tools/vector-fw-extract.py vn7610  vn7610.sys fw/
python3 tools/vector-fw-extract.py vn7600  VN7600.sys fw/
```

`fw/` then holds:

| File | Device | Installed to |
|---|---|---|
| `main_fw.bin`, `fpga.bin` | VN1640A | `/usr/local/share/vn1640d/` |
| `vn7610_main_fw.bin`, `vn7610_fpga.bin` | VN7610 | `/usr/local/share/vn7610d/` |
| `vn7600_fwblock.bin` | VN7600 | `/usr/local/share/vn7600d/` |

`vm/scripts/install-all.sh fw/` installs them. The bridges read them at runtime
(`JCAN_FW_MAIN` / `JCAN_FW_FPGA` in the systemd units, `-f` for `vn7600d`).

## Tested versions

| Device | Driver | Image | SHA-256 (first 16 hex) |
|---|---|---|---|
| VN1640A rev. 0x1071 | Driver Setup 26.41 | main 26.10.10 | `572578d334756994` |
| | | FPGA | `ce9288f4bdef69a7` |
| VN7610 | Driver Setup 26.41 | main 25.30.12 | `7199c2f371b086e3` |
| | | FPGA 25.30.10 | `f685019061ae2e26` |
| VN7600 | VN7600 driver | S-record block | `2cf721af0321cf8a` |

The tool picks these by hash. With another driver version it writes every firmware container as
`sys_<offset>.bin` (`list` shows them with their version). The VN1640A driver carries several FPGA
images for different hardware revisions: with a wrong one the FPGA download ends with
`result=0x8C` or channel activation fails, so try the candidates one by one with
`JCAN_FW_MAIN=… JCAN_FW_FPGA=… vn1640d -n 1`.

The firmware may not be redistributed. Keep the extracted files on your own machines.
