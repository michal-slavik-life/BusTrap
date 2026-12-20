# FlexRay operating modes (design)

Goal: cover what ECU development in automotive needs from a FlexRay interface, on the bench and in
the vehicle, with the VN7610 and VN7600 bridges. The modes follow the FlexRay protocol
specification 3.0.1 (POC, startup, sync) and the concepts of the public Vector XL Driver Library
(`xlFrSetMode`: frMode + startup attributes, `xlFrInitStartupAndSync`, spy mode), so users of
CANoe and the XL API find familiar terms.

## Modes

| Mode (`-M`) | Node role on the bus | Typical use | Device commands | Status |
|---|---|---|---|---|
| `spy` | asynchronous monitor, never transmits, sees every frame incl. syntax errors, also when the cluster does not start | analyse a vehicle or HIL network, debug a startup that fails | spy configuration (VN7610 0x50465), baud rate only | **done** on VN7610 and VN7600 (frames with slot, cycle, flags, header/frame CRC, payload; symbols); VN7600 spy saw the VN7610 coldstart attempts |
| `normal` | integrating non-coldstart node (synchronizes to the cluster, transmits in its own slots) | add test frames / restbus frames to a running network with real ECUs | SetMode(normal), no startup frame | **done** (VN7610, VN7600) |
| `sync` | sync node, not coldstart: sends a sync frame in its key slot | replace a sync node of the vehicle (e.g. a missing ECU that was a sync node) | StartupAndSync(flags = sync), SetMode(normal) | **done** (VN7610 and VN7600, `-K` key slot) |
| `cold` | coldstart node (leading or following, decided by the protocol) together with the ECUs | replace a coldstart ECU, so the cluster can start without it | StartupAndSync(flags = startup + sync), SetMode(coldstart) | **done**: VN7600 `cold` + VN7610 `cold` start the cluster together (2 coldstart nodes) |
| `cold-helper` | the interface starts the cluster alone with two startup frames (two controllers) | **bench with a single ECU**: the ECU needs two other coldstart nodes, the interface provides both | VN7600: E-Ray slot 1 + Fujitsu coldstart CC slot 2 | **done** on VN7600 (`-M cold-helper`, default); VN7610 coldstart CC path not yet found |
| `wakeup` (option) | sends the wakeup pattern on A and/or B before startup | ECUs with FlexRay wakeup, sleep/wakeup tests | startup attribute wakeup | option `-W` exists, but the VN7610 rejects SetMode with the wakeup attribute in the bridge sequence (result 4; accepted without transceiver setup in the probe) – open |

Options for every active mode: channel A, B or A+B; key slot and slot offset/repetition from the
cluster configuration; `allow-coldstart` and `halt`/`freeze` as runtime POC commands; restart after
loss of sync (configurable: automatic, or stop and report, for fault analysis).

## Transmit options verified (2026-12-19, VN7610 → VN7600 on channel A)

- `mode=single`: the frame is sent exactly once (VN7600 received it in one cycle), then null frames.
- Cycle multiplexing `base=B rep=R`: several frames on one slot, e.g. slot 21 with `base=0 rep=4`,
  `base=2 rep=4`, `base=1 rep=2` → VN7600 saw A0A0 in cycles ≡0 (mod 4), A2A2 in ≡2, B1B1 in odd cycles
  (100 cycles each in 2 s).

- Dynamic segment: `TX slot=70 data=D1D2D3D4D5D6` (slots gNumberOfStaticSlots+1 .. +gNumberOfMinislots, variable
  length up to pMaxPayloadLengthDynamic of the VN7610 configuration, `vm/vectord/fr10m5ms-dyn.cfg` allows 16 bytes):
  VN7600 received slot 70 with 6 bytes every cycle, then 12 bytes after a new TX line; after STOP the slot stays
  empty (dynamic slots send no null frames). Slot config flags 3 (dynamic) instead of 5 (static).

- `REMOVE slot=N [base=B rep=R]`: frame deactivation (TX FIFO tag 4, found in vn7610.sys
  frHandlePduFrameDeactivation, mode 1: {len 0x28, tag 4, 1, 0, mode 1, 0, count 1, 0, entry {channel A, slot,
  offset, repetition}}). Verified: slot 22 vanished from the bus, slot 21 base 0 rep 4 removed while base 1/2 of
  the same slot kept running, slot 22 configured again afterwards. Buffer indices are not reused (the device keeps
  the buffer objects), the bridge stores the next free index in /run/vector/vn7610-frtx-slots. Channel deactivate
  (0x50403) does not clear the frames.

## Channel B (2026-12-19)

- `vn7600d -C A|B|AB`: pChannels/gChannels in the cluster configuration and the channel mask in the key slot
  frame (E-Ray low byte 1 = A, 2 = B; Fujitsu coldstart CC 4 = A, 8 = B, inferred). The VN7600 as coldstart
  helper reaches NORMAL_ACTIVE on B alone and on A+B; its TXACK events report channel B / A+B.
- Lab wiring VN7600 channel B ↔ VN7610: the VN7610 spy receives the VN7600 frames only when the VN7600 runs on B
  (none with A), so the B transmitter works. The VN7610 did not integrate in normal mode (neither pChannels A
  nor B). Correction: the VN7610 has channels A and B (Vector data sheet: one cluster A+B, D-SUB9 A on 2/7, B on 4/8).
  Likely cause: the lab cable maps VN7600 B (4/8) onto VN7610 pins 2/7 (A), where the channel A controller rejects
  the channel B CRC (init vector A ≠ B). Retest with a 1:1 cable (pins 2, 3, 4, 7, 8). Reception on VN7600 channel B needs a second node with channel B (ECU or another interface).

### VN7610 channel B works (2026-12-20)

- Transceiver 0x50437 = {+0x0C device channel, +0x10 FlexRay channel mask (A 1, B 2, A+B 3), +0x14 mode encoded
  1→8, 2→9 (normal), 3→0x12, 4→0xA} (vn7610.sys 0x140052560; activation calls it with mask 3, mode 2). The old
  bridge value {2, 1} left channel B off; the bridge now sends {3, 9} like the driver.
- Verified with the A/B-joined lab cable (pins 2–4 and 7–8 linked): VN7600 coldstart helper on B only, VN7610
  pChannels B or A+B → NORMAL_ACTIVE, events "FR VN7610 B rx". `TX slot=22 ... ch=B` from the VN7610 received by
  the VN7600 on B. TX/STOP/REMOVE take `ch=A|B|AB` (default A, slot config +0x20 / deactivation +0x20).
- After channel B tests both devices kept a state that stopped integration on A (VN7600: HALT 20 ms after
  NORMAL_ACTIVE; VN7610: stays in INTEGRATION_LISTEN although the spy sees the frames). Only a power cycle
  (unplug ≥ 10 s) cleared it. After a replug the bridges start by themselves: do not start them by hand
  (two starts send FinishFwStartup twice and lock the VN7600).

## Wakeup: findings (2026-12-19)

- vn7610.sys: the SetMode ioctl only stores {frMode, startup attributes}; frActivateChannel sends, in this order,
  transceiver (0x50437), handleStartUpAndSync, SetMode (0x50434, len 0x90: +0x10 mode, +0x14 attributes,
  +0x18 = 1 with a driver feature flag) and activate (0x50402). A failed SetMode is logged as "may be tolerated
  during cluster startup".
- The driver's transceiver call at activation is {+0x10 3, +0x14 9} (mode 2 encoded 1→8, 2→9, 3→0x12, 4→0xA);
  the bridge's {2, 1} works as well. With {3, 9} (`VN_FR_TRX=3,9`) the VN7610 integrates normally too.
- With the wakeup attribute the VN7610 answers SetMode with result 4 in every variant tried (transceiver {2,1} or
  {3,9}, bus idle with the VN7600 in spy, normal and cold); ignoring the result makes the following activate fail.
  So wakeup stays open; next idea: the symbol window / wakeup commands (frCmdSetupSymbolWindow,
  frCmdSendSymbolWindow, FR_IOCTL_SEND_SYMBOL_WINDOW) or a USB capture of CANoe sending a wakeup.

## Around the modes

1. **Cluster configuration from FIBEX / ARXML** (FIBEX done: `vnfibex cfg`, `docs/flexray-restbus.md`; ARXML open) instead of the hand-written `.cfg`: cluster
   parameters, node parameters of the replaced ECU (key slot, startup/sync), frame triggering.
2. **Restbus simulation (ECU replacement)** (done for the static segment, channel A, E2E P01/P02 and
   counters: `vnfibex restbus`, verified on the VN7610 → VN7600): transmit the frames of missing ECUs from the database
   with their timing: static and dynamic segment, base cycle + cycle repetition (cycle
   multiplexing), PDUs and update bits, alive counters and CRC (AUTOSAR E2E), signal values
   changeable at runtime (BusTap, UDP/socket API).
3. **Transmit modes per slot:** cyclic, single shot, on change; null frame / stop; dynamic segment
   frames with variable length.
4. **Reception with time stamps** in the trace formats the tools know (ASC/BLF/MF4), symbol window
   events (MTS, CAS, WUS), POC state, cycle counter, error flags (syntax, content, boundary).
5. **Fault injection** for ECU robustness tests (restbus: null frames, wrong E2E CRC, frozen / jumping counter done,
   `vnfibex` FAULT; open: wrong length / frame CRC, delayed startup): drop a frame for N cycles, send a null frame, wrong
   length / CRC where the controller allows it, delay startup.
6. **Time synchronization** with CAN and other interfaces (see TODO 1): FlexRay global time as a
   reference, macrotick-based time stamps.

## Lab test plan

VN7600 and VN7610 on one bus (channel A, later A+B):
- `cold-helper` on VN7600 + `normal` on VN7610 (done), then `sync` and `cold` on VN7610 with
  VN7600 as the other coldstart node.
- `spy` on VN7610 while the VN7600 starts and stops the cluster: all startup frames and the failing
  startup attempts must be visible.
- Restbus: VN7600 simulates an "ECU" from a FIBEX file, VN7610 runs `normal` and checks every slot.
- With a real ECU: `cold-helper` alone with one ECU, then `cold` as the second coldstart node.

The device commands named here are the ones already identified for the VN7610 and VN7600
(`docs/vn7610-flexray-tx-re.md`); the sync-only and wakeup variants still need to be confirmed on
the hardware.
