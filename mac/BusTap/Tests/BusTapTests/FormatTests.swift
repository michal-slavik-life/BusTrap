import Foundation
import Testing
@testable import BusTap

struct FormatTests {
    static let t0 = 1_797_557_581.5

    static var sample: [CANFrame] {
        [
            CANFrame(channel: 0, isTx: false, time: t0, id: 0x123, ext: false, data: [1, 2, 3, 4, 5, 6, 7, 8]),
            CANFrame(channel: 1, isTx: true, time: t0 + 0.0125, id: 0x1234567, ext: true, data: [0xAA, 0xBB]),
            CANFrame(channel: 3, isTx: false, time: t0 + 1.0, id: 0x7FF, ext: false, data: []),
            CANFrame(channel: 0, isTx: false, time: t0 + 0.5, id: 0x004, ext: false, isError: true, data: []),
        ]
    }

    @Test func ascLayout() throws {
        let asc = ASCFormat.render(Self.sample)
        let lines = asc.split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("date "))
        #expect(lines[1] == "base hex  timestamps absolute")
        #expect(lines[2] == "internal events logged")
        #expect(lines[3].hasPrefix("Begin Triggerblock "))
        #expect(lines[4] == " 0.000000 Start of measurement")
        #expect(lines[5] == " 0.000000 1  123             Rx   d 8 01 02 03 04 05 06 07 08")
        #expect(lines[6] == " 0.012500 2  1234567x        Tx   d 2 AA BB")
        #expect(lines[7] == " 0.500000 1  ErrorFrame")
        #expect(lines[8] == " 1.000000 4  7FF             Rx   d 0 ")
        #expect(lines.last == "End TriggerBlock")
        if let path = ProcessInfo.processInfo.environment["BUSTAP_ASC_OUT"] {
            try asc.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    @Test func txListRoundTrip() throws {
        let rows = [TxRow(cyclic: true, channel: 2, intervalMs: 50, canID: "18FF00", ext: true, data: "01 02", name: "a"),
                    TxRow(channel: 0, intervalMs: 1000, canID: "100", ext: false, data: "", name: "b")]
        let data = try JSONEncoder().encode(TxListFile(rows: rows))
        let back = try AppModel.decodeTxList(data)
        #expect(back.count == 2)
        #expect(back[0].channel == 2 && back[0].canID == "18FF00" && back[0].ext && back[0].data == "01 02" && back[0].intervalMs == 50)
        #expect(!back[0].cyclic)           // never auto-start after loading
        #expect(back[0].id != rows[0].id)  // fresh ids, safe to append
        // a bare array (hand-written file) is accepted too, missing fields get defaults
        let bare = try AppModel.decodeTxList(Data(#"[{"canID":"7DF","data":"02 01 00","name":"OBD"}]"#.utf8))
        #expect(bare.count == 1 && bare[0].canID == "7DF" && bare[0].channel == 0 && !bare[0].ext)
    }
}
