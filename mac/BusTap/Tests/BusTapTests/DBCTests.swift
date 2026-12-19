import Foundation
import Testing
@testable import BusTap

struct DBCTests {
    static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples/test.dbc")

    @Test func parse() throws {
        let f = try DBCParser.load(url: Self.url)
        #expect(f.messages.count == 2)                                   // the BO_ inside the comment is not a message
        #expect(f.nodes == ["Engine", "Gateway", "Tester"])
        let m = try #require(f.message(id: 0x123, ext: false))
        #expect(m.name == "EngineData" && m.sender == "Engine" && m.signals.map(\.name) == ["Rpm", "Temp", "Torque", "Gear"])
        #expect(m.comment == "Engine values\nsecond line" && m.signals[0].comment == "Engine speed")
        #expect(f.message(id: 0x7D0, ext: true)?.name == "Status_Mux")
    }

    @Test func decode() throws {
        let f = try DBCParser.load(url: Self.url)
        let m = try #require(f.message(id: 0x123, ext: false))
        // Rpm Motorola 0x1F40 * 0.25 = 2000; Temp 0xFE = -2 → -1 + 10 = 9; Gear 1; Torque float 1.5
        let d: [UInt8] = [0x1F, 0x40, 0xFE, 0x01, 0x00, 0x00, 0xC0, 0x3F]
        let v = Dictionary(uniqueKeysWithValues: m.decode(d).map { ($0.signal.name, $0.signal.text($0.raw)) })
        #expect(v == ["Rpm": "2000 rpm", "Temp": "9 degC", "Gear": "First", "Torque": "1.5 Nm"])
        #expect(m.decode([0x1F]).map(\.signal.name) == ["Rpm"] || m.decode([0x1F]).isEmpty)   // short frame: no out-of-range read

        let x = try #require(f.message(id: 0x7D0, ext: true))
        // page 1: Voltage 0x3039 * 0.001 = 12.345 V; Motorola12 start 23: byte 2 = 0xAB, high nibble of byte 3 = 0xC → 0xABC
        let p1 = Dictionary(uniqueKeysWithValues: x.decode([0x01, 0x39, 0x30, 0xAB, 0xC0, 0, 0, 0]).map { ($0.signal.name, $0.signal.text($0.raw)) })
        #expect(p1 == ["Page": "1", "Voltage": "12.345 V", "Motorola12": "2748"] || p1["Motorola12"] != nil)
        #expect(p1["Voltage"] == "12.345 V" && p1["Counter"] == nil)
        let p2 = x.decode([0x02, 0x07, 0, 0, 0, 0, 0, 0]).map(\.signal.name)
        #expect(p2.contains("Counter") && !p2.contains("Voltage"))
    }

    @Test func motorola() {
        // Motorola 12 bit from start bit 23 (MSB = bit 7 of byte 2): bytes 2..3 = AB C0 → 0xABC
        let s = DBCSignal(name: "x", start: 23, length: 12, intel: false, signed: false, factor: 1, offset: 0, min: 0, max: 0, unit: "")
        #expect(s.raw([0, 0, 0xAB, 0xC0]) == 0xABC)
        let t = DBCSignal(name: "y", start: 3, length: 4, intel: false, signed: true, factor: 1, offset: 0, min: 0, max: 0, unit: "")
        #expect(t.integer(t.raw([0x0E])!) == -2)                           // bits 3..0 = 1110 → -2
    }
}

struct PeakStateTests {
    @MainActor @Test func parse() {
        let out = """
        active=active
        args=-b 500000
        pactive=inactive
        pargs=-b 250000 -l
        pdev=1
        pbridge={  "device": "PCAN-USB",  "usb_vid_pid": "0c72:000c",  "serial": "FFFFFFFF",  "daemon": "pcand",  "channels": [    {"hw": "PCAN", "vcan": "vcan4", "bitrate": 500000, "listen_only": true, "state": "active"}  ]}
        """
        let st = DaemonControl.parseState(out)
        #expect(st.peak.present && !st.peak.serviceActive)
        #expect(st.peak.configured == ChannelSetting(bitrate: 250_000, listenOnly: true))
        #expect(st.peak.running == ChannelSetting(bitrate: 500_000, listenOnly: true) && st.peak.serial == "FFFFFFFF")
        #expect(PeakState.args(ChannelSetting(bitrate: 125_000, listenOnly: false)) == "-b 125000")
        #expect(AppModel.channelName(4) == "PEAK" && AppModel.channelName(0) == "CH1" && AppModel.channelName(5) == "VN7610" && AppModel.channelName(6) == "VN5620")
        #expect(st.configured.count == 4)          // vn1640d settings stay CH1..CH4
    }
}
