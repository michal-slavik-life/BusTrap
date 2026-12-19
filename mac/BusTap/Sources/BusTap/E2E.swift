import Foundation

/// AUTOSAR E2E protection for transmitted frames (PRS E2E Protocol).
///
/// Header layout (same as the open reference implementations, see README):
/// - Profile 1 / 11: CRC8 (SAE J1850, poly 0x1D) at byte `offset`, 4-bit counter 0…14 in the low nibble of
///   byte `offset+1`; Data ID mode BOTH / ALT / LOW / NIBBLE (NIBBLE: low nibble of the Data ID high byte goes
///   into the high nibble of byte `offset+1`). Profile 11 knows BOTH and NIBBLE.
/// - Profile 2 / 22: CRC8H2F (poly 0x2F) at byte `offset`, counter 0…15 in the low nibble of byte `offset+1`,
///   Data ID = DataIDList[counter] (16 bytes). This is the scheme VW uses on classic CAN (MQB).
/// - Profile 5: CRC16 (CCITT-FALSE, poly 0x1021) little endian at bytes `offset`…`offset+1`, 8-bit counter at `offset+2`.
///
/// CRC parameters are verified against published test vectors (Tests/BusTapTests/E2ETests.swift).
enum E2EProfile: String, Codable, CaseIterable, Identifiable {
    case p01 = "P01", p02 = "P02", p05 = "P05", p11 = "P11", p22 = "P22"
    var id: String { rawValue }

    /// Bytes of the E2E header from `offset`.
    var headerLength: Int { self == .p05 ? 3 : 2 }
    /// Counter values per cycle (the frame sequence repeats after that).
    var counterModulo: Int {
        switch self {
        case .p01, .p11: return 15
        case .p02, .p22: return 16
        case .p05: return 256
        }
    }
    var usesDataIDList: Bool { self == .p02 || self == .p22 }
    var modes: [E2EDataIDMode] {
        switch self {
        case .p01: return [.both, .alt, .low, .nibble]
        case .p11: return [.both, .nibble]
        default: return []
        }
    }
}

enum E2EDataIDMode: String, Codable, CaseIterable, Identifiable {
    case both = "BOTH", alt = "ALT", low = "LOW", nibble = "NIBBLE"
    var id: String { rawValue }
}

struct E2EConfig: Codable, Equatable {
    var profile: E2EProfile = .p01
    var dataID: String = "0000"                 // hex, 16 bit (P01, P05, P11)
    var mode: E2EDataIDMode = .both             // P01 / P11
    var dataIDList: String = ""                 // 16 hex bytes (P02, P22)
    var offset: Int = 0                         // byte offset of the header

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        profile = try c.decodeIfPresent(E2EProfile.self, forKey: .profile) ?? .p01
        dataID = try c.decodeIfPresent(String.self, forKey: .dataID) ?? "0000"
        mode = try c.decodeIfPresent(E2EDataIDMode.self, forKey: .mode) ?? .both
        dataIDList = try c.decodeIfPresent(String.self, forKey: .dataIDList) ?? ""
        offset = try c.decodeIfPresent(Int.self, forKey: .offset) ?? 0
    }

    /// Short label for the transmit table.
    var label: String {
        if profile.usesDataIDList { return profile.rawValue }
        return "\(profile.rawValue) \(dataID.uppercased())"
    }

    /// Checks the configuration against a payload length; nil = OK.
    func problem(length: Int) -> String? {
        if offset < 0 || offset + profile.headerLength > length {
            return "E2E \(profile.rawValue) needs \(profile.headerLength) header bytes at offset \(offset) – Len is \(length)"
        }
        if profile.usesDataIDList {
            if parsedList() == nil { return "E2E \(profile.rawValue): DataIDList must be 16 hex bytes" }
        } else if parsedID() == nil {
            return "E2E \(profile.rawValue): Data ID must be 16-bit hex"
        }
        if !profile.modes.isEmpty && !profile.modes.contains(mode) {
            return "E2E \(profile.rawValue): mode \(mode.rawValue) not defined"
        }
        return nil
    }

    func parsedID() -> UInt16? {
        var s = dataID.trimmingCharacters(in: .whitespaces).uppercased()
        if s.hasPrefix("0X") { s.removeFirst(2) }
        return UInt16(s, radix: 16)
    }

    func parsedList() -> [UInt8]? {
        let hex = dataIDList.uppercased().replacingOccurrences(of: "0X", with: "").filter { $0.isHexDigit }
        guard hex.count == 32 else { return nil }
        var out: [UInt8] = [], i = hex.startIndex
        while i < hex.endIndex { let j = hex.index(i, offsetBy: 2); out.append(UInt8(hex[i..<j], radix: 16)!); i = j }
        return out
    }

    /// The payload with counter and CRC filled in.
    func protect(_ payload: [UInt8], counter: Int) -> [UInt8] {
        var d = payload
        let o = offset
        switch profile {
        case .p01, .p11:
            let id = parsedID() ?? 0
            let c = UInt8(counter % 15)
            d[o + 1] = (d[o + 1] & 0xF0) | c
            if mode == .nibble { d[o + 1] = (d[o + 1] & 0x0F) | UInt8((id >> 4) & 0xF0) }
            var crc: UInt8 = 0x00
            let lo = UInt8(id & 0xFF), hi = UInt8(id >> 8)
            switch mode {
            case .both: crc = CRC.crc8(crc, [lo, hi], poly: 0x1D)
            case .low: crc = CRC.crc8(crc, [lo], poly: 0x1D)
            case .alt: crc = CRC.crc8(crc, [c % 2 == 0 ? lo : hi], poly: 0x1D)
            case .nibble: crc = CRC.crc8(crc, [lo, 0], poly: 0x1D)
            }
            crc = CRC.crc8(crc, Array(d[..<o]) + Array(d[(o + 1)...]), poly: 0x1D)
            d[o] = crc
        case .p02, .p22:
            let list = parsedList() ?? Array(repeating: 0, count: 16)
            let c = UInt8(counter % 16)
            d[o + 1] = (d[o + 1] & 0xF0) | c
            var crc = CRC.crc8(0xFF, Array(d[..<o]) + Array(d[(o + 1)...]) + [list[Int(c)]], poly: 0x2F)
            crc ^= 0xFF
            d[o] = crc
        case .p05:
            let id = parsedID() ?? 0
            d[o + 2] = UInt8(counter % 256)
            let crc = CRC.crc16(0xFFFF, Array(d[..<o]) + Array(d[(o + 2)...]) + [UInt8(id & 0xFF), UInt8(id >> 8)])
            d[o] = UInt8(crc & 0xFF)
            d[o + 1] = UInt8(crc >> 8)
        }
        return d
    }

    /// One full counter cycle, starting at counter 0 (what the VM kernel repeats).
    func sequence(_ payload: [UInt8]) -> [[UInt8]] {
        (0..<profile.counterModulo).map { protect(payload, counter: $0) }
    }
}

/// Plain MSB-first CRC registers; init and final XOR are applied by the caller.
enum CRC {
    static func crc8(_ start: UInt8, _ bytes: [UInt8], poly: UInt8) -> UInt8 {
        var crc = start
        for b in bytes {
            crc ^= b
            for _ in 0..<8 { crc = crc & 0x80 != 0 ? (crc << 1) ^ poly : crc << 1 }
        }
        return crc
    }

    static func crc16(_ start: UInt16, _ bytes: [UInt8], poly: UInt16 = 0x1021) -> UInt16 {
        var crc = start
        for b in bytes {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ poly : crc << 1 }
        }
        return crc
    }
}
