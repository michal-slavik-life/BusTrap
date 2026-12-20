#!/usr/bin/env python3
"""Tests for vnfibex (python3 -I test_vnfibex.py)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import vnfibex as v  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
EX = os.path.join(HERE, "examples", "lab-fr10m5ms.xml")
CHECK = b"123456789"


def test_crc_check_values():
    assert v.crc8_sae_j1850(CHECK) == 0x4B      # AUTOSAR SWS CRC: CRC8 check value
    assert v.crc8_h2f(CHECK) == 0xDF            # AUTOSAR SWS CRC: CRC8H2F check value
    assert v.crc8(CHECK, 0x1D, 0x00, 0x00) == 0x37


def test_e2e_p01_matches_chained_autosar_calls():
    # E2E P01 as AUTOSAR chains it: Crc_CalculateCRC8(start 0xFF, not first call) per part, final ^0xFF
    def autosar_crc8(data, start):
        return v.crc8(data, 0x1D, start ^ 0xFF, 0xFF)
    pdu = bytearray([0, 0x03, 0x10, 0x27, 0, 0, 0, 0])
    data_id = 0x0123
    c = autosar_crc8([data_id & 0xFF], 0xFF)
    c = autosar_crc8([data_id >> 8], c)
    c = autosar_crc8(pdu[1:], c)
    assert v.e2e_p01_crc(data_id, pdu, 0) == c ^ 0xFF


def test_e2e_p02_matches_chained_autosar_calls():
    def autosar_h2f(data, start, first):
        return v.crc8(data, 0x2F, 0xFF if first else start ^ 0xFF, 0xFF)
    ids = list(range(0x10, 0x20))
    pdu = bytearray([0, 0x05, 1, 2, 3, 4, 5, 6])
    c = autosar_h2f(pdu[1:], 0xFF, True)
    c = autosar_h2f([ids[5]], c, False)
    assert v.e2e_p02_crc(ids, pdu, 5) == c


def test_bits_little_and_big_endian():
    b = bytearray(4)
    v.put_bits(b, 8, 16, 0x1234, False)
    assert b == bytearray([0, 0x34, 0x12, 0])
    assert v.get_bits(b, 8, 16, False) == 0x1234
    b = bytearray(4)
    v.put_bits(b, 16, 16, 0x1234, True)        # LSB in byte 2, MSB byte before it
    assert b == bytearray([0, 0x12, 0x34, 0])
    assert v.get_bits(b, 16, 16, True) == 0x1234
    b = bytearray(2)
    v.put_bits(b, 4, 4, 0xA, False)
    assert b[0] == 0xA0


def test_cfg_from_example_equals_lab_cfg():
    fx = v.Fibex(EX)
    cfg, notes = v.make_cfg(fx, "Gateway", warn=lambda m: None)
    lab = [int(x) for x in open(os.path.join(HERE, "..", "vn7600d", "fr10m5ms.cfg")).read().split()]
    assert cfg == lab
    assert "-M cold -K 1" in notes[0]
    assert abs(v.cycle_seconds(cfg) - 0.005) < 1e-9


def test_frames_and_payload():
    fx = v.Fibex(EX)
    ch = list(fx.channels.values())[0]
    t = {x["name"]: x for x in fx.triggerings(ch)}
    assert (t["Engine_02"]["slot"], t["Engine_02"]["base"], t["Engine_02"]["rep"]) == (23, 1, 4)
    brake = v.TxFrame(fx, t["Brake_01"], 16)
    d = brake.data()
    assert d[2:4] == bytes([0x64, 0x00])        # BrakePressure default 100 (FIBEX DEFAULT-VALUE is the coded value)
    assert d[15] & 0x80                          # PDU update bit 127
    eng = v.TxFrame(fx, t["Engine_02"], 16)
    assert eng.data()[8] == 130                  # CoolantTemp raw default in byte 8 (PDU at bit 64)
    rpm = v.TxFrame(fx, t["Engine_01"], 16)
    assert rpm.data()[0:2] == bytes([0x0C, 0x80])  # raw 3200 = 0x0C80, big endian, LSB in byte 1
    fx.sig_by_name["EngineRpm"].set_phys(3200)
    assert rpm.data()[0:2] == bytes([0x32, 0x00])  # 3200 rpm / 0.25 = 12800 = 0x3200


def test_e2e_counter_advances():
    fx = v.Fibex(EX)
    ch = list(fx.channels.values())[0]
    t = {x["name"]: x for x in fx.triggerings(ch)}
    f = v.TxFrame(fx, t["Brake_01"], 16)
    f.e2e.append((0, 8, {"profile": "P01", "data_id": 0x123, "crc_bit": 0, "counter_bit": 8}, {"counter": 0}))
    seen = []
    for _ in range(16):
        d = f.data()
        seen.append(d[1] & 0x0F)
        assert d[0] == v.e2e_p01_crc(0x123, bytearray(d[:8]), 0)
    assert seen == list(range(15)) + [0]


def test_faults():
    fx = v.Fibex(EX)
    ch = list(fx.channels.values())[0]
    t = {x["name"]: x for x in fx.triggerings(ch)}
    f = v.TxFrame(fx, t["Brake_01"], 16)
    f.e2e.append((0, 8, {"profile": "P01", "data_id": 0x123, "crc_bit": 0, "counter_bit": 8}, {"counter": 0}))
    def ctr(line):
        return int(line.split("data=")[1][3], 16)
    def crc_ok(line):
        d = bytes.fromhex(line.split("data=")[1].split()[0])
        return d[0] == v.e2e_p01_crc(0x123, bytearray(d[:8]), 0)
    assert ctr(f.cmd()) == 0 and ctr(f.cmd()) == 1
    f.fault = ["freeze", 2, 0]
    assert [ctr(f.cmd()) for _ in range(4)] == [2, 2, 2, 3]
    f.fault = ["skip", 1, 3]
    assert ctr(f.cmd()) == 7
    f.fault = ["crc", 2, 0]
    assert [crc_ok(f.cmd()) for _ in range(3)] == [False, False, True]
    f.fault = ["null", 2, 0]
    assert [f.cmd().split()[0] for _ in range(3)] == ["STOP", "STOP", "TX"]
    assert f.fault is None


if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn(); n += 1
    print(f"{n} tests passed")
