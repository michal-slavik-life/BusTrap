"""Vector CAN database (.dbc): messages, signals (Intel / Motorola, signed, float), simple multiplexing,
value tables (VAL_), units and comments. Port of mac/BusTap/Sources/BusTap/DBC.swift."""
from __future__ import annotations

import itertools
import os
import struct
from dataclasses import dataclass, field

MUX_NONE, MUX_SELECTOR = None, "M"


@dataclass
class Signal:
    name: str
    start: int
    length: int
    intel: bool
    signed: bool
    factor: float = 1.0
    offset: float = 0.0
    min: float = 0.0
    max: float = 0.0
    unit: str = ""
    mux: object = None          # None, "M" (multiplexor) or int (muxed value)
    value_type: int = 0         # SIG_VALTYPE_: 0 integer, 1 float32, 2 float64
    values: dict = field(default_factory=dict)
    comment: str = ""

    def raw(self, d: bytes):
        """Raw bits from the payload, None when the frame is too short."""
        if not 0 < self.length <= 64:
            return None
        v = 0
        if self.intel:
            if (self.start + self.length - 1) // 8 >= len(d):
                return None
            for i in range(self.length):
                bit = self.start + i
                v |= ((d[bit // 8] >> (bit % 8)) & 1) << i
        else:
            bit = self.start                 # Motorola: start = MSB, sawtooth bit numbering
            for _ in range(self.length):
                if bit < 0 or bit // 8 >= len(d):
                    return None
                v = (v << 1) | ((d[bit // 8] >> (bit % 8)) & 1)
                bit = bit + 15 if bit % 8 == 0 else bit - 1
        return v

    def integer(self, r: int) -> int:
        if self.signed and self.length < 64 and r & (1 << (self.length - 1)):
            return r - (1 << self.length)
        if self.signed and self.length == 64 and r & (1 << 63):
            return r - (1 << 64)
        return r

    def physical(self, r: int) -> float:
        if self.value_type == 1:
            return struct.unpack("<f", struct.pack("<I", r & 0xFFFFFFFF))[0] * self.factor + self.offset
        if self.value_type == 2:
            return struct.unpack("<d", struct.pack("<Q", r))[0] * self.factor + self.offset
        return self.integer(r) * self.factor + self.offset

    def text(self, r: int) -> str:
        if self.value_type == 0 and self.integer(r) in self.values:
            return self.values[self.integer(r)]
        p = self.physical(r)
        if p == round(p) and abs(p) < 1e15:
            s = str(int(p))
        else:
            s = f"{p:.6f}".rstrip("0").rstrip(".")
        return s + (" " + self.unit if self.unit else "")


@dataclass
class Message:
    id: int
    ext: bool
    name: str
    dlc: int
    sender: str
    signals: list = field(default_factory=list)
    comment: str = ""

    @property
    def key(self) -> int:
        return self.id | 0x80000000 if self.ext else self.id

    def decode(self, data: bytes):
        """[(signal, raw)] present in this frame (muxed signals only when the multiplexor matches)."""
        sel = next((s for s in self.signals if s.mux == "M"), None)
        mux_value = sel.raw(data) if sel else None
        out = []
        for s in self.signals:
            if isinstance(s.mux, int) and s.mux != mux_value:
                continue
            r = s.raw(data)
            if r is not None:
                out.append((s, r))
        return out


@dataclass
class DBCFile:
    file_name: str
    path: str = ""
    messages: dict = field(default_factory=dict)   # key (bit 31 = extended) -> Message
    nodes: list = field(default_factory=list)

    def message(self, can_id: int, ext: bool):
        return self.messages.get(can_id | 0x80000000 if ext else can_id) or \
            self.messages.get(can_id if ext else can_id | 0x80000000)


PUNCT = set("|@()[],:;")


def tokenize(s: str):
    """Tokens: ('w', word), ('s', string), ('p', punct)."""
    out, i, n = [], 0, len(s)
    while i < n:
        ch = s[i]
        if ch.isspace():
            i += 1
        elif ch == '"':
            i += 1
            t = []
            while i < n and s[i] != '"':
                if s[i] == "\\" and i + 1 < n:
                    i += 1
                t.append(s[i])
                i += 1
            i += 1
            out.append(("s", "".join(t)))
        elif ch in PUNCT:
            out.append(("p", ch))
            i += 1
        else:
            j = i
            while j < n and not s[j].isspace() and s[j] not in PUNCT and s[j] != '"':
                j += 1
            out.append(("w", s[i:j]))
            i = j
    return out


def _num(t, k):
    if k < len(t) and t[k][0] == "w":
        try:
            return float(t[k][1])
        except ValueError:
            return None
    return None


def _word(t, k):
    return t[k][1] if k < len(t) and t[k][0] == "w" else None


def _is(t, k, kind, v):
    return k < len(t) and t[k] == (kind, v)


SKIP = {"VERSION", "NS_", "BS_", "VAL_TABLE_", "BA_DEF_", "BA_", "BA_DEF_DEF_", "BA_DEF_REL_", "BA_DEF_DEF_REL_",
        "BA_REL_", "BO_TX_BU_", "SG_MUL_VAL_", "EV_", "ENVVAR_DATA_", "SIG_GROUP_", "SGTYPE_", "SIG_TYPE_REF_"}


def parse(text: str, file_name: str = "") -> DBCFile:
    t = tokenize(text)
    f = DBCFile(file_name)
    i = 0
    current = None
    key_of = {}

    def skip_statement():
        nonlocal i
        while i < len(t) and t[i] != ("p", ";"):
            i += 1
        i += 1

    while i < len(t):
        if t[i][0] != "w":
            i += 1
            continue
        w = t[i][1]
        if w == "BU_":
            i += 1
            if _is(t, i, "p", ":"):
                i += 1
            while (n := _word(t, i)) is not None and not n.endswith("_") and n not in ("BO_", "VAL_TABLE_"):
                f.nodes.append(n)
                i += 1
        elif w == "BO_":
            raw = _num(t, i + 1)
            name = _word(t, i + 2)
            if raw is None or name is None or not _is(t, i + 3, "p", ":"):
                i += 1
                continue
            raw = int(raw) & 0xFFFFFFFF
            m = Message(raw & 0x1FFFFFFF, bool(raw & 0x80000000), name, int(_num(t, i + 4) or 8), _word(t, i + 5) or "")
            f.messages[m.key] = m
            key_of[raw] = m.key
            current = m.key
            i += 6
        elif w == "SG_" and current is not None:
            name = _word(t, i + 1)
            if name is None:
                i += 1
                continue
            k = i + 2
            mux = None
            m = _word(t, k)
            if m is not None:
                if m == "M":
                    mux = "M"
                elif m.startswith("m"):
                    digits = "".join(itertools.takewhile(str.isdigit, m[1:]))
                    if digits:
                        mux = int(digits)
                k += 1
            start, ln, order = _num(t, k + 1), _num(t, k + 3), _word(t, k + 5)
            if not (_is(t, k, "p", ":") and start is not None and _is(t, k + 2, "p", "|") and ln is not None
                    and _is(t, k + 4, "p", "@") and order):
                i += 1
                continue
            k += 6
            factor, offset, mn, mx, unit = 1.0, 0.0, 0.0, 0.0, ""
            if _is(t, k, "p", "("):
                factor = _num(t, k + 1) or 1.0
                offset = _num(t, k + 3) or 0.0
                k += 5
            if _is(t, k, "p", "["):
                mn = _num(t, k + 1) or 0.0
                mx = _num(t, k + 3) or 0.0
                k += 5
            if k < len(t) and t[k][0] == "s":
                unit = t[k][1]
                k += 1
            while (r := _word(t, k)) is not None and r not in ("SG_", "BO_") and (not r.endswith("_") or r == "Vector__XXX"):
                k += 1
                if _is(t, k, "p", ","):
                    k += 1
            f.messages[current].signals.append(Signal(name, int(start), int(ln), order.startswith("1"), order.endswith("-"),
                                                      factor, offset, mn, mx, unit, mux))
            i = k
        elif w == "VAL_":
            raw, sig = _num(t, i + 1), _word(t, i + 2)
            if raw is None or sig is None:
                skip_statement()
                continue
            k = i + 3
            vals = {}
            while k + 1 < len(t) and (v := _num(t, k)) is not None and t[k + 1][0] == "s":
                vals[int(v)] = t[k + 1][1]
                k += 2
            key = key_of.get(int(raw) & 0xFFFFFFFF)
            if key is not None:
                for s in f.messages[key].signals:
                    if s.name == sig:
                        s.values = vals
            i = k
            skip_statement()
        elif w == "CM_":
            if _word(t, i + 1) == "BO_" and (raw := _num(t, i + 2)) is not None and i + 3 < len(t) and t[i + 3][0] == "s":
                key = key_of.get(int(raw) & 0xFFFFFFFF)
                if key is not None:
                    f.messages[key].comment = t[i + 3][1]
            elif _word(t, i + 1) == "SG_" and (raw := _num(t, i + 2)) is not None and (sig := _word(t, i + 3)) \
                    and i + 4 < len(t) and t[i + 4][0] == "s":
                key = key_of.get(int(raw) & 0xFFFFFFFF)
                if key is not None:
                    for s in f.messages[key].signals:
                        if s.name == sig:
                            s.comment = t[i + 4][1]
            skip_statement()
        elif w == "SIG_VALTYPE_":
            raw, sig = _num(t, i + 1), _word(t, i + 2)
            key = key_of.get(int(raw) & 0xFFFFFFFF) if raw is not None else None
            if key is not None and sig:
                k = i + 3
                if _is(t, k, "p", ":"):
                    k += 1
                v = _num(t, k)
                if v is not None:
                    for s in f.messages[key].signals:
                        if s.name == sig:
                            s.value_type = int(v)
            skip_statement()
        elif w in SKIP:
            if w == "VERSION":
                i += 2
                continue
            if w in ("NS_", "BS_"):
                i += 1
                if _is(t, i, "p", ":"):
                    i += 1
                while (n := _word(t, i)) is not None and n not in ("BS_", "BU_") and (w == "NS_" or n.isdigit()):
                    i += 1
                if w == "BS_":
                    while i < len(t) and t[i] != ("w", "BU_"):
                        i += 1
                continue
            current = None
            skip_statement()
        else:
            i += 1
    return f


def load(path: str) -> DBCFile:
    with open(path, "rb") as fh:
        data = fh.read()
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        text = data.decode("cp1252", errors="replace")
    f = parse(text.replace("\r\n", "\n"), os.path.basename(path))
    f.path = path
    return f
