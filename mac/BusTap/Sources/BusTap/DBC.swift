import Foundation

/// Vector CAN database (.dbc): messages, signals (Intel / Motorola, signed, float), simple multiplexing,
/// value tables (VAL_), units and comments. Enough to name frames and decode signals in the receive table.
struct DBCSignal: Equatable {
    enum Mux: Equatable { case none, multiplexor, muxed(Int) }
    var name: String
    var start: Int
    var length: Int
    var intel: Bool
    var signed: Bool
    var factor: Double
    var offset: Double
    var min: Double
    var max: Double
    var unit: String
    var mux: Mux = .none
    var valueType = 0            // SIG_VALTYPE_: 0 integer, 1 float32, 2 float64
    var values: [Int64: String] = [:]
    var comment = ""

    /// Raw bits from the payload, nil when the frame is too short.
    func raw(_ d: [UInt8]) -> UInt64? {
        guard length > 0, length <= 64 else { return nil }
        var v: UInt64 = 0
        if intel {
            guard (start + length - 1) / 8 < d.count else { return nil }
            for i in 0..<length {
                let bit = start + i
                v |= UInt64(d[bit / 8] >> (bit % 8) & 1) << UInt64(i)
            }
        } else {
            var bit = start                                   // DBC Motorola: start = MSB, sawtooth bit numbering
            for _ in 0..<length {
                guard bit >= 0, bit / 8 < d.count else { return nil }
                v = v << 1 | UInt64(d[bit / 8] >> (bit % 8) & 1)
                bit = bit % 8 == 0 ? bit + 15 : bit - 1
            }
        }
        return v
    }

    /// Integer value of the raw bits (sign-extended for signed signals).
    func integer(_ r: UInt64) -> Int64 {
        if signed && length < 64 && r & (1 << UInt64(length - 1)) != 0 { return Int64(bitPattern: r | ~((1 << UInt64(length)) - 1)) }
        return Int64(bitPattern: r)
    }

    func physical(_ r: UInt64) -> Double {
        switch valueType {
        case 1: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: r))) * factor + offset
        case 2: return Double(bitPattern: r) * factor + offset
        default: return Double(integer(r)) * factor + offset
        }
    }

    /// "Gear" → "3", "Drive" or "12.5 km/h".
    func text(_ r: UInt64) -> String {
        if valueType == 0, let t = values[integer(r)] { return t }
        let p = physical(r)
        var s: String
        if p == p.rounded() && abs(p) < 1e15 { s = String(Int64(p)) }
        else {
            s = String(format: "%.6f", p)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return unit.isEmpty ? s : s + " " + unit
    }
}

struct DBCMessage: Equatable {
    var id: UInt32
    var ext: Bool
    var name: String
    var dlc: Int
    var sender: String
    var signals: [DBCSignal] = []
    var comment = ""
    var key: UInt32 { ext ? id | 0x8000_0000 : id }

    /// Signals present in this frame (multiplexed ones only when their multiplexor value matches).
    func decode(_ data: [UInt8]) -> [(signal: DBCSignal, raw: UInt64)] {
        let muxValue = signals.first { $0.mux == .multiplexor }.flatMap { $0.raw(data) }.map { Int($0) }
        return signals.compactMap { s in
            if case .muxed(let m) = s.mux, m != muxValue { return nil }
            return s.raw(data).map { (s, $0) }
        }
    }
}

struct DBCFile {
    var fileName: String
    var messages: [UInt32: DBCMessage] = [:]     // by key (bit 31 = extended)
    var nodes: [String] = []

    func message(id: UInt32, ext: Bool) -> DBCMessage? {
        messages[ext ? id | 0x8000_0000 : id] ?? messages[ext ? id : id | 0x8000_0000]
    }
}

enum DBCParser {
    enum Tok: Equatable { case word(String), str(String), punct(Character) }

    static func tokenize(_ s: String) -> [Tok] {
        var out: [Tok] = []
        let c = Array(s.unicodeScalars)
        var i = 0
        let punct: Set<Character> = ["|", "@", "(", ")", "[", "]", ",", ":", ";"]
        while i < c.count {
            let ch = Character(c[i])
            if ch.isWhitespace { i += 1; continue }
            if ch == "\"" {
                var t = String.UnicodeScalarView()
                i += 1
                while i < c.count && c[i] != "\"" {
                    if c[i] == "\\" && i + 1 < c.count { i += 1 }
                    t.append(c[i]); i += 1
                }
                i += 1
                out.append(.str(String(t)))
            } else if punct.contains(ch) {
                out.append(.punct(ch)); i += 1
            } else {
                var t = String.UnicodeScalarView()
                while i < c.count, !Character(c[i]).isWhitespace, !punct.contains(Character(c[i])), c[i] != "\"" { t.append(c[i]); i += 1 }
                out.append(.word(String(t)))
            }
        }
        return out
    }

    static func load(url: URL) throws -> DBCFile {
        let d = try Data(contentsOf: url)
        let text = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .windowsCP1252) ?? String(decoding: d, as: UTF8.self)
        return parse(text.replacingOccurrences(of: "\r\n", with: "\n"), fileName: url.lastPathComponent)
    }

    static func parse(_ text: String, fileName: String) -> DBCFile {
        let t = tokenize(text)
        var f = DBCFile(fileName: fileName)
        var i = 0
        func word(_ k: Int) -> String? { if k < t.count, case .word(let w) = t[k] { return w }; return nil }
        func num(_ k: Int) -> Double? { word(k).flatMap { Double($0) } }
        func skipStatement() { while i < t.count && t[i] != .punct(";") { i += 1 }; i += 1 }
        var current: UInt32? = nil
        var keyOf: [UInt32: UInt32] = [:]           // raw DBC id → key (same value, kept for clarity)
        while i < t.count {
            guard case .word(let w) = t[i] else { i += 1; continue }
            switch w {
            case "BU_":
                i += 1
                if t.indices.contains(i), t[i] == .punct(":") { i += 1 }
                while let n = word(i), !n.hasSuffix("_"), !["BO_", "VAL_TABLE_"].contains(n) { f.nodes.append(n); i += 1 }
            case "BO_":
                // BO_ id name: dlc sender
                guard let raw = num(i + 1).map({ UInt32(truncatingIfNeeded: Int64($0)) }), let name = word(i + 2),
                      i + 3 < t.count, t[i + 3] == .punct(":") else { i += 1; continue }
                let m = DBCMessage(id: raw & 0x1FFF_FFFF, ext: raw & 0x8000_0000 != 0, name: name, dlc: Int(num(i + 4) ?? 8),
                                   sender: word(i + 5) ?? "")
                f.messages[m.key] = m
                keyOf[raw] = m.key
                current = m.key
                i += 6
            case "SG_" where current != nil:
                // SG_ name [M|mN] : start|len@o± (factor,offset) [min|max] "unit" receivers
                guard let name = word(i + 1) else { i += 1; continue }
                var k = i + 2
                var mux = DBCSignal.Mux.none
                if let m = word(k) {
                    if m == "M" { mux = .multiplexor }
                    else if m.hasPrefix("m"), let v = Int(m.dropFirst().prefix { $0.isNumber }) { mux = .muxed(v) }
                    k += 1
                }
                guard t.indices.contains(k + 5), t[k] == .punct(":"), let start = num(k + 1), t[k + 2] == .punct("|"),
                      let len = num(k + 3), t[k + 4] == .punct("@"), let ord = word(k + 5) else { i += 1; continue }
                k += 6
                var factor = 1.0, offset = 0.0, mn = 0.0, mx = 0.0, unit = ""
                if t.indices.contains(k + 4), t[k] == .punct("(") { factor = num(k + 1) ?? 1; offset = num(k + 3) ?? 0; k += 5 }
                if t.indices.contains(k + 4), t[k] == .punct("[") { mn = num(k + 1) ?? 0; mx = num(k + 3) ?? 0; k += 5 }
                if t.indices.contains(k), case .str(let u) = t[k] { unit = u; k += 1 }
                while let r = word(k), r != "SG_", r != "BO_", !r.hasSuffix("_") || r == "Vector__XXX" { k += 1; if k < t.count, t[k] == .punct(",") { k += 1 } }
                let s = DBCSignal(name: name, start: Int(start), length: Int(len), intel: ord.hasPrefix("1"), signed: ord.hasSuffix("-"),
                                  factor: factor, offset: offset, min: mn, max: mx, unit: unit, mux: mux)
                f.messages[current!]?.signals.append(s)
                i = k
            case "VAL_":
                // VAL_ id signal n "text" ... ;
                guard let raw = num(i + 1).map({ UInt32(truncatingIfNeeded: Int64($0)) }), let sig = word(i + 2) else { skipStatement(); continue }
                var k = i + 3
                var vals: [Int64: String] = [:]
                while k + 1 < t.count, let v = num(k), case .str(let s) = t[k + 1] { vals[Int64(v)] = s; k += 2 }
                if let key = keyOf[raw], let si = f.messages[key]?.signals.firstIndex(where: { $0.name == sig }) {
                    f.messages[key]!.signals[si].values = vals
                }
                i = k; skipStatement()
            case "CM_":
                // CM_ BO_ id "text"; / CM_ SG_ id sig "text"; / CM_ "text";
                if word(i + 1) == "BO_", let raw = num(i + 2), case .str(let s)? = t.indices.contains(i + 3) ? t[i + 3] : nil,
                   let key = keyOf[UInt32(truncatingIfNeeded: Int64(raw))] {
                    f.messages[key]?.comment = s
                } else if word(i + 1) == "SG_", let raw = num(i + 2), let sig = word(i + 3),
                          case .str(let s)? = t.indices.contains(i + 4) ? t[i + 4] : nil,
                          let key = keyOf[UInt32(truncatingIfNeeded: Int64(raw))],
                          let si = f.messages[key]?.signals.firstIndex(where: { $0.name == sig }) {
                    f.messages[key]!.signals[si].comment = s
                }
                skipStatement()
            case "SIG_VALTYPE_":
                if let raw = num(i + 1), let sig = word(i + 2), let key = keyOf[UInt32(truncatingIfNeeded: Int64(raw))] {
                    var k = i + 3
                    if k < t.count, t[k] == .punct(":") { k += 1 }
                    if let v = num(k), let si = f.messages[key]?.signals.firstIndex(where: { $0.name == sig }) {
                        f.messages[key]!.signals[si].valueType = Int(v)
                    }
                }
                skipStatement()
            case "VERSION", "NS_", "BS_", "VAL_TABLE_", "BA_DEF_", "BA_", "BA_DEF_DEF_", "BA_DEF_REL_", "BA_DEF_DEF_REL_", "BA_REL_",
                 "BO_TX_BU_", "SG_MUL_VAL_", "EV_", "ENVVAR_DATA_", "SIG_GROUP_", "SGTYPE_", "SIG_TYPE_REF_":
                if w == "VERSION" { i += 2; continue }
                if w == "NS_" || w == "BS_" {                       // lists of keywords up to the next section
                    i += 1
                    if i < t.count, t[i] == .punct(":") { i += 1 }
                    while let n = word(i), n != "BS_", n != "BU_", w == "NS_" || n.allSatisfy({ $0.isNumber }) { i += 1 }
                    if w == "BS_" { while i < t.count, t[i] != .word("BU_") { i += 1 } }
                    continue
                }
                current = nil
                skipStatement()
            default:
                i += 1
            }
        }
        return f
    }
}
