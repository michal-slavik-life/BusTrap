#!/usr/bin/env python3
"""Simulated ECU (XCP on CAN or CCP slave) for testing BusTap's XCP/CCP measuring on a virtual CAN.

Runs in the Linux VM on an isolated vcan (never on vcan0..3, they go to the real bus). No seed & key.

  python3 ecu_sim.py --proto xcp --bus vcan8 --rx 111 --tx 222 --mem FACD01A2=00000064 ...
  python3 ecu_sim.py --proto ccp --bus vcan8 --rx 0CF12504x --tx 0CF1242Bx --station 0500 --mem 500186A3=04D2

IDs are hex; a trailing "x" means extended. --mem ADDR=BYTES gives memory contents (bytes in memory order).
--motorola: XCP slave reports Motorola byte order (addresses big endian); CCP uses big endian by default
(--intel to change). --no-short: reject SHORT_UPLOAD / SHORT_UP (tests the SET_MTA + UPLOAD fallback).
--locked: answer reads with ACCESS_LOCKED (tests the seed & key message). Stops on stdin EOF or Ctrl+C.
"""
import argparse, socket, struct, sys, threading

p = argparse.ArgumentParser()
p.add_argument("--proto", choices=["xcp", "ccp"], required=True)
p.add_argument("--bus", required=True)
p.add_argument("--rx", required=True)
p.add_argument("--tx", required=True)
p.add_argument("--station", default="0")
p.add_argument("--mem", action="append", default=[])
p.add_argument("--motorola", action="store_true")
p.add_argument("--intel", action="store_true")
p.add_argument("--no-short", action="store_true")
p.add_argument("--locked", action="store_true")
p.add_argument("--quiet", action="store_true")
a = p.parse_args()

if a.bus in ("vcan0", "vcan1", "vcan2", "vcan3"):
    sys.exit("refusing: %s is bridged to the real bus" % a.bus)

def canid(s):
    ext = s.lower().endswith("x")
    v = int(s.rstrip("xX"), 16)
    return v, ext

RX, RX_EXT = canid(a.rx)
TX, TX_EXT = canid(a.tx)
STATION = int(a.station, 16)
BE = a.motorola if a.proto == "xcp" else not a.intel
mem = {}
for m in a.mem:
    addr, data = m.split("=")
    for i, b in enumerate(bytes.fromhex(data)):
        mem[int(addr, 16) + i] = b

def read(addr, n):
    return bytes(mem.get(addr + i, 0) for i in range(n))

def address(b):
    return int.from_bytes(b, "big" if BE else "little")

s = socket.socket(socket.PF_CAN, socket.SOCK_RAW, socket.CAN_RAW)
s.bind((a.bus,))
FMT = "=IB3x8s"

def send(data):
    data = bytes(data).ljust(8, b"\0")
    cid = TX | (socket.CAN_EFF_FLAG if TX_EXT else 0)
    s.send(struct.pack(FMT, cid, 8, data))

def log(*x):
    if not a.quiet:
        print(*x, flush=True)

mta = [0, 0]
connected = False

def xcp(d):
    global connected
    c = d[0]
    if c == 0xFF:
        connected = True
        send([0xFF, 0x05, 0x01 if BE else 0x00, 0x08, 0x08, 0x00, 0x01, 0x01])
    elif not connected:
        return
    elif c == 0xFE:
        connected = False
        send([0xFF])
    elif c == 0xFD:
        send([0xFF, 0, 0, 0, 0, 0])
    elif c == 0xF4:
        if a.no_short:
            send([0xFE, 0x20])
        elif a.locked:
            send([0xFE, 0x25])
        else:
            send([0xFF] + list(read(address(d[4:8]), d[1])))
    elif c == 0xF6:
        mta[0] = address(d[4:8])
        send([0xFF])
    elif c == 0xF5:
        if a.locked:
            send([0xFE, 0x25]); return
        n = d[1]
        send([0xFF] + list(read(mta[0], n)))
        mta[0] += n
    else:
        send([0xFE, 0x20])

def ccp(d):
    global connected
    c, ctr = d[0], d[1]
    if c == 0x01:
        if d[2] | d[3] << 8 == STATION:
            connected = True
            send([0xFF, 0x00, ctr])
        return
    if not connected:
        return
    if c == 0x07:
        connected = False
        send([0xFF, 0x00, ctr])
    elif c == 0x0F:
        if a.no_short:
            send([0xFF, 0x30, ctr])
        elif a.locked:
            send([0xFF, 0x35, ctr])
        else:
            send([0xFF, 0x00, ctr] + list(read(address(d[4:8]), d[2])))
    elif c == 0x02:
        mta[d[2] & 1] = address(d[4:8])
        send([0xFF, 0x00, ctr])
    elif c == 0x04:
        if a.locked:
            send([0xFF, 0x35, ctr]); return
        n = d[2]
        send([0xFF, 0x00, ctr] + list(read(mta[0], n)))
        mta[0] += n
    else:
        send([0xFF, 0x30, ctr])

def loop():
    while True:
        frame = s.recv(16)
        cid, dlc, data = struct.unpack(FMT, frame)
        ext = bool(cid & socket.CAN_EFF_FLAG)
        if (cid & socket.CAN_EFF_MASK) != RX or ext != RX_EXT or dlc < 1:
            continue
        d = list(data[:dlc]) + [0] * (8 - dlc)
        log("rx", bytes(d).hex(" "))
        (xcp if a.proto == "xcp" else ccp)(d)

threading.Thread(target=loop, daemon=True).start()
print("ecu_sim %s on %s ready" % (a.proto, a.bus), flush=True)
try:
    sys.stdin.read()          # until EOF (ssh closed) or Ctrl+C
except KeyboardInterrupt:
    pass
