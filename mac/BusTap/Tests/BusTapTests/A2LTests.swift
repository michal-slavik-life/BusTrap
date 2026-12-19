import Foundation
import Testing
@testable import BusTap

struct A2LTests {
    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples")

    /// The CSS Electronics sample A2L files are not in the repository (third-party content); put them into samples/ to run these.
    static func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) }

    @Test(.enabled(if: has("ECU-sample-file-xcp.a2l"))) func xcpSample() throws {
        let f = try A2LParser.load(url: Self.dir.appendingPathComponent("ECU-sample-file-xcp.a2l"))
        #expect(f.measurements.map(\.name) == ["SpeedSignal", "AccelerationSignal", "VelocitySignal", "TemperatureSignal", "SignalQuality"])
        let x = try #require(f.xcp)
        #expect(x.master.id == 0x111 && !x.master.ext && x.master.unusualBits)
        #expect(x.slave.id == 0x222 && !x.slave.ext)
        #expect(!x.bigEndian && x.canFD && x.maxCTO == 0x40)
        #expect(x.seedKey == "myseedandkeyfunct.dll")
        #expect(f.modBigEndian == false)
        let speed = f.measurements[0]
        #expect(speed.type == .ULONG && speed.address == 0xFACD01A2)
        // RAT_FUNC is phys → internal: COEFFS 0 16777216 0 0 0 1 → phys = raw / 2^24; ULONG max ≈ upper limit 255
        let cm = try #require(f.compu[speed.conversion])
        #expect(abs(cm.physical(Double(UInt32.max), vtabs: f.vtabs).value! - 256) < 1e-6)
        #expect(cm.physical(Double(1 << 24) * 100, vtabs: f.vtabs).value == 100)
        let accel = f.measurements[1]
        #expect(f.compu[accel.conversion]!.physical(-20971, vtabs: f.vtabs).value! > -40.97)
        #expect(f.compu[accel.conversion]!.unit == "m/s^2")
        let q = f.measurements[4]
        #expect(f.compu[q.conversion]!.physical(3, vtabs: f.vtabs).text == "Plausible")
    }

    @Test(.enabled(if: has("ECU-sample-file-ccp.a2l"))) func ccpSample() throws {
        let f = try A2LParser.load(url: Self.dir.appendingPathComponent("ECU-sample-file-ccp.a2l"))
        #expect(f.measurements.count == 5)
        #expect(f.measurements[0].address == 0x500186A3 && f.measurements[0].type == .UWORD && f.measurements[0].bigEndian == true)
        let c = try #require(f.ccp)
        #expect(c.cro.id == 0x0CF12504 && c.cro.ext && c.dto.id == 0x0CF1242B && c.dto.ext)
        #expect(c.station == 0x0500 && c.bigEndian)
        #expect(c.optionalCmds.contains(0x0F))
        #expect(c.seedKey == "seedkey1.DLL")
        #expect(f.compu["REVOLUTION_SCL"]?.unit == "RPM")
        #expect(f.compu["REVOLUTION_SCL"]!.physical(1234, vtabs: [:]).text == "1234")
    }

    @Test func rawDecoding() {
        #expect(A2LDataType.SWORD.decode([0xFF, 0xFE], bigEndian: true) == -2)
        #expect(A2LDataType.SWORD.decode([0xFE, 0xFF], bigEndian: false) == -2)
        #expect(A2LDataType.ULONG.decode([0x01, 0, 0, 0], bigEndian: false) == 1)
        #expect(A2LDataType.FLOAT32_IEEE.decode([0x3F, 0x80, 0, 0], bigEndian: true) == 1)
    }
}
