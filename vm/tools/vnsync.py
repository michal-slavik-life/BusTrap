#!/usr/bin/env python3
"""vnsync - common time base for interfaces connected with the SYNC cable.

The bridges (vn1640d, vn7600d) send UDP text lines to 127.0.0.1:29620:
  PULSE <dev> src=0xNN t=<device ticks> hz=<tick rate> host=<CLOCK_MONOTONIC ns>
  CAN <dev> if=<vcan> id=<hex> dlc=N data=<hex> t=<device ticks> host=<ns>

vnsync pairs the pulses of every device with the pulses of the master (the device that generates them, vn1640d -S),
fits device time -> master time over a running window, and measures the constant offset between devices with CAN
frames that both received from a shared bus. Results:
  /run/vector/sync.json            status (devices, connected, offset, drift, residual), rewritten every second
  TCP 127.0.0.1:29621              synced frame stream: one line per CAN frame with the time in master nanoseconds
                                   "CAN <dev> if=<vcan> id=<hex> dlc=N data=<hex> t=<master ns> te=<epoch ns> sync=0|1"
                                   "FR <dev> A|B rx|txack|spy slot= cycle= ... data=<hex> t=<master ns> te=<epoch ns> sync=0|1"
                                   te = the same instant on the host's wall clock (CLOCK_REALTIME, like the kernel time
                                   stamps socketcand reports); sync=0 = device not on the SYNC cable (te = receive time)

usage: vnsync daemon [--master VN1640A] [--window 60]
       vnsync status            print /run/vector/sync.json
       vnsync reset             forget the measured frame offsets (daemon re-measures)
       vnsync master NAME       use NAME (e.g. VN7600) as the reference time base; kept in /etc/default/vnsync

The master is the reference time base. It does not have to be the device that generates the pulses (vn1640d -S):
every device on the SYNC cable sees the same edges, so any of them can be the reference.
"""
import json, os, socket, statistics, sys, threading, time
from collections import deque

UDP = ("127.0.0.1", 29620)
TCP = ("127.0.0.1", 29621)
STATUS = "/run/vector/sync.json"
CMD = "/run/vector/vnsync.cmd"
# Several pulse events arrive per edge; use one fixed source per model (the one with the smallest jitter).
PULSE_SRC = {"VN1640A": 0x0D, "VN7600": 0x06}


class Device:
    def __init__(self, name):
        self.name = name
        self.hz = 0
        self.src = PULSE_SRC.get(name)
        self.pulses = deque(maxlen=400)       # (ticks, host_ns)
        self.last_pulse_host = 0
        self.last_seen_host = 0
        self.frames = 0
        self.fit = None                       # (k ns per tick, dev_ref ticks, master_ref ns, rms, max, n)
        self.frame_off = deque(maxlen=300)    # master_ns - mapped device ns of shared CAN frames
        self.recent = deque(maxlen=2000)      # (host_ns, key, ticks)


class Sync:
    def __init__(self, master, window):
        self.master_name = master
        self.window = window
        self.dev = {}
        self.lock = threading.Lock()
        self.clients = []
        self.host_fit = None

    def get(self, name):
        d = self.dev.get(name)
        if d is None:
            d = self.dev[name] = Device(name)
        return d

    # ---- input
    def on_line(self, line):
        f = line.split()
        if len(f) < 3:
            return
        kv = dict(x.split("=", 1) for x in f[2:] if "=" in x)
        now = time.monotonic_ns()
        out = None
        with self.lock:
            d = self.get(f[1])
            d.last_seen_host = now
            if f[0] == "PULSE":
                src = int(kv["src"], 0)
                if d.src is None:
                    d.src = src
                if src != d.src:
                    return
                d.hz = int(kv["hz"])
                d.pulses.append((int(kv["t"]), int(kv["host"])))
                d.last_pulse_host = now
                self.refit(d)
            elif f[0] == "CAN":
                d.frames += 1
                ticks, host = int(kv["t"]), int(kv["host"])
                key = (kv["id"], kv.get("data", ""))
                d.recent.append((host, key, ticks))
                self.match_frame(d, host, key, ticks)
                out = self.emit(d, kv, ticks)
            elif f[0] == "FR" and "t" in kv:
                out = self.emit_fr(d, line, int(kv["t"]), int(kv["host"]))
        if f[0] in ("CAN", "FR") and out:
            self.broadcast(out)

    # ---- fit
    def master(self):
        m = self.dev.get(self.master_name)
        return m if m and m.pulses else None

    def refit(self, d):
        m = self.master()
        if not m:
            return
        if d is m:
            self.fit_host(m)
            for o in self.dev.values():
                if o is not m:
                    self.refit(o)
            nominal = 1e9 / m.hz
            m.fit = (nominal, 0, 0, 0.0, 0.0, len(m.pulses))
            return
        pairs = []
        mp = list(m.pulses)
        j = 0
        for ticks, host in list(d.pulses)[-self.window:]:
            while j + 1 < len(mp) and abs(mp[j + 1][1] - host) <= abs(mp[j][1] - host):
                j += 1
            if mp and abs(mp[j][1] - host) < 200_000_000:   # pulses are 1 s apart, host jitter is ms
                pairs.append((ticks, mp[j][0] * (1e9 / m.hz)))
        if len(pairs) < 3:
            d.fit = None
            return
        xs = [p[0] for p in pairs]
        ys = [p[1] for p in pairs]
        x0, y0 = xs[-1], ys[-1]
        dx = [x - x0 for x in xs]
        dy = [y - y0 for y in ys]
        mx, my = sum(dx) / len(dx), sum(dy) / len(dy)
        sxx = sum((x - mx) ** 2 for x in dx)
        if sxx == 0:
            return
        k = sum((x - mx) * (y - my) for x, y in zip(dx, dy)) / sxx
        b = my - k * mx
        res = [y - (b + k * x) for x, y in zip(dx, dy)]
        rms = (sum(r * r for r in res) / len(res)) ** 0.5
        d.fit = (k, x0, y0 + b, rms, max(abs(r) for r in res), len(pairs))

    def fit_host(self, m):
        """master ns -> host CLOCK_MONOTONIC ns (absolute placement; host jitter averages out over the window)"""
        pts = [(t * (1e9 / m.hz), h) for t, h in list(m.pulses)[-self.window:]]
        if len(pts) < 2:
            self.host_fit = (pts[0][0], pts[0][1], 1.0)
            return
        x0, y0 = pts[-1]
        dx = [x - x0 for x, _ in pts]
        dy = [y - y0 for _, y in pts]
        mx, my = sum(dx) / len(dx), sum(dy) / len(dy)
        sxx = sum((x - mx) ** 2 for x in dx) or 1.0
        k = sum((x - mx) * (y - my) for x, y in zip(dx, dy)) / sxx
        # offset: the fastest pulse (smallest host latency) bounds the true placement best
        b = min(y - k * x for x, y in zip(dx, dy))
        self.host_fit = (x0, y0 + b, k)

    def to_epoch(self, master_ns):
        x0, y0, k = self.host_fit
        return y0 + k * (master_ns - x0) + (time.time_ns() - time.monotonic_ns())

    def to_master(self, d, ticks):
        if d.fit is None:
            return None
        k, x0, y0, *_ = d.fit
        return y0 + k * (ticks - x0)

    # ---- shared CAN frames: constant offset between devices
    def match_frame(self, d, host, key, ticks):
        m = self.master()
        if not m or d is m or d.fit is None:
            return
        hits = [r for r in m.recent if r[1] == key and abs(r[0] - host) < 5_000_000]
        if len(hits) != 1:
            return
        md = self.to_master(m, hits[0][2])
        dd = self.to_master(d, ticks)
        d.frame_off.append(md - dd)

    def offset(self, d):
        if len(d.frame_off) < 5:
            return None
        return statistics.median(d.frame_off)

    def emit(self, d, kv, ticks):
        t = self.to_master(d, ticks)
        if t is None or self.host_fit is None:
            t, te, sync = 0, int(kv["host"]) + (time.time_ns() - time.monotonic_ns()), 0
        else:
            off = self.offset(d)
            if off is not None:
                t += off
            te, sync = self.to_epoch(t), 1
        return "CAN %s if=%s id=%s dlc=%s data=%s t=%d te=%d sync=%d\n" % (d.name, kv.get("if", ""), kv["id"], kv.get("dlc", "0"), kv.get("data", ""), t, te, sync)

    def emit_fr(self, d, line, ticks, host):
        """FlexRay frame line from the bridge, re-stamped like CAN frames (same device clock, same mapping)"""
        base = " ".join(x for x in line.split() if not x.startswith(("t=", "host=")))
        t = self.to_master(d, ticks)
        if t is None or self.host_fit is None:
            return "%s t=0 te=%d sync=0\n" % (base, host + (time.time_ns() - time.monotonic_ns()))
        off = self.offset(d)
        if off is not None:
            t += off
        return "%s t=%d te=%d sync=1\n" % (base, t, self.to_epoch(t))

    # ---- output
    def status(self):
        now = time.monotonic_ns()
        out = {"master": self.master_name, "pulse_source": self.pulse_source(), "time": time.time(), "devices": []}
        with self.lock:
            for d in sorted(self.dev.values(), key=lambda x: (x.name != self.master_name, x.name)):
                e = {"name": d.name, "master": d.name == self.master_name,
                     "connected": bool(d.last_pulse_host and now - d.last_pulse_host < 3_000_000_000),
                     "pulses": len(d.pulses), "frames": d.frames, "tick_hz": d.hz}
                if d.fit and d.name != self.master_name:
                    k, x0, y0, rms, mx, n = d.fit
                    e.update(drift_ppm=round((k / (1e9 / d.hz) - 1) * 1e6, 3), residual_rms_ns=round(rms, 1),
                             residual_max_ns=round(mx, 1), fit_pulses=n)
                    off = self.offset(d)
                    if off is not None:
                        fo = sorted(d.frame_off)
                        e.update(frame_offset_ns=round(off, 1), frame_spread_ns=round(fo[int(len(fo) * 0.95) - 1] - fo[int(len(fo) * 0.05)], 1),
                                 frame_matches=len(fo))
                out["devices"].append(e)
        return out

    def pulse_source(self):
        try:
            for l in open("/etc/default/vn1640d"):
                if l.startswith("VN1640D_ARGS=") and " -S " in " " + l.split("=", 1)[1].strip('"\n') + " ":
                    return "VN1640A"
        except OSError:
            pass
        return ""

    def broadcast(self, line):
        data = line.encode()
        for c in list(self.clients):
            try:
                c.sendall(data)
            except OSError:
                self.clients.remove(c)
                c.close()


def daemon(args):
    master = args[args.index("--master") + 1] if "--master" in args else "VN1640A"
    window = int(args[args.index("--window") + 1]) if "--window" in args else 60
    s = Sync(master, window)
    os.makedirs(os.path.dirname(STATUS), exist_ok=True)

    def tcp():
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(TCP)
        srv.listen(8)
        while True:
            c, _ = srv.accept()
            s.clients.append(c)

    def writer():
        while True:
            time.sleep(1)
            if os.path.exists(CMD):
                c = open(CMD).read().split()
                os.remove(CMD)
                with s.lock:
                    if c and c[0] in ("reset", "master"):
                        for d in s.dev.values():
                            d.frame_off.clear()
                    if len(c) == 2 and c[0] == "master":
                        s.master_name = c[1]
                        s.host_fit = None
                        for d in s.dev.values():
                            d.fit = None
                        for d in s.dev.values():
                            s.refit(d)
                        print("vnsync: master is now %s" % c[1], flush=True)
            tmp = STATUS + ".tmp"
            with open(tmp, "w") as f:
                json.dump(s.status(), f, indent=1)
            os.replace(tmp, STATUS)

    threading.Thread(target=tcp, daemon=True).start()
    threading.Thread(target=writer, daemon=True).start()
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.bind(UDP)
    print("vnsync: master %s, window %d pulses, udp %s:%d, synced frames tcp %s:%d" % (master, window, *UDP, *TCP), flush=True)
    while True:
        line = u.recv(4096).decode(errors="replace")
        try:
            s.on_line(line)
        except (KeyError, ValueError) as e:
            print("vnsync: bad line %r (%s)" % (line[:80], e), file=sys.stderr, flush=True)


def main():
    a = sys.argv[1:]
    if not a or a[0] == "status":
        try:
            print(open(STATUS).read())
        except OSError:
            print('{"error": "vnsync not running"}')
    elif a[0] == "daemon":
        daemon(a[1:])
    elif a[0] == "reset":
        open(CMD, "w").write("reset\n")
    elif a[0] == "master" and len(a) == 2 and a[1].isalnum():
        open(CMD, "w").write("master %s\n" % a[1])
        with open("/etc/default/vnsync", "w") as f:
            f.write('# reference time base for vnsync (any device on the SYNC cable)\nVNSYNC_ARGS="--master %s"\n' % a[1])
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
