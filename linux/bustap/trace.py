"""Trace files: Vector ASC (CANoe / CANalyzer) and candump log, export and import; transmit list JSON.
Port of TraceFormats.swift / ASCImport / CandumpImport of the macOS app."""
from __future__ import annotations

import datetime as _dt
import json
import re

from .canio import Frame

# --- ASC -------------------------------------------------------------------------------------------

_DAYS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]


def asc_date(t: float) -> str:
    d = _dt.datetime.fromtimestamp(t)
    return f"{_DAYS[d.weekday()]} {_MONTHS[d.month - 1]} {d.day:02d} {d:%H:%M:%S}.{d.microsecond // 1000:03d} {d.year}"


def _event(t, msg):
    return f"{t: 9.6f} {msg}\n"


def render_asc(frames) -> str:
    """Frames of several channels, written in time order; ASC channels are 1-based (vcan0 = channel 1)."""
    srt = sorted(frames, key=lambda f: f.time)
    start = srt[0].time if srt else _dt.datetime.now().timestamp()
    date = asc_date(start)
    out = [f"date {date}\nbase hex  timestamps absolute\ninternal events logged\n",
           f"Begin Triggerblock {date}\n", _event(0, "Start of measurement")]
    for f in srt:
        t = max(0.0, f.time - start)
        ch = f.channel + 1
        if f.error:
            out.append(_event(t, f"{ch}  ErrorFrame"))
            continue
        cid = f"{f.id:X}" + ("x" if f.ext else "")
        d = "Tx" if f.tx else "Rx"
        if f.rtr:
            out.append(_event(t, f"{ch}  {cid:<15} {d:<4} r"))
            continue
        data = " ".join(f"{b:02X}" for b in f.data)
        out.append(_event(t, f"{ch}  {cid:<15} {d:<4} d {len(f.data):x} {data}".rstrip()))
    out.append("End TriggerBlock\n")
    return "".join(out)


def _parse_asc_date(s: str):
    s = " ".join(s.split())
    for fmt in ("%a %b %d %I:%M:%S.%f %p %Y", "%a %b %d %H:%M:%S.%f %Y", "%a %b %d %I:%M:%S %p %Y", "%a %b %d %H:%M:%S %Y"):
        try:
            return _dt.datetime.strptime(s, fmt).timestamp()
        except ValueError:
            pass
    return None


def parse_asc(text: str):
    """(frames, notes) or None when this is not an ASC file."""
    frames, notes = [], []
    base, relative, start, last, saw_header, trigger, skipped = 16, False, None, 0.0, False, False, 0
    for line in text.splitlines():
        t = line.strip()
        low = t.lower()
        if low.startswith("date "):
            if not trigger:
                start = _parse_asc_date(t[5:])
            saw_header = True
            continue
        if low.startswith("begin triggerblock"):
            d = _parse_asc_date(t[18:])
            if d is not None:
                start, trigger, last = d, True, 0.0
            continue
        if low.startswith("base "):
            k = low.split()
            if len(k) > 1:
                base = 10 if k[1] == "dec" else 16
            if "timestamps" in k and k.index("timestamps") + 1 < len(k):
                relative = k[k.index("timestamps") + 1] == "relative"
            saw_header = True
            continue
        if not t or t.startswith("//"):
            continue
        k = t.split()
        if len(k) < 3:
            continue
        try:
            ts = float(k[0])
        except ValueError:
            continue
        tm = last + ts if relative else ts
        last = tm
        absolute = (start or 0.0) + tm

        def ident(s):
            ext = s.lower().endswith("x")
            try:
                v = int(s[:-1] if ext else s, base)
            except ValueError:
                return None
            return v, ext or v > 0x7FF

        if k[1] == "CANFD":
            skipped += 1                     # CAN FD is not shown by this version
            continue
        try:
            ch = int(k[1])
        except ValueError:
            continue
        if k[2].lower() == "errorframe":
            frames.append(Frame(ch - 1, absolute, 0, False, b"", error=True))
            continue
        if len(k) < 5:
            continue
        idv = ident(k[2])
        if idv is None:
            continue
        direction = k[3].lower()
        if direction not in ("rx", "tx"):
            skipped += 1
            continue
        if k[4].lower() == "r":
            frames.append(Frame(ch - 1, absolute, idv[0], idv[1], b"", tx=direction == "tx", rtr=True))
            continue
        if k[4].lower() != "d" or len(k) < 6:
            continue
        try:
            n = min(int(k[5], base), 8)
            data = bytes(int(x, base) for x in k[6:6 + n])
        except ValueError:
            continue
        if len(data) != n:
            continue
        frames.append(Frame(ch - 1, absolute, idv[0], idv[1], data, tx=direction == "tx"))
    if skipped:
        notes.append(f"{skipped} lines skipped (CAN FD, TxRq …)")
    if start is None and frames:
        notes.append("ASC has no date line: times start at 1970")
    return (frames, notes) if saw_header or frames else None


# --- candump -L ------------------------------------------------------------------------------------

def render_candump(frames) -> str:
    out = []
    for f in frames:
        if f.error:
            continue
        cid = f"{f.id:08X}" if f.ext else f"{f.id:03X}"
        body = "R" if f.rtr else f.data.hex().upper()
        out.append(f"({f.time:.6f}) vcan{f.channel} {cid}#{body}\n")
    return "".join(out)


_CANDUMP = re.compile(r"^\((\d+\.\d+)\)\s+(\S+)\s+([0-9A-Fa-f]+)#(\S*)")


def parse_candump(text: str):
    frames, skipped = [], 0
    for line in text.splitlines():
        m = _CANDUMP.match(line.strip())
        if not m:
            continue
        ts, iface, cid_s, body = m.groups()
        ch = int(re.sub(r"\D", "", iface) or 0)
        cid = int(cid_s, 16)
        ext = len(cid_s) == 8
        if body.startswith("#"):                       # CAN FD
            skipped += 1
            continue
        if ext and cid & 0x20000000:
            frames.append(Frame(ch, float(ts), cid & 0x1FFFFFFF, False, b"", error=True))
            continue
        if body.upper().startswith("R"):
            frames.append(Frame(ch, float(ts), cid, ext, b"", rtr=True))
            continue
        try:
            data = bytes.fromhex(body)[:8]
        except ValueError:
            continue
        frames.append(Frame(ch, float(ts), cid, ext, data))
    notes = ["candump logs have no direction: all frames shown as Rx"]
    if skipped:
        notes.append(f"{skipped} CAN FD frames skipped")
    return (frames, notes) if frames else None


def load_trace(path: str):
    with open(path, "rb") as fh:
        text = fh.read().decode("utf-8", errors="replace")
    for parser, name in ((parse_asc, "Vector ASC"), (parse_candump, "candump log")):
        r = parser(text)
        if r and r[0]:
            return r[0], name, r[1]
    raise ValueError("Unknown trace format (supported: Vector ASC, candump log)")


# --- transmit list ---------------------------------------------------------------------------------

def tx_list_json(rows) -> str:
    return json.dumps({"format": "bustap-tx-list", "version": 1, "rows": rows}, indent=2)


def parse_tx_list(text: str):
    d = json.loads(text)
    rows = d.get("rows", []) if isinstance(d, dict) else d
    out = []
    for r in rows:
        if not isinstance(r, dict):
            continue
        out.append({
            "cyclic": False,
            "channel": int(r.get("channel", 0)),
            "intervalMs": int(r.get("intervalMs", 100)),
            "canID": str(r.get("canID", "100")),
            "ext": bool(r.get("ext", False)),
            "data": str(r.get("data", "")),
            "name": str(r.get("name", "")),
        })
    return out
