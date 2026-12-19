# Time synchronization over the SYNC cable (measured 2026-12-19)

Setup: VN1640A and VN7600 connected with the Vector SYNC cable.

- `0x20072` (len 0x10, flags 0) on the VN1640A generates a sync pulse on the cable (manual pulse, only
  while hardware sync mode is off).
- Every device on the cable reports the pulse as event tag `0x000B` (size 24), several per pulse
  (+0x0C source: VN1640A 0x0D/0x05/0x01/0x06, VN7600 0x06/0x01/0x02). +0x14 u32 = time stamp of the
  pulse, +0x10 = time the event was written.
- Time stamp units: VN1640A 1 ns, VN7600 1/52 MHz (19.23 ns).
- 8 pulses about 0.5 s apart: the ratio of the intervals is constant (19.23041) on both devices, so
  both captured the same physical edges. Linear fit VN7600 ticks -> VN1640A ns: residuals within
  ±8 ns, clock difference between the two devices -18.5 ppm.

So the pulses give a common time base with about 10 ns accuracy (limited by the VN7600 tick) without
the hardware sync mode commands (0x140001 / 0x140002 are not used).


## End-to-end check with CAN frames (2026-12-19)

VN1640A bridge with `-S 1000` (pulse every second), VN7600 bridge, 20 CAN frames sent by the VN7610
on the shared bus, received by VN1640A CH4 and VN7600 CAN1. VN7600 CAN time stamps (tag 0x200, +0x14)
mapped to VN1640A time with the fit from 30 pulses (residuals -18..+13 ns):

- difference VN1640A − mapped VN7600 for the same frame: 677 … 711 ns, i.e. a constant 695 ns with a spread of
  **34 ns**. The cause of the constant is not known (which point of the frame each device stamps, which event field is
  used: VN7600 +0x10 and +0x14 differ by 20 ticks = 385 ns). vnsync therefore measures it instead of assuming it.

Debug switches: `VN_TSDUMP=1` (vn1640d: RX time stamps), `JCAN_SYNC_DUMP=1` (pulses), `VN_RAWDEBUG=1` (vn7600d).

## In operation: vnsync and Sync Setup

- `vn1640d -S 1000` (in /etc/default/vn1640d): the VN1640A is the sync master and sends a pulse every second.
- Bridges send time lines to UDP 127.0.0.1:29620 (`-Y host:port|off`):
  `PULSE <dev> src=0xNN t=<device ticks> hz=<rate> host=<CLOCK_MONOTONIC ns>` and
  `CAN <dev> if=<vcan> id=<hex> dlc=N data=<hex> t=<device ticks> host=<ns>`.
  vn7600d keeps a 64-bit wrap counter fed by +0x10 of every event; vn1640d uses the driver's counter.
- `vnsync` (service, vm/tools/vnsync.py) takes one pulse source per device (VN1640A 0x0D, VN7600 0x06), pairs the
  pulses with the master's by host time (pulses 1 s apart, host jitter ms), fits device ticks -> master ns over the
  last 60 pulses (drift, residual) and measures the constant offset per device from CAN frames that it and the
  master received within 5 ms (median, spread). Status: `/run/vector/sync.json` (`vnsync status`),
  `vnsync reset` re-measures the offsets.
- Compensated frames: TCP 127.0.0.1:29621, one line per frame with `t=<master ns> te=<epoch ns> sync=1`
  (te = the same instant on the VM wall clock, like socketcand's kernel time stamps; sync=0 = device not on the cable).
- Measured 2026-12-19 with vnsync: VN7600 drift -18.49 ppm, pulse fit ±5..13 ns RMS, offset 667..678 ns
  (spread 19 ns); after compensation the same CAN frame on VN1640A and VN7600 agrees within ±25 ns.
- BusTap (Mac) 0.7.8: button **Sync…** / menu Sync Setup: interfaces, SYNC cable connected or not, drift, pulse fit,
  offset; "Re-measure Offsets"; "Compensate" replaces the time stamp of received frames with the common time base
  (reads the TCP stream over ssh). Resolution in the app is about 0.25 µs (time stored as Double seconds).

### Choosing the master (BusTap 0.7.9)

The master is the reference time base and can be any interface on the SYNC cable (Sync Setup: picker
"Master (time base)", or `sudo vnsync master VN7600`; kept in /etc/default/vnsync). It is independent of the interface
that generates the pulses, which is still the VN1640A (`vn1640d -S`). Checked: master VN7600 -> VN1640A drift +18.47 ppm,
offset −672 ns (the mirror of the VN1640A-master values). Generating the pulses on another interface is not done yet
(VN7600 pulse command not confirmed; VN7610/VN5620 would use 0x20072 like the VN1640A).

### FlexRay on the common time base (2026-12-19)

vn7600d sends its FlexRay frames (rx, txack, spy) to vnsync too, with the same 52 MHz counter as its CAN frames
(+0x14 in both event types). vnsync re-stamps them like CAN: TCP 29621, `FR VN7600 A rx slot= ... t=<master ns> te=<epoch ns> sync=1`.
Check over 8 s (1599 FlexRay cycles, VN7600 as coldstart node, master VN1640A): cycle period on the common axis
4 999 883 ns (the VN7600 crystal is ~20 ppm off the VN1640A), standard deviation 30 ns. CAN frames in the same capture:
VN1640A vs VN7600 within 651..678 ns before and 5 ns after the offset compensation. So CAN and FlexRay on one
interface and CAN across interfaces are on one time base well inside Vector's 1 µs specification.
Not covered: FlexRay on the VN7610 (not on the SYNC cable).
