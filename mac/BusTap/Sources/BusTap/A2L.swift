import Foundation

/// Minimal ASAM MCD-2 MC (A2L) reader: what BusTap needs to read measurements over XCP or CCP on CAN.
/// Reads MEASUREMENT, COMPU_METHOD, COMPU_VTAB, MOD_COMMON and the CAN transport data of
/// IF_DATA XCP/XCPplus (XCP_ON_CAN) and IF_DATA ASAP1B_CCP (TP_BLOB). A2ML is skipped.
struct A2LFile {
    var fileName = ""
    var measurements: [A2LMeasurement] = []
    var compu: [String: A2LCompuMethod] = [:]
    var vtabs: [String: [Int: String]] = [:]
    var modBigEndian: Bool? = nil           // MOD_COMMON BYTE_ORDER (MSB_FIRST = big endian)
    var xcp: XCPInfo? = nil
    var ccp: CCPInfo? = nil
    var notes: [String] = []                // things the user should know about this file

    var protocolName: String { xcp != nil ? "XCP on CAN" : ccp != nil ? "CCP" : "none" }
}

enum A2LDataType: String {
    case UBYTE, SBYTE, UWORD, SWORD, ULONG, SLONG, A_UINT64, A_INT64, FLOAT32_IEEE, FLOAT64_IEEE
    var size: Int {
        switch self {
        case .UBYTE, .SBYTE: return 1
        case .UWORD, .SWORD: return 2
        case .ULONG, .SLONG, .FLOAT32_IEEE: return 4
        case .A_UINT64, .A_INT64, .FLOAT64_IEEE: return 8
        }
    }
    /// Raw value from memory bytes.
    func decode(_ b: [UInt8], bigEndian: Bool) -> Double {
        let bytes = bigEndian ? b : b.reversed()
        var u: UInt64 = 0
        for x in bytes { u = u << 8 | UInt64(x) }
        switch self {
        case .UBYTE, .UWORD, .ULONG, .A_UINT64: return Double(u)
        case .SBYTE: return Double(Int8(truncatingIfNeeded: u))
        case .SWORD: return Double(Int16(truncatingIfNeeded: u))
        case .SLONG: return Double(Int32(truncatingIfNeeded: u))
        case .A_INT64: return Double(Int64(bitPattern: u))
        case .FLOAT32_IEEE: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: u)))
        case .FLOAT64_IEEE: return Double(bitPattern: u)
        }
    }
}

struct A2LMeasurement: Identifiable {
    var id: String { name }
    var name: String
    var comment: String
    var type: A2LDataType
    var conversion: String
    var lower: Double
    var upper: Double
    var address: UInt32 = 0
    var addressExtension: UInt8 = 0
    var bigEndian: Bool? = nil              // own BYTE_ORDER, if given
    var bitMask: UInt64? = nil
}

struct A2LCompuMethod {
    enum Kind { case identical, linear(a: Double, b: Double), ratFunc([Double]), tabVerb(String), other(String) }
    var name: String
    var kind: Kind
    var format: String
    var unit: String

    /// Physical value from the raw (internal) value. RAT_FUNC is defined phys → internal:
    /// int = (a·p² + b·p + c) / (d·p² + e·p + f); solved here for the usual linear case (a = d = 0).
    func physical(_ raw: Double, vtabs: [String: [Int: String]]) -> (value: Double?, text: String) {
        switch kind {
        case .identical: return (raw, fmt(raw))
        case .linear(let a, let b): let p = a * raw + b; return (p, fmt(p))
        case .ratFunc(let c):
            let (a, b, cc, d, e, f) = (c[0], c[1], c[2], c[3], c[4], c[5])
            guard a == 0, d == 0 else { return (nil, fmt(raw) + " (raw, RAT_FUNC 2nd order not supported)") }
            let den = b - e * raw
            guard den != 0 else { return (nil, "—") }
            let p = (f * raw - cc) / den
            return (p, fmt(p))
        case .tabVerb(let ref):
            if let s = vtabs[ref]?[Int(raw)] { return (raw, s) }
            return (raw, fmt(raw))
        case .other(let k): return (nil, fmt(raw) + " (raw, \(k) not supported)")
        }
    }

    private func fmt(_ v: Double) -> String {
        // A2L FORMAT "%Length.Layout"; only the decimals are used
        if let dot = format.firstIndex(of: "."), let n = Int(format[format.index(after: dot)...].prefix { $0.isNumber }) {
            return String(format: "%.\(min(n, 6))f", v)
        }
        return v == v.rounded() && abs(v) < 1e15 ? String(format: "%.0f", v) : String(v)
    }
}

/// CAN identifier from an A2L value: bit 31 = extended; bits 29/30 are not part of the ID.
struct A2LCanID: Equatable {
    var raw: UInt32
    var id: UInt32 { raw & 0x1FFF_FFFF }
    var ext: Bool
    init(raw: UInt32) {
        self.raw = raw
        ext = raw & 0x8000_0000 != 0 || raw & 0x1FFF_FFFF > 0x7FF
    }
    var unusualBits: Bool { raw & 0x6000_0000 != 0 }
    var text: String { (ext ? String(format: "0x%08X", id) : String(format: "0x%03X", id)) + (ext ? " EXT" : " STD") }
}

struct XCPInfo {
    var master: A2LCanID                    // CMD/STIM, master → slave
    var slave: A2LCanID                     // RES/ERR/EV/SERV/DAQ, slave → master
    var bigEndian: Bool                     // PROTOCOL_LAYER BYTE_ORDER_MSB_FIRST
    var maxCTO: Int
    var optionalCmds: [String]
    var seedKey: String?
    var canFD: Bool
}

struct CCPInfo {
    var cro: A2LCanID                       // master → ECU
    var dto: A2LCanID                       // ECU → master
    var station: UInt16
    var bigEndian: Bool                     // TP_BLOB byte order: 1 = high byte first
    var optionalCmds: [UInt8]
    var seedKey: String?
}

// MARK: - Parser

enum A2LParser {
    enum Tok: Equatable { case word(String), str(String) }

    /// A /begin … /end block: its keyword, the tokens between (without sub-blocks) and the sub-blocks.
    final class Node {
        let name: String
        var args: [Tok] = []
        var children: [Node] = []
        init(_ n: String) { name = n }
        func child(_ n: String) -> Node? { children.first { $0.name == n } }
        func all(_ n: String) -> [Node] { children.filter { $0.name == n } }
        /// Depth-first search.
        func find(_ n: String) -> [Node] { children.flatMap { ($0.name == n ? [$0] : []) + $0.find(n) } }
        /// Token after a keyword in args.
        func value(after kw: String, skip: Int = 0) -> Tok? {
            guard let i = args.firstIndex(of: .word(kw)), i + 1 + skip < args.count else { return nil }
            return args[i + 1 + skip]
        }
    }

    static func tokenize(_ text: String) -> [Tok] {
        var out: [Tok] = []
        let s = Array(text.unicodeScalars)
        var i = 0
        func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{FEFF}" }
        while i < s.count {
            let c = s[i]
            if isSpace(c) { i += 1; continue }
            if c == "/" && i + 1 < s.count && s[i + 1] == "*" {
                i += 2
                while i + 1 < s.count && !(s[i] == "*" && s[i + 1] == "/") { i += 1 }
                i += 2; continue
            }
            if c == "/" && i + 1 < s.count && s[i + 1] == "/" {
                while i < s.count && s[i] != "\n" { i += 1 }
                continue
            }
            if c == "\"" {
                var str = String.UnicodeScalarView()
                i += 1
                while i < s.count && s[i] != "\"" {
                    if s[i] == "\\" && i + 1 < s.count { i += 1 }
                    str.append(s[i]); i += 1
                }
                i += 1
                out.append(.str(String(str))); continue
            }
            var w = String.UnicodeScalarView()
            while i < s.count && !isSpace(s[i]) && s[i] != "\"" {
                if s[i] == "/" && i + 1 < s.count && (s[i + 1] == "*" || s[i + 1] == "/") && !w.isEmpty { break }
                w.append(s[i]); i += 1
            }
            out.append(.word(String(w)))
        }
        return out
    }

    static func tree(_ toks: [Tok]) -> Node {
        let root = Node("")
        var stack = [root]
        var i = 0
        while i < toks.count {
            if toks[i] == .word("/begin"), i + 1 < toks.count, case .word(let name) = toks[i + 1] {
                if name == "A2ML" {               // grammar description, not data
                    i += 2
                    while i + 1 < toks.count && !(toks[i] == .word("/end") && toks[i + 1] == .word("A2ML")) { i += 1 }
                    i += 2; continue
                }
                let n = Node(name)
                stack.last!.children.append(n)
                stack.append(n)
                i += 2; continue
            }
            if toks[i] == .word("/end") {
                if stack.count > 1 { stack.removeLast() }
                i += 2; continue
            }
            stack.last!.args.append(toks[i])
            i += 1
        }
        return root
    }

    static func num(_ t: Tok?) -> Double? {
        guard case .word(let w)? = t else { return nil }
        let l = w.lowercased()
        if l.hasPrefix("0x") { return UInt64(l.dropFirst(2), radix: 16).map { Double($0) } }
        if l.hasPrefix("-0x") { return UInt64(l.dropFirst(3), radix: 16).map { -Double($0) } }
        return Double(w)
    }
    static func uint(_ t: Tok?) -> UInt64? { num(t).flatMap { $0 >= 0 ? UInt64($0) : nil } }
    static func str(_ t: Tok?) -> String? {
        switch t { case .str(let s)?: return s; case .word(let w)?: return w; default: return nil }
    }

    static func parse(_ text: String, fileName: String = "") -> A2LFile {
        var f = A2LFile()
        f.fileName = fileName
        let root = tree(tokenize(text))
        let module = root.find("MODULE").first ?? root

        if let mc = module.child("MOD_COMMON"), case .word(let bo)? = mc.value(after: "BYTE_ORDER") {
            f.modBigEndian = bo == "MSB_FIRST"
        }
        for m in module.all("MEASUREMENT") {
            let a = m.args
            guard a.count >= 8, let name = str(a[0]), case .word(let t) = a[2], let type = A2LDataType(rawValue: t) else { continue }
            var meas = A2LMeasurement(name: name, comment: str(a[1]) ?? "", type: type, conversion: str(a[3]) ?? "NO_COMPU_METHOD",
                                      lower: num(a[6]) ?? 0, upper: num(a[7]) ?? 0)
            meas.address = UInt32(truncatingIfNeeded: uint(m.value(after: "ECU_ADDRESS")) ?? 0)
            meas.addressExtension = UInt8(truncatingIfNeeded: uint(m.value(after: "ECU_ADDRESS_EXTENSION")) ?? 0)
            if case .word(let bo)? = m.value(after: "BYTE_ORDER") { meas.bigEndian = bo == "MSB_FIRST" }
            meas.bitMask = uint(m.value(after: "BIT_MASK"))
            f.measurements.append(meas)
        }
        for c in module.all("COMPU_METHOD") {
            let a = c.args
            guard a.count >= 5, let name = str(a[0]), case .word(let k) = a[2] else { continue }
            var kind: A2LCompuMethod.Kind
            switch k {
            case "IDENTICAL": kind = .identical
            case "LINEAR":
                kind = .linear(a: num(c.value(after: "COEFFS_LINEAR")) ?? 1, b: num(c.value(after: "COEFFS_LINEAR", skip: 1)) ?? 0)
            case "RAT_FUNC":
                let co = (0..<6).map { num(c.value(after: "COEFFS", skip: $0)) ?? 0 }
                kind = .ratFunc(co)
            case "TAB_VERB": kind = .tabVerb(str(c.value(after: "COMPU_TAB_REF")) ?? "")
            default: kind = .other(k)
            }
            f.compu[name] = A2LCompuMethod(name: name, kind: kind, format: str(a[3]) ?? "", unit: (str(a[4]) ?? "").trimmingCharacters(in: .whitespaces))
        }
        for v in module.all("COMPU_VTAB") {
            let a = v.args
            guard a.count >= 4, let name = str(a[0]), let n = num(a[3]) else { continue }
            var m: [Int: String] = [:]
            var i = 4
            for _ in 0..<Int(n) where i + 1 < a.count {
                if let k = num(a[i]), let s = str(a[i + 1]) { m[Int(k)] = s }
                i += 2
            }
            f.vtabs[name] = m
        }

        for ifd in module.all("IF_DATA") {
            guard case .word(let kind)? = ifd.args.first else { continue }
            if kind.hasPrefix("XCP"), let can = ifd.find("XCP_ON_CAN").first {
                // the protocol layer of the CAN transport wins over the general one
                let pl = can.child("PROTOCOL_LAYER") ?? ifd.child("PROTOCOL_LAYER")
                let m = A2LCanID(raw: UInt32(truncatingIfNeeded: uint(can.value(after: "CAN_ID_MASTER")) ?? 0))
                let s = A2LCanID(raw: UInt32(truncatingIfNeeded: uint(can.value(after: "CAN_ID_SLAVE")) ?? 0))
                var cmds: [String] = []
                var seed: String? = nil
                if let pl {
                    for (i, t) in pl.args.enumerated() where t == .word("OPTIONAL_CMD") && i + 1 < pl.args.count {
                        if let c = str(pl.args[i + 1]) { cmds.append(c) }
                    }
                    seed = str(pl.value(after: "SEED_AND_KEY_EXTERNAL_FUNCTION"))
                }
                let info = XCPInfo(master: m, slave: s, bigEndian: pl?.args.contains(.word("BYTE_ORDER_MSB_FIRST")) ?? false,
                                   maxCTO: pl.flatMap { Int(num($0.args.count > 8 ? $0.args[8] : nil) ?? 8) } ?? 8,
                                   optionalCmds: cmds, seedKey: seed, canFD: can.child("CAN_FD") != nil)
                f.xcp = info
                if m.unusualBits || s.unusualBits {
                    f.notes.append(String(format: "CAN_ID_MASTER 0x%08X / CAN_ID_SLAVE 0x%08X have bit 30 set; only bit 31 marks an extended ID in XCP on CAN, so the IDs are taken as %@ / %@ – switch STD/EXT if the ECU uses something else.", m.raw, s.raw, m.text, s.text))
                }
                if info.canFD { f.notes.append("XCP_ON_CAN describes a CAN FD ECU (MAX_DLC 64, MAX_CTO \(info.maxCTO)); BusTap uses classic CAN frames (8 bytes).") }
                if !cmds.contains("SHORT_UPLOAD") { f.notes.append("SHORT_UPLOAD is not listed as optional command – BusTap falls back to SET_MTA + UPLOAD.") }
                if let seed { f.notes.append("Seed & key: \(seed) (Windows DLL, not available here) – works only if the ECU does not lock measuring.") }
            }
            if kind == "ASAP1B_CCP", let tp = ifd.find("TP_BLOB").first {
                let a = tp.args
                let cro = A2LCanID(raw: UInt32(truncatingIfNeeded: uint(a.count > 2 ? a[2] : nil) ?? 0))
                let dto = A2LCanID(raw: UInt32(truncatingIfNeeded: uint(a.count > 3 ? a[3] : nil) ?? 0))
                var cmds: [UInt8] = []
                for (i, t) in a.enumerated() where t == .word("OPTIONAL_CMD") && i + 1 < a.count {
                    if let c = uint(a[i + 1]) { cmds.append(UInt8(truncatingIfNeeded: c)) }
                }
                let seed = ifd.find("SEED_KEY").first.flatMap { str($0.args.first) }
                f.ccp = CCPInfo(cro: cro, dto: dto, station: UInt16(truncatingIfNeeded: uint(a.count > 4 ? a[4] : nil) ?? 0),
                                bigEndian: (uint(a.count > 5 ? a[5] : nil) ?? 1) == 1, optionalCmds: cmds, seedKey: seed)
                if !cmds.contains(0x0F) { f.notes.append("SHORT_UP (0x0F) is not listed as optional command – BusTap falls back to SET_MTA + UPLOAD.") }
                if let seed, !seed.isEmpty { f.notes.append("Seed & key: \(seed) (Windows DLL, not available here) – works only if the ECU does not lock measuring.") }
            }
        }
        return f
    }

    static func load(url: URL) throws -> A2LFile {
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return parse(text, fileName: url.lastPathComponent)
    }
}
