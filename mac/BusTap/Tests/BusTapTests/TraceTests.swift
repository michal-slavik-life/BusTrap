import Foundation
import Testing
@testable import BusTap

struct TraceTests {
    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples/traces")

    static func key(_ f: CANFrame, channel: Bool = true, dir: Bool = true) -> String {
        "\(channel ? Int(f.channel) : 0) \(dir && f.isTx ? "T" : "R") \(f.isError ? "E" : String(f.id, radix: 16)) \(f.ext) \(f.fd) \(f.brs) \(f.data)"
    }

    static func roundTrip(_ fmt: AppModel.TraceFormat) throws -> TraceLoad {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bustap-test-\(UUID().uuidString).\(fmt.ext)")
        defer { try? FileManager.default.removeItem(at: url) }
        try fmt.render(TraceTool.sampleFrames()).write(to: url)
        return try TraceFile.load(url)
    }

    @Test(arguments: [AppModel.TraceFormat.blf, .pcapng, .mf4, .asc, .pcap, .candump])
    func roundTrip(_ fmt: AppModel.TraceFormat) throws {
        let r = try Self.roundTrip(fmt)
        var want = TraceTool.sampleFrames()
        if fmt == .mf4 || fmt == .candump { want.removeAll { $0.isError } }        // not stored in these formats
        let channel = fmt != .pcap, dir = fmt != .pcap && fmt != .candump
        #expect(r.frames.map { Self.key($0, channel: channel, dir: dir) } == want.map { Self.key($0, channel: channel, dir: dir) })
        let tol = fmt == .asc ? 1e-3 : 2e-6                                            // ASC start date has ms resolution
        for (a, b) in zip(r.frames, want) { #expect(abs(a.time - b.time) < tol) }
    }

    @Test func notSentFrames() throws {
        var fr = TraceTool.sampleFrames()
        fr[1].notOnBus = true                                                           // Tx on a channel that is off
        for fmt in AppModel.TraceFormat.allCases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("bustap-red-\(UUID().uuidString).\(fmt.ext)")
            defer { try? FileManager.default.removeItem(at: url) }
            try fmt.render(fr).write(to: url)
            let r = try TraceFile.load(url)
            if fmt == .pcapng {
                #expect(r.frames.count == fr.count && r.frames[1].notOnBus && r.frames.filter(\.notOnBus).count == 1)
            } else {
                #expect(!r.frames.contains { $0.id == 0x1ABCDEF0 }, "\(fmt)")
            }
        }
    }

    @Test func pythonCanBLF() throws {
        let r = try TraceFile.load(Self.dir.appendingPathComponent("python-can.blf"))   // zlib containers
        #expect(r.frames.count == 5 && r.skipped == 1)                                 // 1 remote frame
        #expect(r.frames[1].isTx && r.frames[1].id == 0x1ABCDEF0 && r.frames[1].channel == 1)
        #expect(r.frames[2].fd && r.frames[2].brs && r.frames[2].data == Array(0..<20) && r.frames[2].channel == 2)
        #expect(r.frames[3].isError && r.frames[3].channel == 3)
        #expect(abs(r.frames[0].time - 1_766_000_000.5) < 1e-6)
    }

    @Test func pythonCanASCAndMF4() throws {
        for name in ["python-can.asc", "python-can.mf4"] {
            let r = try TraceFile.load(Self.dir.appendingPathComponent(name))
            let fr = TraceFile.sorted(r.frames)
            #expect(fr.count == 5 && r.skipped == 1, "\(name)")
            #expect(fr.map(\.channel) == [0, 1, 2, 3, 0], "\(name)")
            #expect(fr.map(\.isTx) == [false, true, false, false, true], "\(name)")
            #expect(abs(fr[0].time - 1_766_000_000.5) < 1e-3, "\(name)")
            #expect(fr[2].fd && fr[2].data.count == 20, "\(name)")
        }
    }

    @Test func compressedMF4() throws {
        for z in ["z1", "z2"] {                                                        // asammdf DZ deflate / transposed
            let r = try TraceFile.load(Self.dir.appendingPathComponent("bustap-asammdf-\(z).mf4"))
            var want = TraceTool.sampleFrames(); want.removeAll { $0.isError }
            #expect(r.frames.map { Self.key($0) } == want.map { Self.key($0) })
        }
    }

    @Test func canoeStyleASC() throws {
        let r = try TraceFile.load(Self.dir.appendingPathComponent("canoe-style.asc"))
        #expect(r.skipped == 1)                                                        // remote frame
        #expect(r.frames.map { Self.key($0) } == [
            "0 R 123 false false false [17, 34, 51]",
            "1 T 1abcdef0 true false false [0, 1, 2, 3, 4, 5, 6, 7]",
            "2 R 2e2 false true true [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]",
            "0 R E false false false []",
            "3 R 7ff false false false [255]",
        ])
        #expect(abs(r.frames[4].time - r.frames[0].time - 1.010) < 1e-6)               // relative timestamps add up
    }

    @Test func zlibRoundTrip() throws {
        let src = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 * 7 / 3) }
        let z = Zlib.compress(src)
        #expect(z[0] == 0x78 && Zlib.adler32(src) == UInt32(z[z.count - 4]) << 24 | UInt32(z[z.count - 3]) << 16 | UInt32(z[z.count - 2]) << 8 | UInt32(z[z.count - 1]))
        #expect(try Zlib.decompress(z, expected: src.count) == src)
    }
}

@MainActor
struct ByIDViewTests {
    @Test func oneRowPerID() {
        let m = AppModel()
        let t = 1_766_000_000.0
        let fr = [
            CANFrame(channel: 0, time: t, id: 0x100, ext: false, data: [1]),
            CANFrame(channel: 0, time: t + 0.01, id: 0x200, ext: false, data: [2]),
            CANFrame(channel: 0, time: t + 0.02, id: 0x100, ext: false, data: [3]),
            CANFrame(channel: 1, time: t + 0.03, id: 0x100, ext: false, data: [4]),          // other channel: own row
            CANFrame(channel: 0, isTx: true, time: t + 0.04, id: 0x100, ext: false, data: [5]), // Tx: own row
            CANFrame(channel: 0, time: t + 0.05, id: 0x100, ext: false, data: [6]),
        ]
        m.loadFrames(fr)
        #expect(m.visible.count == 6)
        m.byID = true
        #expect(m.visible.map { m.frames[$0].data } == [[6], [2], [4], [5]])           // order of first appearance, latest data
        let r = m.frames[m.visible[0]]
        #expect(r.count == 4 && abs(r.dtSameID - 0.01) < 1e-6)                          // count / Δt per channel + ID
        m.byID = false
        #expect(m.visible.count == 6)
        m.clear()
    }
}
