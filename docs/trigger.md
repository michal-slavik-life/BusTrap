# Trigger pins (notes for TODO item 2)

From Michal (2026-12-19), VN7600 / FlexRay family, D-SUB SYNC/trigger connector – **unverified** (source is not a
Vector manual; check against the VN7600 manual before connecting anything):

- pin 2: trigger input
- pin 3: trigger output
- pins 4 and 5: bidirectional, configurable as trigger input or output
- trigger modes and actions are normally configured in the measurement software (CANoe)

Open: which USB commands configure the pins (driver RE: look for DAIO / trigger in the VN7600 and VN1640A drivers),
and how a trigger edge shows up as an event (expected: time-stamped event like the sync pulse 0x000B).

## VN5620

Michal (2026-12-19): the VN5620 also has an I/O port. Include it in the trigger / I/O item; pinout and functions
to be taken from the VN5620 manual.
