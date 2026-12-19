"""State and settings of the bridge daemons in this machine:
vn1640d (Vector VN1640A CH1..CH4 -> vcan0..3) and pcand (PEAK PCAN-USB -> vcan4).
Bitrates cannot change at runtime: applying rewrites /etc/default/<daemon> and restarts the service."""
from __future__ import annotations

import json
import re
import shlex
import subprocess
from dataclasses import dataclass, field

BITRATES = [10_000, 20_000, 50_000, 100_000, 125_000, 250_000, 500_000, 800_000, 1_000_000]
VECTOR_CHANNELS = 4
PEAK_CHANNEL = 4
VN7610_CHANNEL = 5        # VN7610 CAN (vn7610d -> vcan5)
VN5620_CHANNEL = 6        # VN5620 CAN (vn5620d -> vcan6)
VN7600_CHANNELS = (7, 8, 9)   # VN7600 CAN1..CAN3 (vn7600d -> vcan7..9)
CHANNEL_COUNT = 10
# One-channel Vector bridges BusTap only reads and never restarts (a restart needs the device replugged):
# channel -> (name, systemd unit, /etc/default file, args variable, /run/vector map file)
READ_ONLY = {
    VN7610_CHANNEL: ("VN7610", "vn7610d", "/etc/default/vn7610d", "VN7610D_ARGS", "/run/vector/vn7610-vcan5.json"),
    VN5620_CHANNEL: ("VN5620", "vn5620d", "/etc/default/vn5620d", "VN5620D_ARGS", "/run/vector/vn5620-vcan6.json"),
    **{ch: (f"VN7600 CAN{i + 1}", "vn7600d", "/etc/default/vn7600d", "VN7600D_ARGS", "/run/vector/vn7600-vcan7.json")
       for i, ch in enumerate(VN7600_CHANNELS)},
}


def channel_name(ch: int) -> str:
    if ch == PEAK_CHANNEL:
        return "PEAK"
    if ch in READ_ONLY:
        return READ_ONLY[ch][0]
    return f"CH{ch + 1}"


def label(bps: int) -> str:
    if bps >= 1_000_000 and bps % 1_000_000 == 0:
        return f"{bps // 1_000_000}M"
    return f"{bps // 1000}k" if bps % 1000 == 0 else str(bps)


@dataclass
class Setting:
    bitrate: int = 500_000
    listen_only: bool = False


@dataclass
class State:
    vn_active: bool = False
    vn_args: str = ""
    peak_active: bool = False
    peak_args: str = ""
    ro_active: dict = field(default_factory=dict)   # READ_ONLY channel -> service active
    ro_args: dict = field(default_factory=dict)     # READ_ONLY channel -> args from /etc/default
    running: dict = field(default_factory=dict)      # channel -> Setting, from /run/vector/*.json
    states: dict = field(default_factory=dict)       # channel -> "active", "not_detected" …
    devices: list = field(default_factory=list)      # attached Vector / PEAK USB devices (text)

    def configured(self) -> dict:
        c = parse_vn_args(self.vn_args)
        c[PEAK_CHANNEL] = parse_peak_args(self.peak_args)
        for ch in READ_ONLY:
            c[ch] = parse_peak_args(self.ro_args.get(ch, ""))
        return c

    def bridged(self, ch: int) -> bool:
        """Frames written to this vcan reach a real bus."""
        alive = self.peak_active if ch == PEAK_CHANNEL else self.ro_active.get(ch, False) if ch in READ_ONLY else self.vn_active
        return alive and self.states.get(ch, "active") == "active" and ch in self.running


def parse_vn_args(s: str) -> dict:
    t = s.split()
    default, per, listen = 500_000, {}, set()
    i = 0
    while i < len(t):
        a, v = t[i], t[i + 1] if i + 1 < len(t) else ""
        if a == "-b" and v.isdigit():
            default = int(v)
            i += 1
        elif a == "-c":
            p = v.split(":")
            if len(p) == 2 and p[0].isdigit() and p[1].isdigit():
                per[int(p[0])] = int(p[1])
            i += 1
        elif a == "-l" and v.isdigit():
            listen.add(int(v))
            i += 1
        i += 1
    return {ch: Setting(per.get(ch, default), ch in listen) for ch in range(VECTOR_CHANNELS)}


def build_vn_args(cfg: dict) -> str:
    rates = [cfg[ch].bitrate for ch in range(VECTOR_CHANNELS) if ch in cfg]
    default = max(set(rates), key=lambda r: (rates.count(r), r)) if rates else 500_000
    parts = [f"-b {default}"]
    for ch in range(VECTOR_CHANNELS):
        c = cfg.get(ch)
        if not c:
            continue
        if c.bitrate != default:
            parts.append(f"-c {ch}:{c.bitrate}")
        if c.listen_only:
            parts.append(f"-l {ch}")
    return " ".join(parts)


def parse_peak_args(s: str) -> Setting:
    t = s.split()
    c = Setting()
    if "-b" in t and t.index("-b") + 1 < len(t) and t[t.index("-b") + 1].isdigit():
        c.bitrate = int(t[t.index("-b") + 1])
    c.listen_only = "-l" in t
    return c


def build_peak_args(c: Setting) -> str:
    return f"-b {c.bitrate}" + (" -l" if c.listen_only else "")


def _read(path):
    try:
        return open(path).read()
    except OSError:
        return ""


def _default_var(text, name):
    m = re.search(rf'^{name}="?([^"\n]*)"?', text, re.M)
    return m.group(1).strip() if m else ""


def _active(unit):
    try:
        return subprocess.run(["systemctl", "is-active", unit], capture_output=True, text=True, timeout=3).stdout.strip() == "active"
    except (OSError, subprocess.TimeoutExpired):
        return False


def _usb_devices():
    out = []
    import glob
    import os
    for d in glob.glob("/sys/bus/usb/devices/*"):
        try:
            vid = open(os.path.join(d, "idVendor")).read().strip()
        except OSError:
            continue
        if vid not in ("1248", "0c72"):
            continue
        pid = _read(os.path.join(d, "idProduct")).strip()
        prod = _read(os.path.join(d, "product")).strip().splitlines()
        out.append(f"{vid}:{pid} {prod[0] if prod else ''} (USB {os.path.basename(d)})")
    return sorted(out)


def read_state() -> State:
    st = State()
    st.vn_active = _active("vn1640d")
    st.peak_active = _active("pcand")
    st.vn_args = _default_var(_read("/etc/default/vn1640d"), "VN1640D_ARGS")
    st.peak_args = _default_var(_read("/etc/default/pcand"), "PCAND_ARGS")
    for ch, (_n, unit, conf, var, _m) in READ_ONLY.items():
        st.ro_active[ch] = _active(unit)
        st.ro_args[ch] = _default_var(_read(conf), var)
    for path in ("/run/vector/vn1640a-vcan.json", "/run/vector/pcan-vcan4.json", *dict.fromkeys(r[4] for r in READ_ONLY.values())):
        try:
            j = json.loads(_read(path))
        except ValueError:
            continue
        for c in j.get("channels", []):
            v = c.get("vcan", "")
            if v.startswith("vcan") and v[4:].isdigit():
                ch = int(v[4:])
                st.states[ch] = c.get("state", "")
                if "bitrate" in c:
                    st.running[ch] = Setting(int(c["bitrate"]), bool(c.get("listen_only", False)))
    if not st.vn_active:
        for ch in range(VECTOR_CHANNELS):
            st.running.pop(ch, None)
    if not st.peak_active:
        st.running.pop(PEAK_CHANNEL, None)
    for ch in READ_ONLY:
        if not st.ro_active[ch]:
            st.running.pop(ch, None)
    st.devices = _usb_devices()
    return st


def apply(vn_args: str | None, peak_args: str | None) -> str:
    """Rewrites the defaults files and restarts the daemons; needs root (sudo -n, else pkexec). Returns '' or an error."""
    script = []
    if vn_args is not None:
        script.append(f"sed -i 's|^VN1640D_ARGS=.*|VN1640D_ARGS=\"{vn_args}\"|' /etc/default/vn1640d")
        script.append("grep -q '^VN1640D_ARGS=' /etc/default/vn1640d || echo 'VN1640D_ARGS=\"%s\"' >> /etc/default/vn1640d" % vn_args)
        script.append("systemctl restart vn1640d")
    if peak_args is not None:
        script.append(f"sed -i 's|^PCAND_ARGS=.*|PCAND_ARGS=\"{peak_args}\"|' /etc/default/pcand")
        script.append("grep -q '^PCAND_ARGS=' /etc/default/pcand || echo 'PCAND_ARGS=\"%s\"' >> /etc/default/pcand" % peak_args)
        script.append("systemctl restart pcand")
    if not script:
        return ""
    cmd = " && ".join(script)
    for runner in (["sudo", "-n", "sh", "-c", cmd], ["pkexec", "sh", "-c", cmd]):
        try:
            r = subprocess.run(runner, capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired) as e:
            err = str(e)
            continue
        if r.returncode == 0:
            return ""
        err = (r.stderr or r.stdout).strip() or f"exit {r.returncode}"
    return f"Could not apply (needs root): {err}\nRun in a terminal:  sudo sh -c {shlex.quote(cmd)}"
