# Piggy / transceiver detection (2026-12-20)

The firmware detects the plug-in transceiver modules itself; the host asks once (read-only, as the Vector
driver does at channel open) and gets one event per channel. Static RE of the Vector drivers, verified live.

## VN1640A, VN5620 (and other 64-bit-driver devices)
- Request `GET_TRANSCEIVER_INFO` 0x2002e, 16 bytes header only: `10 00 00 00 2e 00 02 00` + 8 zero bytes.
- Answer: TRX_INFO events, tag 0x0006: +0x0D channel, +0x18 `XL_TRANSCEIVER_TYPE` code, +0x1C bus type
  (1 CAN, 0x40 DAIO), +0x20 flags (bit1 not present, bit2 bus type mismatch, bit3 not supported), +0x2C hw rev.
- Lab result: VN1640A ch0–3 0x013F `PB_CAN_1051_CAP` (matches 4x CANpiggy 1051cap), ch4 0x013D bus 0x40 (I/O);
  VN5620 ch0–3 not present (Ethernet ports are not reported here), ch4/5 0x0146 CAN, ch6 0x0291 bus 0x40.
- `vn1640d` sends it at start (not for the VN7610, which has fixed transceivers; `VN_NO_TRXINFO=1` skips it) and
  logs `transceiver chN: type ...`.

## VN7600 (older protocol)
- Request 0x60, 20 bytes, +0x10 channel mask (0xF = all).
- Answer: events tag 0x0100, one per slot: +0x18 slot 0..4, +0x1C flags, +0x24 u16 class (0x11 CAN piggy,
  0x12 FlexRay piggy, 0x01 slot 0), +0x26 u16 subtype. Lab: slots 1–3 class 0x11 subtype 5 (CANpiggy 1051cap),
  slot 4 class 0x12 subtype 4 (FRpiggy 1082cap), slot 0 class 1 subtype 1 (meaning unknown).
- Correction: VN7600 command 0x22 is cmdCopyFlashPageToRam (flash): never send it. 0x62 writes transceiver
  memory: never send it.

## Codes
Only some codes are in the vxlapi.h we have; 0x013F = `XL_TRANSCEIVER_TYPE_PB_CAN_1051_CAP` and 0x013C =
`XL_TRANSCEIVER_TYPE_CAN_1051_CAP_FIX` (public header copies). 0x013D, 0x0146, 0x0291 and the VN7600 subtypes are
not named yet.
