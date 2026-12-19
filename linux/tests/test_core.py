"""Tests for BusTap Linux. Run in the VM:  python3 -m unittest discover -s linux/tests -t linux
The BCM / receive test needs an isolated vcan18 (not bridged to hardware; vcan0..9 belong to the daemons):
  sudo ip link add vcan18 type vcan && sudo ip link set vcan18 up"""
import os
import sys
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from bustap import bridge, canio, dbc, trace  # noqa: E402

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
SAMPLES = os.path.join(ROOT, "mac", "BusTap", "samples")


class DBCTests(unittest.TestCase):
    def setUp(self):
        self.f = dbc.load(os.path.join(SAMPLES, "test.dbc"))

    def test_parse(self):
        f = self.f
        self.assertEqual(len(f.messages), 2)                 # the BO_ inside the comment is not a message
        self.assertEqual(f.nodes, ["Engine", "Gateway", "Tester"])
        m = f.message(0x123, False)
        self.assertEqual((m.name, m.sender), ("EngineData", "Engine"))
        self.assertEqual([s.name for s in m.signals], ["Rpm", "Temp", "Torque", "Gear"])
        self.assertEqual(m.comment, "Engine values\nsecond line")
        self.assertEqual(m.signals[0].comment, "Engine speed")
        self.assertEqual(f.message(0x7D0, True).name, "Status_Mux")

    def test_decode(self):
        m = self.f.message(0x123, False)
        d = bytes([0x1F, 0x40, 0xFE, 0x01, 0x00, 0x00, 0xC0, 0x3F])
        v = {s.name: s.text(r) for s, r in m.decode(d)}
        self.assertEqual(v, {"Rpm": "2000 rpm", "Temp": "9 degC", "Gear": "First", "Torque": "1.5 Nm"})
        x = self.f.message(0x7D0, True)
        p1 = {s.name: s.text(r) for s, r in x.decode(bytes([0x01, 0x39, 0x30, 0xAB, 0xC0, 0, 0, 0]))}
        self.assertEqual(p1["Voltage"], "12.345 V")
        self.assertNotIn("Counter", p1)
        p2 = [s.name for s, _ in x.decode(bytes([0x02, 0x07, 0, 0, 0, 0, 0, 0]))]
        self.assertIn("Counter", p2)
        self.assertNotIn("Voltage", p2)

    def test_motorola(self):
        s = dbc.Signal("x", 23, 12, False, False)
        self.assertEqual(s.raw(bytes([0, 0, 0xAB, 0xC0])), 0xABC)
        t = dbc.Signal("y", 3, 4, False, True)
        self.assertEqual(t.integer(t.raw(bytes([0x0E]))), -2)


class TraceTests(unittest.TestCase):
    def frames(self):
        base = 1_766_000_000.0
        return [canio.Frame(0, base, 0x123, False, bytes([1, 2, 3])),
                canio.Frame(3, base + 0.0105, 0x18DAF110, True, bytes(range(8)), tx=True),
                canio.Frame(4, base + 0.02, 0x7DF, False, b"", rtr=True),
                canio.Frame(1, base + 0.03, 0x4, False, b"", error=True)]

    def test_asc_roundtrip(self):
        text = trace.render_asc(self.frames())
        self.assertIn("1  123             Rx   d 3 01 02 03", text)
        self.assertIn("4  18DAF110x       Tx   d 8 00 01 02 03 04 05 06 07", text)
        frames, notes = trace.parse_asc(text)
        self.assertEqual(len(frames), 4)
        self.assertEqual((frames[1].channel, frames[1].id, frames[1].ext, frames[1].tx), (3, 0x18DAF110, True, True))
        self.assertAlmostEqual(frames[1].time - frames[0].time, 0.0105, places=5)
        self.assertTrue(frames[2].rtr and frames[3].error)

    def test_python_can_asc(self):
        frames, fmt, _ = trace.load_trace(os.path.join(SAMPLES, "traces", "python-can.asc"))
        self.assertEqual(fmt, "Vector ASC")
        self.assertGreater(len(frames), 0)

    def test_candump(self):
        text = trace.render_candump(self.frames())
        self.assertIn("vcan3 18DAF110#0001020304050607", text)
        frames, _ = trace.parse_candump(text)
        self.assertEqual(len(frames), 3)
        self.assertTrue(frames[2].rtr)

    def test_tx_list(self):
        rows = trace.parse_tx_list('[{"canID":"7DF","data":"02 01 00"}]')
        self.assertEqual(rows[0]["canID"], "7DF")
        mac = '{"format":"bustap-tx-list","version":1,"rows":[{"id":"x","cyclic":true,"channel":4,"intervalMs":20,' \
              '"canID":"100","ext":false,"data":"11","name":"a","e2e":null}]}'
        self.assertEqual(trace.parse_tx_list(mac)[0]["channel"], 4)


class BridgeTests(unittest.TestCase):
    def test_args(self):
        c = bridge.parse_vn_args("-b 500000 -c 2:800000 -l 3")
        self.assertEqual(c[2].bitrate, 800000)
        self.assertTrue(c[3].listen_only)
        self.assertEqual(bridge.build_vn_args(c), "-b 500000 -c 2:800000 -l 3")
        self.assertEqual(bridge.parse_peak_args("-b 250000 -l"), bridge.Setting(250000, True))
        self.assertEqual(bridge.build_peak_args(bridge.Setting(125000)), "-b 125000")
        self.assertEqual(bridge.channel_name(4), "PEAK")
        self.assertEqual(bridge.channel_name(5), "VN7610")
        self.assertEqual(bridge.channel_name(6), "VN5620")
        self.assertEqual(bridge.CHANNEL_COUNT, 10)
        self.assertEqual(bridge.channel_name(8), "VN7600 CAN2")
        self.assertEqual(bridge.label(1_000_000), "1M")


TEST_CH = 18


@unittest.skipUnless(canio.interface_exists(f"vcan{TEST_CH}") and TEST_CH >= bridge.CHANNEL_COUNT, "needs isolated vcan18")
class SocketCANTests(unittest.TestCase):
    def test_cyclic_and_once(self):
        rx = canio.Receiver([TEST_CH])
        tx = canio.Transmitter([TEST_CH])
        try:
            tx.start_cyclic(TEST_CH, 0x321, False, [bytes([0xAA, 0xBB])], 20)
            time.sleep(0.5)
            tx.stop_cyclic(TEST_CH, 0x321, False)
            tx.send_once(TEST_CH, 0x1ABCDEF0, True, bytes([1, 2, 3, 4]))
            tx.start_cyclic(TEST_CH, 0x10, False, [bytes([i]) for i in range(3)], 10)   # sequence
            time.sleep(0.2)
            tx.stop_cyclic(TEST_CH, 0x10, False)
            time.sleep(0.1)
            frames = list(rx.inbox)
        finally:
            tx.close()
            rx.close()
        cyc = [f for f in frames if f.id == 0x321]
        self.assertTrue(15 <= len(cyc) <= 27, len(cyc))
        self.assertEqual(cyc[0].data, bytes([0xAA, 0xBB]))
        per = [(b.time - a.time) * 1000 for a, b in zip(cyc, cyc[1:])]
        # OrbStack VM timers run late (20 ms -> 21.7..26.7 ms seen, also without BusTap): tolerate up to 30 ms
        self.assertTrue(19 <= sum(per) / len(per) <= 30, sum(per) / len(per))
        once = [f for f in frames if f.id == 0x1ABCDEF0]
        self.assertEqual(len(once), 1)
        self.assertTrue(once[0].ext)
        seq = [f.data[0] for f in frames if f.id == 0x10]
        self.assertEqual(seq[:6], [0, 1, 2, 0, 1, 2])


if __name__ == "__main__":
    unittest.main()
