#!/usr/bin/env python3
"""AUTOSAR 4.x ARXML (SystemDescription / ECU extract) import for vnfibex.

``Arxml`` exposes exactly the interface vnfibex.py uses from ``Fibex`` -- clusters,
channels, triggerings(), channel_letter(), senders(), controller(), layout(),
sig_by_name -- so the ``info``, ``cfg`` and ``restbus`` commands accept an ARXML
file with no further changes (vnfibex.load_model picks the parser by root element).

How it works
------------
The ARXML is parsed by *local* element name (namespace-agnostic, exactly like
vnfibex does for FIBEX).  Cross references are resolved by the path written in the
``*-REF`` element text (``/Package/Sub/ShortName``); a path index is built while
walking the tree.  The parsed system is then normalised into a FIBEX-shaped element
tree which is handed to the shared ``Fibex._load`` loader, so cfg / payload
generation runs through the very same code as the FIBEX path and is bit-identical.

ASSUMPTIONS (AUTOSAR details that are not unambiguous offline; also in the report)
---------------------------------------------------------------------------------
A1  References use the ARXML path form ``/Package/Sub/ShortName``.
A2  Signal bit layout.  AUTOSAR ``START-POSITION`` is read as the bit index of the
    signal's least significant bit for LEAST-SIGNIFICANT-FIRST packing and as the
    bit index of the most significant bit for MOST-SIGNIFICANT-FIRST packing.
    FIBEX ``BIT-POSITION`` is always the least significant bit, hence
        FIBEX bit position = START-POSITION                 (LSB-first)
        FIBEX bit position = START-POSITION - length + 1    (MSB-first)
    and PACKING-BYTE-ORDER maps to FIBEX IS-HIGH-LOW-BYTE-ORDER as
    MOST-SIGNIFICANT-FIRST -> true, LEAST-SIGNIFICANT-FIRST -> false.
A3  I-SIGNAL ``INIT-VALUE`` is the coded (raw) value, matching FIBEX DEFAULT-VALUE.
A4  The PDU update-indication bit position is copied unchanged to FIBEX
    PDU-UPDATE-BIT-POSITION (frame-absolute).  In the lab example the PDU sits at
    frame bit 0, so the position is unambiguous.
A5  All frame triggerings belong to the single FlexRay physical channel (the lab
    example has one channel).  With several channels a channel reference would be
    required and is not modelled here.
A6  Sender linkage: an ECU-INSTANCE frame port (FRAME-PORT) whose
    COMMUNICATION-DIRECTION is OUT references the FLEXRAY-FRAME-TRIGGERING it
    transmits (any ``*-REF`` inside the port that resolves to a frame triggering).
A7  A signal carried directly in a FIBEX frame (no PDU) is represented in ARXML by
    an I-SIGNAL-I-PDU that carries it; the byte layout is preserved.
A8  Frame triggerings scheduled by CYCLE-COUNTER (instead of BASE-CYCLE /
    CYCLE-REPETITION) are read as base=0, rep=1; that scheduling form is not
    exercised by the lab example.
"""
import xml.etree.ElementTree as ET

try:
    from vnfibex import Fibex, kids, kid, local, text, num, descendants
except ModuleNotFoundError:   # vnfibex installed as a script without .py (/usr/local/bin/vnfibex): use the running one
    import sys as _sys
    _m = _sys.modules["__main__"]
    Fibex, kids, kid, local, text, num, descendants = (_m.Fibex, _m.kids, _m.kid, _m.local, _m.text, _m.num, _m.descendants)


def _fmt(x):
    """Compact numeric text for synthesised FIBEX elements (0.1, -40, 0.25 ...)."""
    return "%g" % x


class Arxml(Fibex):
    """AUTOSAR ARXML model, normalised into the FIBEX-shaped tree vnfibex consumes."""

    # ARXML cluster element -> FIBEX cluster element (only the differing names)
    _CLUSTER_RENAME = {"BAUDRATE": "SPEED", "STATIC-SLOT-DURATION": "STATIC-SLOT"}

    def __init__(self, path):
        root = ET.parse(path).getroot()
        self._index(root)                  # path index + synthetic ids
        self._load(self._to_fibex(root))   # shared FIBEX loader (inherited)

    # ------------------------------------------------------------------ indexing
    def _index(self, root):
        self._path = {}        # "/Pkg/Sub/Name" -> ARXML element
        self._sid = {}         # ARXML element -> synthetic FIBEX id
        self._n = 0

        def walk(e, prefix):
            tag = local(e.tag)
            sn = kid(e, "SHORT-NAME")
            name = sn.text.strip() if (sn is not None and sn.text) else None
            if tag in ("AR-PACKAGE", "AR-SUB-CLUSTER"):
                child_prefix = (prefix + "/" + name) if name else prefix
            else:
                child_prefix = prefix
            own = (child_prefix + "/" + name) if name else None
            if own:
                self._path[own] = e
            self._n += 1
            self._sid[e] = "ax%d" % self._n
            for c in e:
                walk(c, child_prefix)

        walk(root, "")

    def _fresh_sid(self):
        self._n += 1
        return "ax%d" % self._n

    def _resolve(self, ref_text):
        """Resolve an ARXML path reference to an element (None if unknown)."""
        if not ref_text:
            return None
        p = ref_text.strip()
        if not p:
            return None
        if not p.startswith("/"):
            p = "/" + p
        e = self._path.get(p)
        if e is not None:
            return e
        # fallback: unique match on the last path segment (SHORT-NAME)
        last = p.rsplit("/", 1)[-1]
        hits = [el for pa, el in self._path.items() if pa.rsplit("/", 1)[-1] == last]
        return hits[0] if len(hits) == 1 else None

    @staticmethod
    def _reftext(e, name):
        r = kid(e, name) if e is not None else None
        return r.text.strip() if (r is not None and r.text) else None

    @staticmethod
    def _truthy(e):
        t = (e.text or "").strip().lower()
        return t not in ("false", "0", "no", "off")

    @staticmethod
    def _mappings(container, ref_name):
        """All descendant elements that carry a direct child <ref_name> (mapping entries)."""
        out = []
        for m in container.iter():
            if m is container:
                continue
            if kid(m, ref_name) is not None:
                out.append(m)
        return out

    @staticmethod
    def _is_msb(byte_order):
        b = (byte_order or "").upper()
        return b.startswith("MOST") or b.startswith("MSB")

    # ------------------------------------------------------------------ ARXML -> FIBEX
    def _to_fibex(self, root):
        top = ET.Element("FIBEX")
        els = ET.SubElement(top, "ELEMENTS")
        codings = ET.SubElement(top, "PROCESSING-INTERNAL")

        ar_channels = descendants(root, "FLEXRAY-PHYSICAL-CHANNEL")
        ar_triggerings = descendants(root, "FLEXRAY-FRAME-TRIGGERING")
        ar_clusters = descendants(root, "FLEXRAY-CLUSTER")
        ar_frames = descendants(root, "FLEXRAY-FRAME")
        ar_pdus = descendants(root, "I-SIGNAL-I-PDU")
        ar_signals = descendants(root, "I-SIGNAL")
        ar_ecus = descendants(root, "ECU-INSTANCE")

        # --- channels first; triggerings are attached to the (single) channel ---
        fibex_channels = []
        for ch in ar_channels:
            fch = ET.SubElement(els, "CHANNEL")
            fch.set("ID", self._sid[ch])
            ET.SubElement(fch, "SHORT-NAME").text = text(ch, "SHORT-NAME") or "Channel"
            ET.SubElement(fch, "FLEXRAY-CHANNEL-NAME").text = \
                self._reftext(ch, "CHANNEL-NAME") or text(ch, "SHORT-NAME") or "A"
            fibex_channels.append(fch)
        target_ch = fibex_channels[0] if fibex_channels else None

        # --- frame triggerings (placed inside the channel) ---
        for tg in ar_triggerings:
            frame_el = self._resolve(self._reftext(tg, "FRAME-REF"))
            if frame_el is None or target_ch is None:
                continue
            ft = ET.SubElement(target_ch, "FRAME-TRIGGERING")
            ft.set("ID", self._sid[tg])
            slot_e = descendants(tg, "SLOT-ID")
            base_e = descendants(tg, "BASE-CYCLE")
            rep_e = descendants(tg, "CYCLE-REPETITION")
            slot = num(slot_e[0].text, 0) if slot_e else 0
            base = num(base_e[0].text, 0) if base_e else 0
            rep = num(rep_e[0].text, 1) if rep_e else 1
            timings = ET.SubElement(ft, "TIMINGS")
            ast = ET.SubElement(timings, "ABSOLUTELY-SCHEDULED-TIMING")
            ET.SubElement(ast, "SLOT-ID").text = str(slot)
            ET.SubElement(ast, "BASE-CYCLE").text = str(base)
            ET.SubElement(ast, "CYCLE-REPETITION").text = str(rep)
            ET.SubElement(ft, "FRAME-REF").set("ID-REF", self._sid[frame_el])

        # --- clusters ---
        for cl in ar_clusters:
            fcl = ET.SubElement(els, "CLUSTER")
            fcl.set("ID", self._sid[cl])
            ET.SubElement(fcl, "SHORT-NAME").text = text(cl, "SHORT-NAME") or "Cluster"
            macro = None
            for c in cl:
                nm = local(c.tag)
                if nm == "SHORT-NAME":
                    continue
                if c.text and c.text.strip():
                    mapped = self._CLUSTER_RENAME.get(nm, nm)
                    ET.SubElement(fcl, mapped).text = c.text.strip()
                    if nm == "MACRO-PER-CYCLE":
                        macro = c.text.strip()
            # info() reports the cycle from CYCLE; mirror MACRO-PER-CYCLE (macro tick = 1 us)
            if macro is not None:
                ET.SubElement(fcl, "CYCLE").text = macro
            if target_ch is not None:
                refs = ET.SubElement(fcl, "CHANNEL-REFS")
                ET.SubElement(refs, "CHANNEL-REF").set("ID-REF", target_ch.get("ID"))

        # --- frames (PDU-to-frame mappings -> FIBEX PDU-INSTANCE) ---
        for fr in ar_frames:
            ffr = ET.SubElement(els, "FRAME")
            ffr.set("ID", self._sid[fr])
            ET.SubElement(ffr, "SHORT-NAME").text = text(fr, "SHORT-NAME") or "Frame"
            ET.SubElement(ffr, "BYTE-LENGTH").text = str(int(num(text(fr, "FRAME-LENGTH"), 0)))
            for m in self._mappings(fr, "PDU-REF"):
                pdu_el = self._resolve(self._reftext(m, "PDU-REF"))
                if pdu_el is None:
                    continue
                pi = ET.SubElement(ffr, "PDU-INSTANCE")
                ET.SubElement(pi, "PDU-REF").set("ID-REF", self._sid[pdu_el])
                ET.SubElement(pi, "BIT-POSITION").text = str(int(num(text(m, "START-POSITION"), 0)))
                ET.SubElement(pi, "IS-HIGH-LOW-BYTE-ORDER").text = \
                    "true" if self._is_msb(text(m, "PACKING-BYTE-ORDER")) else "false"
                ub = descendants(pdu_el, "UPDATE-INDICATION-BIT-POSITION")
                if ub:
                    ET.SubElement(pi, "PDU-UPDATE-BIT-POSITION").text = str(int(num(ub[0].text, 0)))

        # --- PDUs (I-SIGNAL-TO-PDU mappings -> FIBEX SIGNAL-INSTANCE, with A2 bit conversion) ---
        for pdu in ar_pdus:
            fpdu = ET.SubElement(els, "PDU")
            fpdu.set("ID", self._sid[pdu])
            ET.SubElement(fpdu, "SHORT-NAME").text = text(pdu, "SHORT-NAME") or "PDU"
            ET.SubElement(fpdu, "BYTE-LENGTH").text = str(int(num(text(pdu, "LENGTH"), 0)))
            for m in self._mappings(pdu, "I-SIGNAL-REF"):
                sig_el = self._resolve(self._reftext(m, "I-SIGNAL-REF"))
                if sig_el is None:
                    continue
                be = self._is_msb(text(m, "PACKING-BYTE-ORDER"))
                sp = int(num(text(m, "START-POSITION"), 0))
                sig_len = self._signal_length(sig_el)
                fibex_bit = (sp - sig_len + 1) if be else sp      # assumption A2
                si = ET.SubElement(fpdu, "SIGNAL-INSTANCE")
                ET.SubElement(si, "SIGNAL-REF").set("ID-REF", self._sid[sig_el])
                ET.SubElement(si, "BIT-POSITION").text = str(fibex_bit)
                ET.SubElement(si, "IS-HIGH-LOW-BYTE-ORDER").text = "true" if be else "false"

        # --- signals (+ a synthesised CODING carrying length and LINEAR factor/offset) ---
        for sig in ar_signals:
            fsig = ET.SubElement(els, "SIGNAL")
            fsig.set("ID", self._sid[sig])
            name = text(sig, "SHORT-NAME") or "Signal"
            ET.SubElement(fsig, "SHORT-NAME").text = name
            init = text(sig, "INIT-VALUE")
            if init is not None:
                ET.SubElement(fsig, "DEFAULT-VALUE").text = init
            length = self._signal_length(sig)
            factor, offset = self._linear_compu(sig)
            cod = ET.SubElement(codings, "CODING")
            cod.set("ID", self._fresh_sid())
            ET.SubElement(cod, "SHORT-NAME").text = name + "_coding"
            ct = ET.SubElement(cod, "CODED-TYPE")
            ET.SubElement(ct, "BIT-LENGTH").text = str(length)
            cm = ET.SubElement(ET.SubElement(cod, "COMPU-METHODS"), "COMPU-METHOD")
            ET.SubElement(cm, "SHORT-NAME").text = name + "_lin"
            ET.SubElement(cm, "CATEGORY").text = "LINEAR"
            scale = ET.SubElement(ET.SubElement(ET.SubElement(cm, "COMPU-INTERNAL-TO-PHYS"),
                                             "COMPU-SCALES"), "COMPU-SCALE")
            crc = ET.SubElement(scale, "COMPU-RATIONAL-COEFFS")
            numerator = ET.SubElement(crc, "COMPU-NUMERATOR")
            ET.SubElement(numerator, "V").text = _fmt(offset)
            ET.SubElement(numerator, "V").text = _fmt(factor)
            ET.SubElement(ET.SubElement(crc, "COMPU-DENOMINATOR"), "V").text = "1"
            ET.SubElement(fsig, "CODING-REF").set("ID-REF", cod.get("ID"))

        # --- ECUs (controller + sender frame ports) ---
        for ecu in ar_ecus:
            fecu = ET.SubElement(els, "ECU")
            fecu.set("ID", self._sid[ecu])
            ET.SubElement(fecu, "SHORT-NAME").text = text(ecu, "SHORT-NAME") or "ECU"
            for ctrl in descendants(ecu, "FLEXRAY-COMMUNICATION-CONTROLLER"):
                self._emit_controller(fecu, ctrl)
            for port in descendants(ecu, "FRAME-PORT"):
                d = (text(port, "COMMUNICATION-DIRECTION") or "").upper()
                if ("OUT" in d) or (not d):
                    trig = self._find_trig(port)
                    if trig is not None:
                        op = ET.SubElement(fecu, "OUTPUT-PORT")
                        ET.SubElement(op, "FRAME-TRIGGERING-REF").set("ID-REF", self._sid[trig])
        return top

    # ------------------------------------------------------------------ helpers
    def _signal_length(self, sig_el):
        v = text(sig_el, "LENGTH")
        if v is None:
            v = text(sig_el, "BIT-LENGTH")
        return int(num(v, 8))

    def _linear_compu(self, sig_el):
        """(factor, offset) from the signal's LINEAR CompuMethod, else (1.0, 0.0)."""
        ss = self._resolve(self._reftext(sig_el, "SYSTEM-SIGNAL-REF"))
        cm = None
        for container in (ss, sig_el):
            if container is None:
                continue
            cm = self._resolve(self._reftext(container, "COMPU-METHOD-REF"))
            if cm is None:
                cms = descendants(container, "COMPU-METHOD")
                cm = cms[0] if cms else None
            if cm is not None:
                break
        if cm is None:
            return 1.0, 0.0
        if (text(cm, "CATEGORY") or "").upper() not in ("LINEAR", "SCALE-LINEAR"):
            return 1.0, 0.0
        num_e = descendants(cm, "COMPU-NUMERATOR")
        den_e = descendants(cm, "COMPU-DENOMINATOR")
        if not num_e:
            return 1.0, 0.0
        vs = [float(v.text) for v in kids(num_e[0], "V")]
        ds = [float(v.text) for v in kids(den_e[0], "V")] if den_e else [1.0]
        if len(vs) >= 2 and ds[0]:
            return vs[1] / ds[0], vs[0] / ds[0]
        return 1.0, 0.0

    def _emit_controller(self, parent, ctrl_el):
        fctrl = ET.SubElement(parent, "CONTROLLER")
        usage = None
        for c in ctrl_el:
            nm = local(c.tag)
            if nm == "SHORT-NAME":
                continue
            if nm == "KEY-SLOT-USED-FOR-START-UP":
                if usage is None and self._truthy(c):
                    usage = "STARTUP-SYNC"
                continue
            if nm == "KEY-SLOT-USED-FOR-SYNC":
                if usage is None and self._truthy(c):
                    usage = "SYNC"
                continue
            if c.text and c.text.strip():
                ET.SubElement(fctrl, nm).text = c.text.strip()
        u = ET.SubElement(fctrl, "KEY-SLOT-USAGE")
        ET.SubElement(u, usage or "NONE").text = "1"
        return fctrl

    def _find_trig(self, port):
        """First *-REF inside a frame port that resolves to a FLEXRAY-FRAME-TRIGGERING."""
        for r in port.iter():
            if r is port:
                continue
            if local(r.tag).endswith("-REF") and r.text and r.text.strip():
                t = self._resolve(r.text.strip())
                if t is not None and local(t.tag) == "FLEXRAY-FRAME-TRIGGERING":
                    return t
        return None