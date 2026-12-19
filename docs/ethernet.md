# Ethernet on the VN5620 – status (2026-12-19)

Static analysis (libvn5650.so 26.40, same library as the VN5620 driver): Ethernet commands are group 0x1a (switch,
segment, measurement point, virtual port) and 0x1b (PHY, channel status), events 0x520 (link) and 0x550/0x560 (frames).
4× 100/1000BASE-T1 + 2× 10/100/1000BASE-TX.

Live, read-only (vn_ethprobe, lab tool, not public): with the operational firmware running (0x2002b) and CAN channel 4
open, **every** Ethernet command is answered as unknown: reply id 0xDEADAFFE, result 0xFF
(0x1b14 GetChannelInfo, 0x1b10 ReqChStatus, 0x1b40 GetPhyConfig, 0x1b43 GetPhyState, 0x1b45 GetLinkTransp for
indices 0–5, and 0x190047 GetDeviceStatus). The CAN commands work in the same session.

So the Ethernet part of the firmware is not reachable yet. Candidates, none verified:
- an Ethernet start / network configuration step the driver does at power-up (D0 entry) before any 0x1a/0x1b command,
- the driver ↔ device authentication found in the library ("SCUD": CmdSendScudAuthenticated 0x000c0003 / V2 0x000c0004,
  "Authentication failed", "invalid license" checks in ConnectMp / CreateVp). It is started from
  VEthPhysical::D0EntryState, which belongs to the IP-connected device path ("device with ip address ... did not respond
  to the authentication request"), so it probably does not apply to the USB VN5620 – not verified. If Ethernet does need
  it, implementing it means reproducing Vector's authentication: a decision for Michal (legal and publication question).
- the flash firmware (23.20.10) being older than the driver (26.20.14); updating it would need the Windows driver
  (never from here).

## Authentication (checked 2026-12-19)

VEthPhysical::InitFinalize sends CmdSendScudAuthenticated (0x000c0003, len 0x80) after the authentication; the
payload is an HMAC-SHA256 computed with a key built into Vector's driver ("vnCryptoEcc", "Scud ... HMAC"). This is a
cryptographic driver ↔ device authentication. **We do not reproduce it**: it would mean extracting Vector's secret key
and circumventing a technical protection measure, and it could never go into the public repository.

Recommended route for Ethernet on Linux: Vector's own Linux driver, which supports this device generation (the
libvn5650 in Vector's Linux packages is the VN5620 library), with the XL API (xlEthDemo shows the calls). Our bridges
and BusTap sit on top of it; users install the Vector driver themselves (not redistributed).

## Test setup (planned)

Michal will order cables and connect ETH1 with ETH3 of the VN5620 (loopback between two ports).

## Official Vector Linux driver (tried 2026-12-19)

Installed in ubuntu2 with Michal's consent: vector-driver-base 26.40.10 and vector-driver-vn5650 26.40.18 (amd64,
run through Rosetta; amd64 multiarch enabled, /etc/apt/sources.list.d/amd64.list, backup sources.list.bak-amd64).
Firmware updates disabled in /etc/opt/vector/driver/drv.conf (DisableFirmwareUpdate, DisableBC2Update,
DisableFpgaCCUpdate = 1). vector-hardware-service (.NET) not installed.

Result: xlEthDemo "Could not open XL-API driver". The changelog says the Linux driver is for the **VN5650 with
Ethernet host connection** (and VN1670); the USB functions in libvn5650 are stubs. So Vector's Linux driver does not
support the USB VN5620 – this route does not work either. Remaining option for VN5620 Ethernet: the Windows driver
(e.g. a Windows VM with USB pass-through) and a bridge from there.
