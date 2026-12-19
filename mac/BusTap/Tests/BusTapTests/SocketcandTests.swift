import Testing
@testable import BusTap

struct SocketcandTests {
    @Test func testExtractSplitsAndKeepsTail() {
        var b = Array("< hi >< frame 123 1.5 AABB >< fra".utf8)
        let m = Socketcand.extract(&b)
        #expect(m.count == 2)
        #expect(String(decoding: b, as: UTF8.self) == "< fra")
    }

    @Test func testParseFrames() {
        #expect(Socketcand.parse(" frame 12345678 1797552183.825205 010203 ") == .frame(id: 0x12345678, ext: true, time: 1797552183.825205, data: [1, 2, 3]))
        #expect(Socketcand.parse(" frame 00000123 1.0 ") == .frame(id: 0x123, ext: true, time: 1.0, data: []))
        #expect(Socketcand.parse(" frame 7FF 2.0  ") == .frame(id: 0x7FF, ext: false, time: 2.0, data: []))
        #expect(Socketcand.parse(" error 004 3.0 ") == .errorFrame(errClass: 4, time: 3.0))
        #expect(Socketcand.parse(" fdframe 123 01 4.0 0102 ") == .fdFrame(id: 0x123, ext: false, flags: 1, time: 4.0, data: [1, 2]))
    }

    @Test func testCommands() {
        #expect(Socketcand.cmdAdd(intervalMs: 1500, id: 0x123, ext: true, data: [0xAA]) == "< add 1 500000 00000123 1 AA >")
        #expect(Socketcand.cmdDelete(id: 0x7E, ext: false) == "< delete 07E >")
        #expect(Socketcand.cmdSend(id: 0x7FF, ext: false, data: []) == "< send 7FF 0 >")
    }

    @Test func testTxRowParse() {
        var r = TxRow(canID: "0x7ff", ext: false, data: "1 02 0x03")
        guard case .success(let (id, d)) = r.parsed() else { Issue.record("parse"); return }
        #expect(id == 0x7FF); #expect(d == [1, 2, 3])
        r.canID = "800"
        if case .success = r.parsed() { Issue.record("11bit overflow not detected") }
        r.ext = true; r.data = "00 00 00 00 00 00 00 00 00"
        if case .success = r.parsed() { Issue.record(">8 bytes not detected") }
    }
    @Test func txDataFormatting() {
        #expect(TxRow.formatHex("ffffffffffffff") == "FF FF FF FF FF FF FF")
        #expect(TxRow.formatHex("11 22 3") == "11 22 3")
        #expect(TxRow.formatHex("0x1g2,3") == "12 3")
        #expect(TxRow.formatHex("112233445566778899") == "11 22 33 44 55 66 77 88")
        #expect(TxRow.formatHex("") == "")
    }
}
