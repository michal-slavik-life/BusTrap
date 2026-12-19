#!/usr/bin/env python3
"""Cyklicka testovaci zprava na PEAK (can0): ID 0x123, 8 B, kazdych 100 ms.
Bajt 0 = citac 0..255, bajty 1..7 = 11 22 33 44 55 66 77. Spusteni bez root (raw CAN socket)."""
import socket, struct, sys, time
iface = sys.argv[1] if len(sys.argv) > 1 else "can0"
period = float(sys.argv[2]) if len(sys.argv) > 2 else 0.1
s = socket.socket(socket.AF_CAN, socket.SOCK_RAW, socket.CAN_RAW)
s.bind((iface,))
n = 0
while True:
    data = bytes([n & 0xFF, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77])
    frame = struct.pack("=IB3x8s", 0x123, 8, data)
    try:
        s.send(frame)
    except OSError as e:  # buffer full (napr. chybi ACK na sbernici)
        print(f"send error: {e}", flush=True); time.sleep(0.5)
    n += 1
    if n % 50 == 0:
        print(f"odeslano {n} zprav", flush=True)
    time.sleep(period)
