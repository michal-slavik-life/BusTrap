#!/usr/bin/env python3
"""vnfibex - FlexRay cluster configuration and restbus simulation from a FIBEX file.

  vnfibex info FILE                          clusters, ECUs, frames (slot, base cycle, repetition, sender)
  vnfibex cfg FILE [--ecu ECU] [-o OUT]      cluster configuration for the bridges (-F): 79 numbers,
                                             XLfrClusterConfig order; node parameters from the ECU the
                                             interface replaces (or the lab defaults)
  vnfibex restbus FILE --ecu ECU[,ECU..]     transmit the frames of the missing ECUs through the VN7610
         [--tx 127.0.0.1:29611] [--ctl 127.0.0.1:29612] [--follow 127.0.0.1:29601|off] [--on-exit remove|stop]
         [--e2e e2e.json] [--set SIGNAL=VALUE ..]

Restbus: every frame the ECUs send on channel A (static and dynamic segment) is configured in the VN7610 with its
slot, base cycle and cycle repetition (cycle multiplexing), filled from the PDU/signal layout with the
signal default values, PDU update bits set. Dynamic frames need a VN7610 cluster configuration with
pMaxPayloadLengthDynamic > 0 (cfg index 43, words), e.g. vm/vectord/fr10m5ms-dyn.cfg. Frames with an alive counter or AUTOSAR E2E protection
(profile 1 or 2, configured in a JSON file because FIBEX does not carry it) are updated once per frame
period: right after the VN7610 reports the transmission (txack events of the bridge, --follow), so the
next transmission carries the next counter; without events on a timer (counter may repeat or skip). Signal values can be changed at runtime with UDP text lines to --ctl:
  "SET <signal>=<physical value>"   "RAW <signal>=<raw value>"   "LIST"  (answer goes back to the sender)
Fault injection (ECU robustness, E2E supervision tests), counted in transmissions of the frame:
  "FAULT <frame|PDU> null N"     N null frames instead of the frame (frame missing for N periods)
  "FAULT <frame|PDU> crc N"      N frames with a wrong E2E CRC
  "FAULT <frame|PDU> freeze N"   counter does not advance for N frames (repeated counter)
  "FAULT <frame|PDU> skip K"     counter jumps by K once (lost frames)
  "FAULT <frame|PDU> off"        end a fault now
On exit (Ctrl-C, SIGTERM) all configured frames are removed from the VN7610 (slots free again;
--on-exit stop keeps them as null frames).

Supported: FIBEX 2.x-4.x (ASAM MCD-2 NET), with or without PDUs, and AUTOSAR 4.x ARXML
(SystemDescription / ECU extract; see vnarxml.py). The parser is picked by the document root.
Signal DEFAULT-VALUE is taken as the coded (raw) value. Bit positions follow FIBEX: BIT-POSITION is the least significant bit, counted from bit 0 of byte 0;
for big endian (IS-HIGH-LOW-BYTE-ORDER true) the following bits continue in the previous byte.
"""
import argparse
import json
import os
import signal
import socket
import sys
import time
import xml.etree.ElementTree as ET

# -------------------------------------------------------------------------------------------- CRC / E2E

def crc8(data, poly, init, xorout):
    c = init
    for b in data:
        c ^= b
        for _ in range(8):
            c = ((c << 1) ^ poly) & 0xFF if c & 0x80 else (c << 1) & 0xFF
    return c ^ xorout


def crc8_sae_j1850(data):        # AUTOSAR Crc_CalculateCRC8, check value 0x4B
    return crc8(data, 0x1D, 0xFF, 0xFF)


def crc8_h2f(data):              # AUTOSAR Crc_CalculateCRC8H2F, check value 0xDF
    return crc8(data, 0x2F, 0xFF, 0xFF)


def e2e_p01_crc(data_id, pdu, crc_byte, mode="both"):
    """E2E profile 1 (variant 1A by default): CRC8 0x1D over Data ID and the PDU without the CRC byte.
    The chained AUTOSAR calls (start 0xFF, not first call, final XOR 0xFF) amount to init 0x00, no XOR."""
    if mode == "both":
        head = [data_id & 0xFF, (data_id >> 8) & 0xFF]
    elif mode == "low":
        head = [data_id & 0xFF]
    else:
        raise ValueError("E2E P01 data id mode: both|low")
    body = [b for i, b in enumerate(pdu) if i != crc_byte]
    return crc8(head + body, 0x1D, 0x00, 0x00)


def e2e_p02_crc(data_id_list, pdu, counter):
    """E2E profile 2: CRC8H2F over PDU bytes 1..n-1 and DataIDList[counter]; CRC in byte 0."""
    return crc8_h2f(list(pdu[1:]) + [data_id_list[counter & 0x0F] & 0xFF])

# -------------------------------------------------------------------------------------------- bit layout

def put_bits(buf, lsb, length, value, big_endian):
    value &= (1 << length) - 1
    byte, bit = divmod(lsb, 8)
    for i in range(length):
        if 0 <= byte < len(buf):
            if value >> i & 1:
                buf[byte] |= 1 << bit
            else:
                buf[byte] &= ~(1 << bit) & 0xFF
        bit += 1
        if bit == 8:
            bit = 0
            byte = byte - 1 if big_endian else byte + 1


def get_bits(buf, lsb, length, big_endian):
    v = 0
    byte, bit = divmod(lsb, 8)
    for i in range(length):
        if 0 <= byte < len(buf) and buf[byte] >> bit & 1:
            v |= 1 << i
        bit += 1
        if bit == 8:
            bit = 0
            byte = byte - 1 if big_endian else byte + 1
    return v

# -------------------------------------------------------------------------------------------- FIBEX model

def local(tag):
    return tag.rsplit("}", 1)[-1]


def kids(e, name):
    return [c for c in e if local(c.tag) == name]


def kid(e, name):
    for c in e:
        if local(c.tag) == name:
            return c
    return None


def find(e, *path):
    for p in path:
        if e is None:
            return None
        e = kid(e, p)
    return e


def text(e, *path, default=None):
    e = find(e, *path)
    return e.text.strip() if e is not None and e.text and e.text.strip() else default


def ref(e, name):
    r = kid(e, name) if e is not None else None
    return r.get("ID-REF") if r is not None else None


def num(s, default=None):
    if s is None:
        return default
    s = s.strip()
    if s.lower() in ("true", "false"):
        return 1 if s.lower() == "true" else 0
    try:
        return int(s, 0)
    except ValueError:
        return float(s)


def descendants(e, name):
    return [x for x in e.iter() if local(x.tag) == name]


class Signal:
    def __init__(self, name, length, factor=1.0, offset=0.0, default=0):
        self.name, self.length, self.factor, self.offset = name, length, factor, offset
        self.raw = int(default)

    def set_phys(self, v):
        self.raw = int(round((float(v) - self.offset) / self.factor)) if self.factor else int(v)


class Fibex:
    def __init__(self, path):
        self._load(ET.parse(path).getroot())

    def _load(self, root):
        """Index an already-parsed FIBEX tree. Split out so alternative parsers
        (see vnarxml.Arxml) can hand in a normalised tree and reuse this logic."""
        self.byid = {e.get("ID"): e for e in root.iter() if e.get("ID")}
        self.root = root
        self.clusters = [e for e in descendants(root, "CLUSTER") if e.get("ID")]
        self.channels = {e.get("ID"): e for e in descendants(root, "CHANNEL") if e.get("ID")}
        self.ecus = {text(e, "SHORT-NAME"): e for e in descendants(root, "ECU") if e.get("ID")}
        self.signals = {}
        for s in descendants(root, "SIGNAL"):
            if not s.get("ID"):
                continue
            name = text(s, "SHORT-NAME", default=s.get("ID"))
            length, factor, offset = self._coding(ref(s, "CODING-REF"))
            default = num(text(s, "DEFAULT-VALUE"), 0)
            self.signals[s.get("ID")] = Signal(name, length, factor, offset, default if isinstance(default, int) else 0)
        self.sig_by_name = {s.name: s for s in self.signals.values()}

    def _coding(self, cid):
        c = self.byid.get(cid)
        if c is None:
            return 8, 1.0, 0.0
        bl = descendants(c, "BIT-LENGTH")
        length = int(bl[0].text) if bl else 8
        factor, offset = 1.0, 0.0
        for cm in descendants(c, "COMPU-METHOD"):
            if (text(cm, "CATEGORY") or "").upper() in ("LINEAR", "SCALE-LINEAR"):
                num_e = descendants(cm, "COMPU-NUMERATOR")
                den_e = descendants(cm, "COMPU-DENOMINATOR")
                if num_e:
                    vs = [float(v.text) for v in kids(num_e[0], "V")]
                    ds = [float(v.text) for v in kids(den_e[0], "V")] if den_e else [1.0]
                    if len(vs) >= 2 and ds[0]:
                        offset, factor = vs[0] / ds[0], vs[1] / ds[0]
                break
        return length, factor, offset

    # frame triggerings of one channel: list of dicts
    def triggerings(self, ch):
        out = []
        for ft in descendants(ch, "FRAME-TRIGGERING"):
            t = find(ft, "TIMINGS", "ABSOLUTELY-SCHEDULED-TIMING")
            if t is None:
                continue
            fr = self.byid.get(ref(ft, "FRAME-REF"))
            out.append(dict(id=ft.get("ID"), slot=num(text(t, "SLOT-ID"), 0), base=num(text(t, "BASE-CYCLE"), 0),
                            rep=num(text(t, "CYCLE-REPETITION"), 1), frame=fr,
                            name=text(fr, "SHORT-NAME", default="?") if fr is not None else "?",
                            length=num(text(fr, "BYTE-LENGTH"), 0) if fr is not None else 0))
        return out

    def channel_letter(self, ch):
        n = text(ch, "FLEXRAY-CHANNEL-NAME") or text(ch, "SHORT-NAME") or ""
        return "B" if n.upper().endswith("B") else "A"

    def senders(self):
        """frame triggering id -> list of ECU names that transmit it"""
        out = {}
        for name, ecu in self.ecus.items():
            for op in descendants(ecu, "OUTPUT-PORT"):
                fid = ref(op, "FRAME-TRIGGERING-REF")
                if fid:
                    out.setdefault(fid, []).append(name)
        return out

    def controller(self, ecu_name):
        e = self.ecus.get(ecu_name)
        if e is None:
            raise SystemExit(f"vnfibex: ECU {ecu_name!r} not in the file (have: {', '.join(sorted(self.ecus))})")
        cs = descendants(e, "CONTROLLER")
        return cs[0] if cs else None

    # PDU / signal layout of a frame: list of (signal, lsb, big_endian) and update bits; pdus: (pdu name, bit offset, length)
    def layout(self, frame):
        sigs, upd, pdus = [], [], []

        def add_signal_instances(container, base_bit):
            for si in descendants(container, "SIGNAL-INSTANCE"):
                s = self.signals.get(ref(si, "SIGNAL-REF"))
                if s is None:
                    continue
                be = num(text(si, "IS-HIGH-LOW-BYTE-ORDER"), 0) == 1
                sigs.append((s, base_bit + num(text(si, "BIT-POSITION"), 0), be))
                ub = text(si, "SIGNAL-UPDATE-BIT-POSITION")
                if ub is not None:
                    upd.append(base_bit + num(ub))

        pis = descendants(frame, "PDU-INSTANCE")
        if pis:
            for pi in pis:
                pdu = self.byid.get(ref(pi, "PDU-REF"))
                if pdu is None:
                    continue
                off = num(text(pi, "BIT-POSITION"), 0)
                pdus.append((text(pdu, "SHORT-NAME", default=pdu.get("ID")), off, num(text(pdu, "BYTE-LENGTH"), 0)))
                ub = text(pi, "PDU-UPDATE-BIT-POSITION")
                if ub is not None:
                    upd.append(num(ub))
                add_signal_instances(pdu, off)
        else:
            add_signal_instances(frame, 0)
        return sigs, upd, pdus


def load_model(path):
    """Parse a FIBEX or AUTOSAR ARXML file into the shared model interface.

    The parser is chosen by the document root element: ``AUTOSAR`` -> vnarxml.Arxml,
    anything else (FIBEX) -> Fibex.  Both expose the same interface (clusters,
    channels, triggerings, layout, sig_by_name, ...), so callers are unaffected.
    """
    root = ET.parse(path).getroot()
    if local(root.tag) == "AUTOSAR":
        # lazy import: vnarxml imports this module.  Make the import work under
        # "python3 -I" (isolated mode, no cwd on sys.path) and when this file is
        # run as a copy: put this file's own directory at the front of sys.path.
        _here = os.path.dirname(os.path.realpath(__file__))
        if _here not in sys.path:
            sys.path.insert(0, _here)
        from vnarxml import Arxml
        return Arxml(path)
    return Fibex(path)


# -------------------------------------------------------------------------------------------- cluster configuration

# lab cluster (10 Mbit/s, 5 ms cycle, 60 static slots of 16 bytes) - defaults for anything the file leaves out
LAB_CFG = [0, 10000, 0, 0,
           8, 2, 5000, 2, 2, 0, 200, 60, 4920, 8, 3,
           4, 1, 0, 8, 3, 1000, 40, 0, 9,
           59, 55, 301, 180, 60,
           1, 0, 1, 2, 56, 1, 1, 0, 0, 1, 1, 190, 6, 6, 0, 31, 31, 200000, 0, 127, 601, 2, 0, 1, 33, 212, 401202, 601, 25,
           87, 1, 0, 0, 0,
           0] + [0] * 15
assert len(LAB_CFG) == 79

# XLfrClusterConfig index <- FIBEX element (cluster level)
CLUSTER_MAP = {4: "COLD-START-ATTEMPTS", 5: "LISTEN-NOISE", 6: "MACRO-PER-CYCLE",
               7: "MAX-WITHOUT-CLOCK-CORRECTION-FATAL", 8: "MAX-WITHOUT-CLOCK-CORRECTION-PASSIVE",
               9: "NETWORK-MANAGEMENT-VECTOR-LENGTH", 10: "NUMBER-OF-MINISLOTS", 11: "NUMBER-OF-STATIC-SLOTS",
               12: "OFFSET-CORRECTION-START", 13: "PAYLOAD-LENGTH-STATIC", 14: "SYNC-NODE-MAX",
               15: "ACTION-POINT-OFFSET", 16: "DYNAMIC-SLOT-IDLE-PHASE", 18: "MINISLOT",
               19: "MINISLOT-ACTION-POINT-OFFSET", 20: "N-I-T", 21: "STATIC-SLOT", 22: "SYMBOL-WINDOW",
               23: "T-S-S-TRANSMITTER", 24: "WAKE-UP-SYMBOL-RX-IDLE", 25: "WAKE-UP-SYMBOL-RX-LOW",
               26: "WAKE-UP-SYMBOL-RX-WINDOW", 27: "WAKE-UP-SYMBOL-TX-IDLE", 28: "WAKE-UP-SYMBOL-TX-LOW",
               58: "CAS-RX-LOW-MAX"}
# node (controller) level
NODE_MAP = {29: "ALLOW-HALT-DUE-TO-CLOCK", 30: "ALLOW-PASSIVE-TO-ACTIVE", 32: "CLUSTER-DRIFT-DAMPING",
            33: "DECODING-CORRECTION", 36: "EXTERN-OFFSET-CORRECTION", 37: "EXTERN-RATE-CORRECTION",
            40: "LATEST-TX", 41: "MACRO-INITIAL-OFFSET-A", 42: "MACRO-INITIAL-OFFSET-B",
            43: "MAX-DYNAMIC-PAYLOAD-LENGTH", 44: "MICRO-INITIAL-OFFSET-A", 45: "MICRO-INITIAL-OFFSET-B",
            46: "MICRO-PER-CYCLE", 47: "MICRO-PER-MACRO-NOM", 48: "OFFSET-CORRECTION-OUT",
            49: "RATE-CORRECTION-OUT", 50: "SAMPLES-PER-MICROTICK", 51: "SINGLE-SLOT-ENABLED",
            53: "WAKE-UP-PATTERN", 54: "ACCEPTED-STARTUP-RANGE", 55: "LISTEN-TIMEOUT", 56: "MAX-DRIFT"}


def first_value(e, name):
    for x in e.iter():
        if local(x.tag) == name and x.text and x.text.strip():
            return num(x.text)
    return None


def make_cfg(fx, ecu=None, warn=print):
    if not fx.clusters:
        raise SystemExit("vnfibex: no CLUSTER in the file")
    cl = fx.clusters[0]
    cfg = list(LAB_CFG)
    speed = num(text(cl, "SPEED"))
    if speed:
        cfg[1] = int(speed) // 1000
    for i, n in CLUSTER_MAP.items():
        v = first_value(cl, n)
        if v is not None:
            cfg[i] = int(round(v))
    notes = []
    ctrl = fx.controller(ecu) if ecu else None
    if ctrl is not None:
        for i, n in NODE_MAP.items():
            v = first_value(ctrl, n)
            if v is not None:
                cfg[i] = int(round(v))
        for i, n in ((34, "DELAY-COMPENSATION-A"), (35, "DELAY-COMPENSATION-B")):
            v = first_value(ctrl, n)
            if v is not None:
                cfg[i] = int(round(v))
        mt = first_value(ctrl, "MICROTICK")
        if mt is not None:
            cfg[57] = int(round(mt * 1000)) if mt < 1 else int(mt)   # FIBEX: microseconds
        wc = None
        for x in ctrl.iter():
            if local(x.tag) == "WAKE-UP-CHANNEL" and x.text:
                wc = x.text.strip().upper()
        if wc:
            cfg[52] = {"A": 1, "B": 2}.get(wc[-1:], cfg[52])
        key = first_value(ctrl, "KEY-SLOT-ID")
        usage = find(ctrl, "KEY-SLOT-USAGE")
        role = "normal"
        if usage is not None and len(usage):
            u = local(usage[0].tag)
            role = {"STARTUP-SYNC": "cold", "SYNC": "sync"}.get(u, "normal")
        notes.append(f"ECU {ecu}: key slot {key}, role {role} -> bridge options -M {role}" + (f" -K {key}" if key else ""))
    else:
        notes.append("no --ecu: node parameters are the lab defaults")
    ch = set()
    for cid in [r.get("ID-REF") for r in descendants(cl, "CHANNEL-REF")]:
        if cid in fx.channels:
            ch.add(fx.channel_letter(fx.channels[cid]))
    if ch:
        cfg[59] = (1 if "A" in ch else 0) | (2 if "B" in ch else 0)
        if "B" in ch:
            warn("vnfibex: the cluster uses channel B; the bridges run channel A only for now")
    cfg[31] = 1  # pChannels: channel A (bridges)
    # sanity: cycle length = static + dynamic + symbol window + NIT
    total = cfg[11] * cfg[21] + cfg[10] * cfg[18] + cfg[22] + cfg[20]
    if total != cfg[6]:
        warn(f"vnfibex: warning: static+dynamic+symbol window+NIT = {total} macroticks, gMacroPerCycle = {cfg[6]}")
    return cfg, notes


def cfg_text(cfg):
    groups = [4, 11, 9, 5, 29, 5, 16]
    out, i = [], 0
    for g in groups:
        out.append(" ".join(str(v) for v in cfg[i:i + g]))
        i += g
    return "\n".join(out) + "\n"


def cycle_seconds(cfg):
    return cfg[46] * cfg[57] * 1e-9 if cfg[46] and cfg[57] else 0.005

# -------------------------------------------------------------------------------------------- restbus

class TxFrame:
    def __init__(self, fx, trig, payload_len):
        self.slot, self.base, self.rep, self.name = trig["slot"], trig["base"], trig["rep"], trig["name"]
        self.length = min(trig["length"] or payload_len, payload_len)
        self.sigs, self.upd, self.pdus = fx.layout(trig["frame"])
        self.e2e = []        # (pdu offset bits, pdu bytes, config dict, state)
        self.fault = None    # [kind, remaining transmissions, argument] (fault injection, see FAULT)

    def periodic(self):
        return bool(self.e2e) or self.fault is not None

    def data(self, fault=None):
        b = bytearray(self.length)
        for s, lsb, be in self.sigs:
            put_bits(b, lsb, s.length, s.raw, be)
        for u in self.upd:
            put_bits(b, u, 1, 1, False)
        for off, n, c, st in self.e2e:
            self._protect(b, off // 8, n, c, st, fault)
        return bytes(b)

    @staticmethod
    def _protect(b, start, n, c, st, fault=None):
        pdu = b[start:start + n]
        prof = c.get("profile", "counter").upper()
        kind = fault[0] if fault else None
        if kind == "skip":
            mod = 15 if prof == "P01" else 16 if prof == "P02" else (c.get("max", (1 << c.get("bits", 4)) - 1) + 1)
            st["counter"] = (st["counter"] + fault[2]) % mod
        step = 0 if kind == "freeze" else 1
        crc_xor = 0xFF if kind == "crc" else 0
        if prof == "P01":
            cb, kb = c.get("crc_bit", 0) // 8, c.get("counter_bit", 8)
            put_bits(pdu, kb, 4, st["counter"], False)
            pdu[cb] = e2e_p01_crc(int(c["data_id"]), pdu, cb, c.get("data_id_mode", "both")) ^ crc_xor
            st["counter"] = (st["counter"] + step) % 15
        elif prof == "P02":
            put_bits(pdu, 8, 4, st["counter"], False)
            pdu[0] = e2e_p02_crc([int(x) for x in c["data_id_list"]], pdu, st["counter"]) ^ crc_xor
            st["counter"] = (st["counter"] + step) % 16
        else:  # alive counter only
            bits = c.get("bits", 4)
            put_bits(pdu, c.get("counter_bit", 0), bits, st["counter"], False)
            st["counter"] = (st["counter"] + step) % (c.get("max", (1 << bits) - 1) + 1)
        b[start:start + n] = pdu

    def cmd(self, mode="cyclic"):
        f = self.fault
        if f is not None:
            f[1] -= 1
            if f[1] <= 0 or f[0] == "skip":
                self.fault = None
            if f[0] == "null":
                return f"STOP slot={self.slot} base={self.base} rep={self.rep}"
        return f"TX slot={self.slot} base={self.base} rep={self.rep} data={self.data(f).hex().upper()} mode={mode}"

    def stop(self, how="remove"):
        return f"{'REMOVE' if how == 'remove' else 'STOP'} slot={self.slot} base={self.base} rep={self.rep}"


def restbus(fx, args):
    cfg, _ = make_cfg(fx, None, warn=lambda m: None)
    payload = cfg[13] * 2
    static_slots = cfg[11]
    cyc = cycle_seconds(cfg)
    ecus = [e.strip() for e in args.ecu.split(",") if e.strip()]
    for e in ecus:
        fx.controller(e)
    senders = fx.senders()
    frames = []
    for ch in fx.channels.values():
        if fx.channel_letter(ch) != "A":
            continue
        for t in fx.triggerings(ch):
            if not set(senders.get(t["id"], [])) & set(ecus):
                continue
            if t["slot"] > static_slots + cfg[10]:
                print(f"vnfibex: skip {t['name']} slot {t['slot']}: beyond the dynamic segment")
                continue
            if t["rep"] not in (1, 2, 4, 8, 16, 32, 64) or t["base"] >= t["rep"]:
                print(f"vnfibex: skip {t['name']}: base {t['base']} / repetition {t['rep']} invalid")
                continue
            dyn = t["slot"] > static_slots
            frames.append(TxFrame(fx, t, max(t["length"], 2) if dyn else payload))
    if not frames:
        raise SystemExit(f"vnfibex: ECUs {', '.join(ecus)} send no frames on channel A")
    if args.e2e:
        e2e = json.load(open(args.e2e))
        for f in frames:
            for pname, off, n in (f.pdus or [(f.name, 0, f.length)]):
                c = e2e.get(pname) or (e2e.get(f.name) if not f.pdus else None)
                if c:
                    f.e2e.append((off, n or f.length, c, {"counter": 0}))
    for kv in args.set or []:
        k, v = kv.split("=", 1)
        if k not in fx.sig_by_name:
            raise SystemExit(f"vnfibex: unknown signal {k}")
        fx.sig_by_name[k].set_phys(v)

    host, port = args.tx.split(":")
    tx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    dst = (host, int(port))
    ch, cp = args.ctl.split(":")
    ctl = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ctl.bind((ch, int(cp)))
    ctl.setblocking(False)
    ev = None
    if args.follow != "off":
        try:
            eh, ep = args.follow.split(":")
            ev = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            ev.bind((eh, int(ep)))
            ev.setblocking(False)
        except OSError as e:
            print(f"vnfibex: cannot listen on {args.follow} ({e}); counters run on a timer")
            ev = None

    def send(line):
        tx.sendto(line.encode(), dst)

    for f in frames:
        send(f.cmd())
        time.sleep(0.02)  # first send creates the buffer in the device
        print(f"vnfibex: {f.name:24s} slot {f.slot:3d} base {f.base} rep {f.rep:2d} len {f.length:3d}"
              f"{'  E2E/counter' if f.e2e else ''}")
    running = [True]

    def on_sig(*_):
        running[0] = False
    signal.signal(signal.SIGINT, on_sig)
    signal.signal(signal.SIGTERM, on_sig)
    dyn = [f for f in frames if f.e2e]
    nxt = {id(f): time.monotonic() + cyc * f.rep for f in frames}
    by_slot = {}
    for f in frames:
        by_slot.setdefault(f.slot, []).append(f)
    followed = 0
    print(f"vnfibex: restbus running ({len(frames)} frames, {len(dyn)} with counter/E2E, cycle {cyc * 1e3:.3f} ms); "
          f"control: udp {args.ctl}")
    while running[0]:
        while ev is not None:
            try:
                line = ev.recv(2000).decode(errors="replace")
            except BlockingIOError:
                break
            p = line.split()
            if len(p) < 6 or p[3] != "txack":
                continue
            try:
                slot, cycle = int(p[4][5:]), int(p[5][6:])
            except ValueError:
                continue
            for f in by_slot.get(slot, ()):
                if f.periodic() and cycle % f.rep == f.base:
                    send(f.cmd())
                    followed += 1
                    nxt[id(f)] = time.monotonic() + 2.5 * cyc * f.rep   # timer only as fallback
        now = time.monotonic()
        per = [f for f in frames if f.periodic()]
        for f in per:
            if now >= nxt[id(f)]:
                send(f.cmd())
                nxt[id(f)] += cyc * f.rep
                if now - nxt[id(f)] > 0.1:   # fell far behind (suspend, load): resynchronize
                    nxt[id(f)] = now + cyc * f.rep
        try:
            msg, src = ctl.recvfrom(1500)
            reply = handle_ctl(fx, frames, msg.decode(errors="replace").strip(), send)
            ctl.sendto((reply + "\n").encode(), src)
        except BlockingIOError:
            pass
        wake = min((nxt[id(f)] for f in per), default=now + 0.05)
        time.sleep(max(0.0, min(wake - time.monotonic(), 0.0005 if ev is not None else 0.005)))
    for f in frames:
        send(f.stop(args.on_exit))
        time.sleep(0.005)
    print("vnfibex: stopped, " + ("frames removed, slots free" if args.on_exit == "remove" else "frames switched to null frames"))


def handle_ctl(fx, frames, line, send):
    parts = line.split(None, 1)
    if not parts:
        return "ERR empty"
    cmd = parts[0].upper()
    if cmd == "LIST":
        return "; ".join(f"{s.name}={s.raw * s.factor + s.offset:g}" for f in frames for s, _, _ in f.sigs)
    if cmd in ("SET", "RAW") and len(parts) == 2 and "=" in parts[1]:
        k, v = parts[1].split("=", 1)
        s = fx.sig_by_name.get(k.strip())
        if s is None:
            return f"ERR unknown signal {k}"
        if cmd == "SET":
            s.set_phys(v)
        else:
            s.raw = int(v, 0)
        for f in frames:
            if any(x is s for x, _, _ in f.sigs) and not f.e2e:
                send(f.cmd())
        return f"OK {s.name} raw={s.raw}"
    if cmd == "FAULT" and len(parts) == 2:
        # FAULT <frame or PDU> null N | crc N | freeze N | skip K | off
        a = parts[1].split()
        tgt = [f for f in frames if f.name == a[0] or any(p[0] == a[0] for p in f.pdus)]
        if not tgt:
            return f"ERR unknown frame/PDU {a[0]}"
        kind = a[1].lower() if len(a) > 1 else ""
        n = int(a[2], 0) if len(a) > 2 else 1
        for f in tgt:
            if kind == "off":
                f.fault = None
                send(f.cmd())
            elif kind == "null":
                f.fault = ["null", n, 0]
            elif kind in ("crc", "freeze") and f.e2e:
                f.fault = [kind, n, 0]
            elif kind == "skip" and f.e2e:
                f.fault = ["skip", 1, n]
            else:
                return "ERR FAULT <frame|PDU> null N | crc N | freeze N | skip K | off (crc/freeze/skip need E2E or a counter)"
        return f"OK {a[0]} {kind} {n}"
    return "ERR commands: SET sig=phys | RAW sig=raw | LIST | FAULT frame|PDU null N|crc N|freeze N|skip K|off"

# -------------------------------------------------------------------------------------------- CLI

def info(fx):
    for cl in fx.clusters:
        print(f"cluster {text(cl, 'SHORT-NAME')}: {num(text(cl, 'SPEED'), 0)} bit/s, "
              f"{first_value(cl, 'NUMBER-OF-STATIC-SLOTS')} static slots x {first_value(cl, 'PAYLOAD-LENGTH-STATIC')} words, "
              f"cycle {first_value(cl, 'CYCLE')} us")
    senders = fx.senders()
    for name, e in sorted(fx.ecus.items()):
        c = fx.controller(name)
        key = first_value(c, "KEY-SLOT-ID") if c is not None else None
        print(f"ECU {name}: key slot {key}")
    for ch in fx.channels.values():
        letter = fx.channel_letter(ch)
        for t in sorted(fx.triggerings(ch), key=lambda t: (t["slot"], t["base"])):
            sigs, upd, pdus = fx.layout(t["frame"]) if t["frame"] is not None else ([], [], [])
            print(f"  {letter} slot {t['slot']:4d} base {t['base']:2d} rep {t['rep']:2d}  {t['name']:24s} "
                  f"{t['length']:3d} B  from {','.join(senders.get(t['id'], ['?']))}  "
                  f"{len(pdus)} PDU, {len(sigs)} signals")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("info"); a.add_argument("file")
    a = sub.add_parser("cfg"); a.add_argument("file"); a.add_argument("--ecu"); a.add_argument("-o", "--out")
    a = sub.add_parser("restbus"); a.add_argument("file"); a.add_argument("--ecu", required=True)
    a.add_argument("--tx", default="127.0.0.1:29611"); a.add_argument("--ctl", default="127.0.0.1:29612")
    a.add_argument("--follow", default="127.0.0.1:29601")
    a.add_argument("--on-exit", choices=("remove", "stop"), default="remove")
    a.add_argument("--e2e"); a.add_argument("--set", action="append")
    args = ap.parse_args(argv)
    fx = load_model(args.file)
    if args.cmd == "info":
        info(fx)
    elif args.cmd == "cfg":
        cfg, notes = make_cfg(fx, args.ecu, warn=lambda m: print(m, file=sys.stderr))
        for n in notes:
            print("vnfibex: " + n, file=sys.stderr)
        if args.out:
            with open(args.out, "w") as f:
                f.write(cfg_text(cfg))
        else:
            sys.stdout.write(cfg_text(cfg))
    else:
        restbus(fx, args)


if __name__ == "__main__":
    main()
