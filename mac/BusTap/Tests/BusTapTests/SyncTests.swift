import Foundation
import Testing
@testable import BusTap

struct SyncTests {
    @Test func parseSyncedFrame() {
        let f = SyncedFrame.parse("CAN VN7600 if=vcan7 id=1D5 dlc=2 data=05AA t=121718054921 te=1797699822369254656 sync=1")
        #expect(f?.vcan == 7)
        #expect(f?.id == 0x1D5)
        #expect(f?.ext == false)
        #expect(f?.data == [0x05, 0xAA])
        #expect(f?.synced == true)
        #expect(abs(f!.epoch - 1797699822.369254656) < 1e-6)
    }

    @Test func parseExtendedAndUnsynced() {
        let f = SyncedFrame.parse("CAN VN7610 if=vcan5 id=98FF1234 dlc=0 data= t=0 te=1797699822000000000 sync=0")
        #expect(f?.id == 0x18FF1234)
        #expect(f?.ext == true)
        #expect(f?.data == [])
        #expect(f?.synced == false)
        #expect(SyncedFrame.parse("PULSE VN1640A src=0x0D t=1 hz=1000000000 host=2") == nil)
    }

    @Test func parseStatus() {
        let json = """
        {"master": "VN1640A", "time": 1.5, "devices": [
         {"name": "VN1640A", "master": true, "connected": true, "pulses": 42, "frames": 2, "tick_hz": 1000000000},
         {"name": "VN7600", "master": false, "connected": true, "pulses": 36, "frames": 2, "tick_hz": 52000000,
          "drift_ppm": -18.49, "residual_rms_ns": 5.4, "residual_max_ns": 10.2, "fit_pulses": 36, "frame_offset_ns": 678.4,
          "frame_spread_ns": 18.8, "frame_matches": 20}]}
        """
        let st = SyncStatus.parse(json)
        #expect(st?.devices.count == 2)
        #expect(st?.devices[1].frame_offset_ns == 678.4)
        #expect(st?.devices[0].drift_ppm == nil)
    }

    @Test func streamKeyMatchesFrame() {
        let s = SyncedFrame.parse("CAN VN1640A if=vcan3 id=1D5 dlc=1 data=05 t=1 te=2000000000 sync=1")!
        let f = CANFrame(channel: 3, time: 0, id: 0x1D5, ext: false, data: [0x05])
        #expect(s.key == SyncedFrame(vcan: Int(f.channel), id: f.id, ext: f.ext, data: f.data, epoch: 0, synced: true).key)
    }
}
