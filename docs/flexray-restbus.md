# FlexRay restbus simulation from FIBEX (`vnfibex`)

`vm/tools/vnfibex.py` reads a FIBEX file (ASAM MCD-2 NET 2.x–4.x) and

- `vnfibex info FILE`: lists cluster, ECUs and frame triggerings (slot, base cycle, cycle repetition, sender).
- `vnfibex cfg FILE --ecu ECU -o cluster.cfg`: writes the cluster configuration for the bridges (`-F`,
  79 numbers in XLfrClusterConfig order). Cluster parameters from the CLUSTER, node parameters from the
  controller of the ECU the interface replaces; prints the matching bridge options (`-M cold|sync|normal -K slot`).
- `vnfibex restbus FILE --ecu ECU1,ECU2 [--e2e e2e.json] [--set SIGNAL=VALUE]`: simulates missing ECUs
  through the VN7610 (bridge `vn1640d -d VN7610 -F ...`, not in spy mode).

## Restbus

- Every frame on channel A sent by the given ECUs (static and dynamic segment; dynamic frames with their own
  length, VN7610 configuration with pMaxPayloadLengthDynamic > 0 such as `vm/vectord/fr10m5ms-dyn.cfg`) is configured with its slot, base cycle and
  repetition (cycle multiplexing: several frames on one slot are fine).
- Payload from the PDU and signal layout (signal default values, PDU and signal update bits set).
- Alive counters and AUTOSAR E2E profile 1 (CRC8 0x1D over Data ID + PDU) and profile 2 (CRC8H2F with Data ID
  list) are configured per PDU in a JSON file, because FIBEX does not carry them:

  ```json
  {"BrakeStatus": {"profile": "P01", "data_id": 291, "crc_bit": 0, "counter_bit": 8},
   "Status_X":    {"profile": "P02", "data_id_list": [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16]},
   "EngineSpeed": {"profile": "counter", "counter_bit": 24, "bits": 8}}
  ```
- Protected frames are updated right after the VN7610 reports their transmission (txack events of the bridge on
  UDP 127.0.0.1:29601, `--follow`), so each transmission carries the next counter. The restbus needs that port
  for itself (no app reads it today); if it is taken, vnfibex says so and falls back to a timer (counters may
  then repeat or skip).
- Runtime control, UDP text lines to 127.0.0.1:29612 (answer goes back to the sender):
  `SET CoolantTemp=95` (physical value), `RAW CoolantTemp=135`, `LIST`.
- Fault injection over the same port, counted in transmissions of the frame (ECU robustness and E2E supervision
  tests): `FAULT Brake_01 null 4` (4 null frames: frame missing), `FAULT BrakeStatus crc 3` (wrong E2E CRC),
  `FAULT Brake_01 freeze 5` (repeated counter), `FAULT Brake_01 skip 2` (counter jumps, lost frames),
  `FAULT Brake_01 off`.
- Ctrl-C / SIGTERM removes all frames from the VN7610, the slots are free again (`--on-exit stop`: null frames).

## Verified (2026-12-19, VN7610 restbus → VN7600 receiver, lab cluster 10 Mbit/s, 5 ms)

Example `vm/tools/examples/lab-fr10m5ms.xml` (written for the lab, not from a vehicle), ECUs Brake + Engine:
- Slot 22 every cycle, slot 23 base 0 rep 2 and base 1 rep 4: VN7600 received each frame only in its cycles,
  null frames in the free cycles.
- E2E P01 counter on slot 22: 914 of 930 consecutive frames with counter step 1 (12 repeats at start-up, 2 jumps
  at start/stop); CRC as computed by the AUTOSAR algorithm (unit tests against the chained Crc_CalculateCRC8 calls
  and the CRC check values 0x4B / 0xDF).
- Dynamic frame `Brake_Dyn` (slot 80, 6 bytes) received by the VN7600 every cycle with PadWear = 42.
- Fault injection on slot 22, as seen by the VN7600: freeze 5 → 5 frames with the same counter, crc 3 → exactly
  3 frames with a bad CRC, null 4 → 4 null frames, skip 2 → one counter step of +3; normal steps of +1 around them.
- `SET CoolantTemp=95` changed the byte on the bus within the next frame period.
- The cluster configuration generated from the example is identical to `vm/vn7600d/fr10m5ms.cfg`.

## Limits

- Channel A only. ARXML not yet.
- FIBEX DEFAULT-VALUE is taken as the coded (raw) value. Bit positions: FIBEX BIT-POSITION is the least
  significant bit; big endian continues in the previous byte.
- Not checked against a real vehicle FIBEX yet.
- The field order of XLfrClusterConfig is the one of the public XL API; it is consistent with the lab
  configuration (cycle sum, microtick, payload length) but not checked against the header.

## ARXML (AUTOSAR 4.x)
`vnfibex` also reads AUTOSAR 4.x ARXML (System Description / ECU extract), parser in `vnarxml.py`, picked by the
document root. `examples/lab-fr10m5ms.arxml` describes the same lab system as the FIBEX example; `cfg` gives the
same 79 values and all frame payloads are byte-identical (`test_vnarxml.py`). Assumptions (START-POSITION is the
MSB bit for MOST-SIGNIFICANT-BYTE-FIRST, INIT-VALUE is raw, one channel, CYCLE-COUNTER timing read as base 0 rep 1)
are listed in `vnarxml.py`; not yet checked against a real OEM ARXML.

