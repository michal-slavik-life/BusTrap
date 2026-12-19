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

## Around the modes

1. **Cluster configuration from FIBEX / ARXML** instead of the hand-written `.cfg`: cluster
   parameters, node parameters of the replaced ECU (key slot, startup/sync), frame triggering.
2. **Restbus simulation (ECU replacement):** transmit the frames of missing ECUs from the database
   with their timing: static and dynamic segment, base cycle + cycle repetition (cycle
   multiplexing), PDUs and update bits, alive counters and CRC (AUTOSAR E2E), signal values
   changeable at runtime (BusTap, UDP/socket API).
3. **Transmit modes per slot:** cyclic, single shot, on change; null frame / stop; dynamic segment
   frames with variable length.
4. **Reception with time stamps** in the trace formats the tools know (ASC/BLF/MF4), symbol window
   events (MTS, CAS, WUS), POC state, cycle counter, error flags (syntax, content, boundary).
5. **Fault injection** for ECU robustness tests: drop a frame for N cycles, send a null frame, wrong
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
