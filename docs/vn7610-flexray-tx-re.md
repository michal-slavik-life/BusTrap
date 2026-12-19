# VN7610 FlexRay TX: static RE notes (vn7610.sys 26.41, read-only)

Status: work in progress, nothing sent to hardware yet.

## Call chain (xlFrTransmit -> wire)
- caller (e.g. 0x14005e6f0 / 0x1400534a0): `frHandlePduFrameCreate` 0x14005d390 returns buffer handles
  hA (A) and hB (B), then `frHandlePduFrameTransmit` 0x14005dfb0(chanIdx, hA, hB, XLfrEvent*, flag).
- r15 = XLfrEvent: +0x08 userHandle, +0x0C flagsChip (1=A, 2=B, 3=A+B, 4/8 cold CC),
  tagData +0x20: flags u16, +0x22 slotID, +0x24 offset, +0x25 repetition, +0x26 payloadLength (words),
  +0x27 txMode (1 cyclic, 2 single shot, 0xFF none), +0x28 incrementSize, +0x29 incrementOffset, +0x2C data.
- If slot == configured key slot (+0x4b0/+0x5d8) and flag==1: payload goes by command 0x50450 (builder 0x140052410)
  ("frHandlePduFrameTransmit (fujitsu)"). Otherwise the generic path below.

## Generic path: "PDU modification" message (ctx+0x4f10, 0x600 bytes)
msg: +0x04 type (3 = frame data update; A+B: 1), +0x08 record count (1, or 2 for A+B),
     +0x0C record size = (2*plen+0x37)&~7, records from +0x18.
record (one per channel):
  +0x00 buffer handle (hA / hB)      +0x04 payload bytes (2*plen)
  +0x08 1 if txMode cyclic/single    +0x0C 0x20 cyclic, 0x30 single shot (or slot > static slots), |1 if flags&8
  +0x10 incrementOffset  +0x14 incrementSize  +0x18 data dword at incrementOffset (masked by size)
  +0x1C (userHandle & [chctx+0xb8]) | [chctx]<<24   (tag for TXACK matching)
  +0x20 bit0 txMode&0x10, bit1 txMode&0x20
  +0x30 payload
Sent by `frHandlePduModification` 0x14005c330 -> 0x140034c30 (USB object vtable+0x220, "DevConIF FIFO",
free space via vtable+0x100 = vnCDrvDevConIFFreeBytesInFifo). The VN7610 has only one data OUT EP (0x03),
so this FIFO is EP 0x03, same as CAN TX.
FIFO packet (when [ctx+0x653c]==0): +0x00 total len (0x20 + records), +0x04 u32 6 (event tag 0x0006),
+0x08 last-packet flag, +0x10 msg type, +0x14 record count, +0x18 extra dword count, +0x20 records (max 0xdb0).
When [ctx+0x653c]!=0 the msg itself is written with byte flag 1 (unknown which applies to the VN7610).

## Buffer setup: frHandlePduFrameCreate 0x14005d390
Builds descriptors and calls 0x14005a0a0 (allocates/configures a message buffer; handle back in desc+0x10)
and 0x14005a700. Descriptor fields seen: +0x14 payload bytes (0xfe for dynamic), +0x18 0x30/0x31,
+0x18 slotID, +0x1C offset, +0x20 repetition, +0x10 flags (|2 dynamic, |4 static), +0x38 0xFFFFFFFF.
TODO: decode 0x14005a0a0 / 0x14005a700 and the FIFO message types they send.

## Buffer create packet (0x14005a0a0, path [ctx+0x653c]==0), via FIFO (EP 0x03)
+0x00 len = (size+0x33)&~7   +0x04 u32 1 (event tag 0x0001)   +0x08 1   +0x0C 0
+0x10 buffer index (driver counter ctx+0x250, < 0x800)   +0x14 size   +0x18 size
+0x1C desc+0x18 (0x30 static frame / 0x31 with flags&8)  +0x20 desc+0x1C  +0x24 desc+0x20  +0x28 desc+0x24
+0x2C initial data (size bytes)
Handle returned to caller: ((chctx[0]<<8 | chctx[0x60]&0xff) << 16) | index.
Slot/offset/repetition go in a second descriptor (ctx+0x4f10) handled by 0x14005a700 (large, not decoded).

## Live facts (2026-12-19)
- 0x0081 RX events on the VN7610 in NORMAL_ACTIVE are 32 bytes, header only: +0x18 flags u16, +0x1A header CRC,
  +0x1C slot u16, +0x1E cycle, +0x1F 0 (no payload). Payload needs configured RX buffers (same object protocol).
- Spy (0x50465 {1,1,1}) gives 0x008E events WITH payload (60 bytes: +0x20 slot|crc<<16?, +0x24 len/cycle,
  +0x28 24-bit frame CRC, +0x2C 16 bytes data) but only until the CC is active (16 events during startup).
- VN7600 startup frames carry 16 zero bytes (gPayloadLengthStatic 8 words).
- Hack 0x50435 with flags 0 in slot 5 (integrating VN7610): nothing appears in slot 5 at the VN7600.

## Frame (slot) config packet: tail of 0x14005a700 (path [ctx+0x653c]==0)
buffer [chctx+0x8]:
+0x00 len = ((ec+cnt)*8 + 0x27) & ~7      +0x04 u32 2 (event tag 0x0002)   +0x08 1   +0x0C 0
+0x10 TXACK tag ((desc+4 & [chctx+0xb8]) | [chctx]<<24), bit31 = desc+0x10 bit0
+0x14 cnt (desc+0x8)   +0x18 ec (desc+0xC)   +0x1C flags only: key-slot bits (0x10/0x20/0x40) | desc+0x10 (FrameCreate: 1|4 static, 1|2 dynamic).
      The buffer handle is NOT here; it is e[0] of the trailing entry (+0x28 for cnt=1).
+0x20 cnt entries, 8 bytes each: u32 entry+0xC (PduFrameCreate writes 2 or a computed value), u16 slot, u8 offset, u8 repetition
      (entries in desc from +0x18, stride 0x18: +0 slot, +4 offset, +8 rep, +0xC value)
then ec entries, 8 bytes: u32 e[0], u16 e[8], u8 e[4], u8 4 if e[8]==0xFFFF (PduFrameCreate: e[0]=?, e[4]=0, e[8]=0xFFFFFFFF)
then a flag byte |= 3 or 2 at [pkt + (idx + cnt + 2)*8 + 0x17] (= last byte of the trailing entry; FrameCreate passes r9b=1, so the base value is 0 -> 3).
Buffer create +0x24 = incrementSize code (0->0, 4->1, 8->2, 0x10->4, 0x20->8): 0 for FrameCreate.
[ctx+0x653c]: no direct store in the driver (filled by a block copy, probably from a firmware capability reply); the packets above assume 0.
Manual 13.5.9: xlFrTransmit can be called before and after channel activation.
desc+0x10 flags from PduFrameCreate: |2 dynamic slot (slot > gNumberOfStaticSlots), |4 static; bit0 from frame flags&0x20 logic.

## Event tags seen so far in the TX FIFO protocol
0x0001 create buffer, 0x0002 frame/slot config, 0x0006 PDU modification (msg type 3 = data update).
Open: the EP 0x03 wire prefix for FlexRay (CAN uses {u16 len, u16 hw channel}); the handle's high half
(chctx[0], chctx[0x60]); RX buffer setup for payload reception.
A USB capture of the official Windows driver doing xlFrTransmit would settle all of these at once.

## VERIFIED ON HARDWARE (2026-12-19 ~14:50)
VN7610 transmits a static frame in slot 5, received by the VN7600 with the exact payload:
`FR VN7600 A rx slot=5 cycle=30 flags=0x0100 len=16 data=11223344556677889900AABBCCDDEEFF` (1200 frames / 6 s = every cycle).
Working sequence (vn_frprobe STEPS=t,c,m,B,S,a then D after NORMAL_ACTIVE, FRTXCH=0):
1. EP 0x03: {u16 len, u16 ch=0} + tag 1 buffer create (idx 0, 16 bytes, type 0x30, initial data)
2. EP 0x03: {u16 len, u16 0} + tag 2 slot config (tag 0x80000000, cnt 1, ec 1, flags 5, entry {chip 1, slot 5, off 0, rep 1}, trailing {handle 0, 0xFFFF, 0, 3})
3. 0x50402 activate, wait for NORMAL_ACTIVE
4. EP 0x03: {u16 len, u16 0} + tag 6 msg type 3 data update (handle 0, 16 bytes, +0x28 1, +0x2C 0x20 cyclic, data at record+0x30)
B and S alone do not transmit; the data update (D) arms the buffer.
TXACK on the VN7610: tag 0x0083, 48 bytes: +0x04 echoes the slot-config tag (0x80000000), +0x18 flags u16 (0x8040/0x8000),
+0x1A header CRC, +0x1C slot u16, +0x1E cycle, +0x1F payload words, +0x20 data.
No wedge of the command path in any of the runs; health probe 0x20002 must be sent with len 0x9C.

## Correction: RX "header only" was wrong (2026-12-19)
The 0x0081 frames in slots 1/2 have flags 0x0107 = STARTUP|SYNC|NULLFRAME: the VN7600 startup frames are null frames
(nobody ever wrote their payload), so len=0 is correct. Header CRC check: spy event shows 0x11B = slot 1, sync+startup,
payload length 8 words. Frames with data are delivered with payload (VN7600 shows slot 5/11 data; VN7610 TXACK 0x0083
uses the same layout +0x1F words, +0x20 data). No RX buffer setup is needed for payload.
Not yet verified on the VN7610 RX side because no other node sends a data frame yet (VN7600 TX not implemented).
