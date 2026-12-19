# TODO

Next steps, in this order.

## 1. Synchronization
Common time base for several interfaces, so frames from different devices can be compared on one
time axis (as with the Vector SYNC cable).
- VN1640A, VN7600 and VN5620 have the SYNC connector. Enable the sync pulse on the devices and
  read the synchronized hardware time stamps.
- Bridges: put the hardware time stamp into the SocketCAN frames (`SO_TIMESTAMPING`) instead of the
  host receive time.
- Test: same frame on two devices connected with the SYNC cable, check the time difference.

## 2. Trigger input
Digital input/output of the interfaces (VN7600 trigger ports, VN1640A/VN7610 digital I/O).
- Read input edges as events with time stamp (log next to the CAN/FlexRay traces).
- Set outputs, start a trace or a transmit list on a trigger.

## 3. Ethernet
Automotive Ethernet (100BASE-T1 / BroadR-Reach) on the VN5620, and the Ethernet ports of the VN7610.
- Bring up the Ethernet channels and expose them as Linux network interfaces (TAP), so tcpdump,
  Wireshark and SOME/IP tools work.
- Never touch the Ethernet firmware update or flash commands.

## 4. Hardware configuration tool
A tool in the style of the Vector Hardware Config: one place to see and set up all interfaces.
- List the connected devices (type, serial number, firmware, piggybacks / transceivers per channel).
- Assign channels to vcan interfaces, set bit rate, listen-only, CAN FD, FlexRay cluster
  configuration, and write `/etc/default/*` for the bridges.
- Show bus state per channel (error counters, bus-off, FlexRay POC state).
- Command line first, then a GUI page in BusTap.

## 5. FlexRay operating modes
Extend the FlexRay modes for ECU development: spy (asynchronous monitor), normal, sync node,
coldstart node, coldstart helper for a bench with one ECU, wakeup; cluster configuration from
FIBEX/ARXML, restbus simulation, fault injection. Design: `docs/flexray-modes.md`.

## 6. K-Line (VN1640A)

The VN1640A also has K-Line channels (Michal, 2026-12-19). Goal: K-Line (ISO 9141 / ISO 14230 KWP2000) receive and
transmit through the bridge, next to CAN on the same interface. Needs the driver commands for the K-Line channels.
