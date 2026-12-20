#!/usr/bin/env python3
"""Tests for the AUTOSAR ARXML import (python3 -I test_vnarxml.py).

The ARXML example must produce the SAME cluster config and the SAME frame
payloads as the FIBEX example.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import vnfibex as v  # noqa: E402
from vnarxml import Arxml  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
FIBEX = os.path.join(HERE, "examples", "lab-fr10m5ms.xml")
ARXML = os.path.join(HERE, "examples", "lab-fr10m5ms.arxml")
LAB_CFG = os.path.join(HERE, "..", "vn7600d", "fr10m5ms.cfg")


def _models():
    return v.Fibex(FIBEX), Arxml(ARXML)


def _trigs(fx):
    ch = list(fx.channels.values())[0]
    return {x["name"]: x for x in fx.triggerings(ch)}


def test_load_model_picks_parser_by_root():
    assert isinstance(v.load_model(ARXML), Arxml)
    assert isinstance(v.load_model(FIBEX), v.Fibex)


def test_cfg_from_arxml_equals_fibex_and_lab_cfg():
    fx, ax = _models()
    cfg_f, _ = v.make_cfg(fx, "Gateway", warn=lambda m: None)
    cfg_a, _ = v.make_cfg(ax, "Gateway", warn=lambda m: None)
    assert cfg_a == cfg_f
    lab = [int(x) for x in open(LAB_CFG).read().split()]
    assert cfg_a == lab                       # the 79 lab values
    assert len(cfg_a) == 79
    assert abs(v.cycle_seconds(cfg_a) - 0.005) < 1e-9


def test_triggerings_slot_base_rep_equal():
    fx, ax = _models()
    tf, ta = _trigs(fx), _trigs(ax)
    assert set(tf) == set(ta)
    for name in tf:
        assert (ta[name]["slot"], ta[name]["base"], ta[name]["rep"]) == \
               (tf[name]["slot"], tf[name]["base"], tf[name]["rep"]), name


def test_all_frame_payloads_byte_identical():
    fx, ax = _models()
    tf, ta = _trigs(fx), _trigs(ax)
    for name in sorted(tf):
        plen = tf[name]["length"]            # frame byte length from FIBEX model
        assert ta[name]["length"] == plen, name
        d_f = v.TxFrame(fx, tf[name], plen).data()
        d_a = v.TxFrame(ax, ta[name], plen).data()
        assert d_a == d_f, name


def test_big_endian_signal_layout():
    # EngineRpm is 16-bit and packed MOST-SIGNIFICANT-FIRST (ARXML START-POSITION
    # 23 = FIBEX bit 8 per assumption A2); raw value must land big-endian.
    fx, ax = _models()
    ta = _trigs(ax)
    rpm = v.TxFrame(ax, ta["Engine_01"], 16)
    assert rpm.data()[0:2] == bytes([0x0C, 0x80])       # raw default 3200 = 0x0C80
    ax.sig_by_name["EngineRpm"].set_phys(3200)          # 3200 rpm / 0.25 = 12800 = 0x3200
    assert rpm.data()[0:2] == bytes([0x32, 0x00])
    # FIBEX model gives the same bytes
    tf = _trigs(fx)
    rpm_f = v.TxFrame(fx, tf["Engine_01"], 16)
    assert rpm_f.data()[0:2] == bytes([0x0C, 0x80])


if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn(); n += 1
    print(f"{n} tests passed")