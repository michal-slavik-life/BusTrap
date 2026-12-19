import Testing
@testable import BusTap

/// Vectors from the open reference implementations:
/// Python autosar-e2e (zariiii9003, test/test_p01.py, test_p02.py, test_p05.py, test_p11.py)
/// and the Rust crate autosar-e2e 1.0.0 (src/profiles/profile22.rs).
struct E2ETests {
    func cfg(_ p: E2EProfile, id: String = "0123", mode: E2EDataIDMode = .both, list: [UInt8] = [], offset: Int = 0) -> E2EConfig {
        var c = E2EConfig()
        c.profile = p; c.dataID = id; c.mode = mode; c.offset = offset
        c.dataIDList = list.map { String(format: "%02X", $0) }.joined(separator: " ")
        return c
    }
    let zero8 = [UInt8](repeating: 0, count: 8)

    @Test func profile01() {
        #expect(cfg(.p01).protect(zero8, counter: 0)[0...1] == [0xCC, 0x00])
        #expect(cfg(.p01).protect(zero8, counter: 1)[0...1] == [0x91, 0x01])
        #expect(cfg(.p01, mode: .alt).protect(zero8, counter: 0)[0...1] == [0xCE, 0x00])
        #expect(cfg(.p01, mode: .alt).protect(zero8, counter: 1)[0...1] == [0x02, 0x01])
        #expect(cfg(.p01, mode: .low).protect(zero8, counter: 0)[0...1] == [0xCE, 0x00])
        #expect(cfg(.p01, mode: .low).protect(zero8, counter: 1)[0...1] == [0x93, 0x01])
        #expect(cfg(.p01, mode: .nibble).protect(zero8, counter: 0)[0...1] == [0x2A, 0x10])
        #expect(cfg(.p01, mode: .nibble).protect(zero8, counter: 1)[0...1] == [0x77, 0x11])
        // header at byte 8 of 16
        let d = cfg(.p01, mode: .nibble, offset: 8).protect([UInt8](repeating: 0, count: 16), counter: 0)
        #expect(d[8...9] == [0x7D, 0x10])
        #expect(cfg(.p01, mode: .nibble, offset: 8).protect([UInt8](repeating: 0, count: 16), counter: 1)[8...9] == [0x20, 0x11])
    }

    @Test func profile11() {
        #expect(cfg(.p11).protect(zero8, counter: 0)[0...1] == [0xCC, 0x00])
        #expect(cfg(.p11).protect(zero8, counter: 1)[0...1] == [0x91, 0x01])
        #expect(cfg(.p11, mode: .nibble).protect(zero8, counter: 0)[0...1] == [0x2A, 0x10])
        #expect(cfg(.p11, mode: .nibble).protect(zero8, counter: 1)[0...1] == [0x77, 0x11])
        #expect(cfg(.p11, mode: .nibble, offset: 8).protect([UInt8](repeating: 0, count: 16), counter: 0)[8...9] == [0x7D, 0x10])
        #expect(cfg(.p11).sequence(zero8).count == 15)
    }

    @Test func profile02And22() {
        #expect(cfg(.p02, list: [UInt8](repeating: 0, count: 16)).protect(zero8, counter: 1)[0...1] == [0x45, 0x01])
        let r = [UInt8](0..<8), l = [UInt8](0..<16)
        #expect(cfg(.p02, list: l).protect(r, counter: 2) == [0xBC, 0x02, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        #expect(cfg(.p02, list: l).protect(r, counter: 1) == [0x61, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        // counter 1…15, 0 with DataIDList 1…16 – identical in the Python P02 and the Rust P22 tests
        let crcs: [UInt8] = [0x1B, 0x98, 0x31, 0x0D, 0x18, 0x9B, 0x65, 0x08, 0x1D, 0x9E, 0x37, 0x0B, 0x1E, 0x9D, 0xCD, 0x0E]
        for p in [E2EProfile.p02, .p22] {
            let c = cfg(p, list: [UInt8](1...16))
            for (i, crc) in crcs.enumerated() {
                let n = (i + 1) % 16
                #expect(c.protect(zero8, counter: n)[0...1] == [crc, UInt8(n)])
            }
            #expect(c.sequence(zero8).count == 16)
        }
        #expect(cfg(.p22, list: [UInt8](1...16), offset: 8).protect([UInt8](repeating: 0, count: 16), counter: 1)[8...9] == [0x14, 0x01])
    }

    @Test func profile05() {
        #expect(cfg(.p05, id: "1234").protect(zero8, counter: 0)[0...2] == [0x1C, 0xCA, 0x00])
        #expect(cfg(.p05, id: "1234").protect(zero8, counter: 1)[0...2] == [0xCF, 0x8D, 0x01])
        #expect(cfg(.p05, id: "1234").sequence(zero8).count == 256)
    }

    @Test func configChecks() {
        #expect(cfg(.p01).problem(length: 8) == nil)
        #expect(cfg(.p01, offset: 7).problem(length: 8) != nil)
        #expect(cfg(.p05, offset: 6).problem(length: 8) != nil)
        #expect(cfg(.p02).problem(length: 8) != nil)                // no DataIDList
        #expect(cfg(.p02, list: [UInt8](1...16)).problem(length: 8) == nil)
        #expect(cfg(.p01, id: "XYZ").problem(length: 8) != nil)
        #expect(cfg(.p11, mode: .alt).problem(length: 8) != nil)
    }
}
