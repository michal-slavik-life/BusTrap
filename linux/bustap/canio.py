"""SocketCAN access: raw sockets for receiving, BCM sockets for cyclic sending (in the kernel), raw writes for one-shots.
BusTap on Linux runs in the same VM as vn1640d / pcand, so it talks to vcan0..4 directly (no socketcand)."""
from __future__ import annotations

import collections
import os
import select
import socket
import struct
import threading
import time

CAN_EFF_FLAG = 0x80000000
CAN_RTR_FLAG = 0x40000000
CAN_ERR_FLAG = 0x20000000
CAN_EFF_MASK = 0x1FFFFFFF
CAN_ERR_MASK = 0x1FFFFFFF

FRAME = struct.Struct("=IB3x8s")             # struct can_frame (classic CAN)
SOL_CAN_RAW = getattr(socket, "SOL_CAN_RAW", 101)
CAN_RAW_ERR_FILTER = getattr(socket, "CAN_RAW_ERR_FILTER", 2)
SO_TIMESTAMP = getattr(socket, "SO_TIMESTAMP", 29)
TIMEVAL = struct.Struct("@ll")

# BCM (linux/can/bcm.h)
BCM_HEAD = struct.Struct("@3I4l2I0q")         # opcode, flags, count, ival1 (sec, usec), ival2 (sec, usec), can_id, nframes
TX_SETUP, TX_DELETE, TX_SEND = 1, 2, 4
SETTIMER, STARTTIMER = 0x0001, 0x0002


class Frame:
    """One received (or loaded) CAN frame."""
    __slots__ = ("seq", "channel", "tx", "time", "id", "ext", "rtr", "error", "data", "dt", "count", "not_on_bus", "note")

    def __init__(self, channel, time_, can_id, ext, data, tx=False, error=False, rtr=False):
        self.seq = 0
        self.channel = channel
        self.tx = tx
        self.time = time_
        self.id = can_id
        self.ext = ext
        self.rtr = rtr
        self.error = error
        self.data = bytes(data)
        self.dt = 0.0
        self.count = 0
        self.not_on_bus = False
        self.note = ""            # name of the transmit row that sent it

    @property
    def key(self):
        return self.id | CAN_EFF_FLAG if self.ext else self.id

    @property
    def ch_key(self):
        return (self.channel << 32) | self.key


def vcan(channel: int) -> str:
    return f"vcan{channel}"


def interface_exists(name: str) -> bool:
    return os.path.exists(f"/sys/class/net/{name}")


def pack_frame(can_id: int, ext: bool, data: bytes) -> bytes:
    cid = (can_id & CAN_EFF_MASK) | CAN_EFF_FLAG if ext else can_id & 0x7FF
    return FRAME.pack(cid, len(data), bytes(data).ljust(8, b"\0"))


class Receiver:
    """Reads every selected vcan on one thread; frames go into a deque the UI drains (thread-safe append/popleft)."""

    def __init__(self, channels, error_frames=True):
        self.inbox = collections.deque()
        self.socks = {}
        for ch in channels:
            s = socket.socket(socket.AF_CAN, socket.SOCK_RAW, socket.CAN_RAW)
            s.setsockopt(socket.SOL_SOCKET, SO_TIMESTAMP, 1)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
            if error_frames:
                s.setsockopt(SOL_CAN_RAW, CAN_RAW_ERR_FILTER, struct.pack("=I", CAN_ERR_MASK))
            s.bind((vcan(ch),))
            s.setblocking(False)
            self.socks[s.fileno()] = (s, ch)
        self._r, self._w = os.pipe()
        self._stop = False
        self.thread = threading.Thread(target=self._run, name="bustap-rx", daemon=True)
        self.thread.start()

    def _run(self):
        anc = socket.CMSG_SPACE(TIMEVAL.size)
        fds = list(self.socks) + [self._r]
        while not self._stop:
            try:
                ready, _, _ = select.select(fds, [], [], 0.5)
            except (OSError, ValueError):
                return
            for fd in ready:
                if fd == self._r:
                    return
                s, ch = self.socks[fd]
                for _ in range(256):                      # drain, but let the other channels have a turn
                    try:
                        raw, ancdata, _flags, _addr = s.recvmsg(FRAME.size, anc)
                    except BlockingIOError:
                        break
                    except OSError:
                        return
                    ts = None
                    for level, typ, val in ancdata:
                        if level == socket.SOL_SOCKET and typ == SO_TIMESTAMP and len(val) >= TIMEVAL.size:
                            sec, usec = TIMEVAL.unpack(val[:TIMEVAL.size])
                            ts = sec + usec / 1e6
                    if len(raw) < FRAME.size:
                        continue
                    cid, dlc, data = FRAME.unpack(raw)
                    if cid & CAN_ERR_FLAG:
                        f = Frame(ch, ts or time.time(), cid & CAN_ERR_MASK, False, data[:8], error=True)
                    else:
                        ext = bool(cid & CAN_EFF_FLAG)
                        f = Frame(ch, ts or time.time(), cid & (CAN_EFF_MASK if ext else 0x7FF), ext,
                                  b"" if cid & CAN_RTR_FLAG else data[:min(dlc, 8)], rtr=bool(cid & CAN_RTR_FLAG))
                    self.inbox.append(f)

    def close(self):
        self._stop = True
        try:
            os.write(self._w, b"x")
        except OSError:
            pass
        self.thread.join(timeout=2)
        for s, _ in self.socks.values():
            s.close()
        os.close(self._r)
        os.close(self._w)


class Transmitter:
    """One BCM socket per channel for cyclic jobs (closing it stops all its cycles in the kernel)
    and one raw socket per channel for one-shot frames."""

    def __init__(self, channels):
        self.bcm = {}
        self.raw = {}
        for ch in channels:
            b = socket.socket(socket.AF_CAN, socket.SOCK_DGRAM, socket.CAN_BCM)
            b.connect((vcan(ch),))
            self.bcm[ch] = b
            r = socket.socket(socket.AF_CAN, socket.SOCK_RAW, socket.CAN_RAW)
            r.setsockopt(SOL_CAN_RAW, socket.CAN_RAW_FILTER, b"")      # write only
            r.bind((vcan(ch),))
            self.raw[ch] = r

    @staticmethod
    def _cid(can_id, ext):
        return (can_id & CAN_EFF_MASK) | CAN_EFF_FLAG if ext else can_id & 0x7FF

    def start_cyclic(self, ch, can_id, ext, frames, interval_ms):
        """frames: one payload, or a sequence (e.g. an E2E counter cycle) sent one per interval."""
        sec, usec = divmod(int(round(interval_ms * 1000)), 1_000_000)
        cid = self._cid(can_id, ext)
        head = BCM_HEAD.pack(TX_SETUP, SETTIMER | STARTTIMER, 0, 0, 0, sec, usec, cid, len(frames))
        body = b"".join(pack_frame(can_id, ext, d) for d in frames)
        self.bcm[ch].send(head + body)

    def stop_cyclic(self, ch, can_id, ext):
        try:
            self.bcm[ch].send(BCM_HEAD.pack(TX_DELETE, 0, 0, 0, 0, 0, 0, self._cid(can_id, ext), 0))
        except OSError:
            pass

    def send_once(self, ch, can_id, ext, data):
        self.raw[ch].send(pack_frame(can_id, ext, data))

    def close(self):
        for s in list(self.bcm.values()) + list(self.raw.values()):
            s.close()
        self.bcm.clear()
        self.raw.clear()
