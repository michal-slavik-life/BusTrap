import Compression
import Foundation

// Trace files: Vector BLF, ASC, ASAM MDF4 (MF4.swift), PCAP / PCAPNG (SocketCAN link type), candump.
// All binary layouts are written byte by byte (little endian unless stated), never from Swift struct layout.

enum TraceError: LocalizedError {
    case unknownFormat, truncated(String), unsupported(String)
    var errorDescription: String? {
        switch self {
        case .unknownFormat: return "Unknown trace format (expected BLF, ASC, MF4, PCAP, PCAPNG or candump log)"
        case .truncated(let s): return "File is damaged or truncated (\(s))"
        case .unsupported(let s): return s
        }
    }
}

struct TraceLoad {
    var frames: [CANFrame]
    var format: String
    var skipped = 0            // remote frames and other records BusTap cannot show
    var notes: [String] = []
}

/// Little-endian writer.
struct ByteWriter {
    var b: [UInt8] = []
    var count: Int { b.count }
    mutating func u8(_ v: UInt8) { b.append(v) }
    mutating func u16(_ v: UInt16) { b += [UInt8(v & 0xFF), UInt8(v >> 8)] }
    mutating func u32(_ v: UInt32) { for i in 0..<4 { b.append(UInt8(v >> (8 * UInt32(i)) & 0xFF)) } }
    mutating func u64(_ v: UInt64) { for i in 0..<8 { b.append(UInt8(v >> (8 * UInt64(i)) & 0xFF)) } }
    mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
    mutating func f64(_ v: Double) { u64(v.bitPattern) }
    mutating func u32be(_ v: UInt32) { b += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    mutating func bytes(_ x: [UInt8]) { b += x }
    mutating func ascii(_ s: String) { b += Array(s.utf8) }
    mutating func zeros(_ n: Int) { if n > 0 { b += Array(repeating: 0, count: n) } }
    mutating func align(_ n: Int) { zeros((n - b.count % n) % n) }
    mutating func setU32(_ at: Int, _ v: UInt32) { for i in 0..<4 { b[at + i] = UInt8(v >> (8 * UInt32(i)) & 0xFF) } }
    mutating func setU64(_ at: Int, _ v: UInt64) { for i in 0..<8 { b[at + i] = UInt8(v >> (8 * UInt64(i)) & 0xFF) } }
}

/// Bounds-checked reader; `big` switches multi-byte reads to big endian.
struct ByteReader {
    let b: [UInt8]
    var big = false
    init(_ b: [UInt8], big: Bool = false) { self.b = b; self.big = big }
    func has(_ o: Int, _ n: Int) -> Bool { o >= 0 && n >= 0 && o + n <= b.count }
    func u8(_ o: Int) throws -> UInt8 { guard has(o, 1) else { throw TraceError.truncated("offset \(o)") }; return b[o] }
    func uint(_ o: Int, _ n: Int) throws -> UInt64 {
        guard has(o, n) else { throw TraceError.truncated("offset \(o)") }
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(b[o + (big ? n - 1 - i : i)]) << (8 * UInt64(i)) }
        return v
    }
    func u16(_ o: Int) throws -> UInt16 { UInt16(try uint(o, 2)) }
    func u32(_ o: Int) throws -> UInt32 { UInt32(try uint(o, 4)) }
    func u64(_ o: Int) throws -> UInt64 { try uint(o, 8) }
    func f64(_ o: Int) throws -> Double { Double(bitPattern: try uint(o, 8)) }
    func slice(_ o: Int, _ n: Int) throws -> [UInt8] {
        guard has(o, n) else { throw TraceError.truncated("offset \(o)+\(n)") }
        return Array(b[o..<o + n])
    }
    func ascii(_ o: Int, _ n: Int) -> String { has(o, n) ? String(decoding: b[o..<o + n], as: UTF8.self) : "" }
}

/// zlib (RFC 1950) on top of Apple's raw-deflate codec.
enum Zlib {
    static func adler32(_ d: [UInt8]) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        var i = 0
        while i < d.count {
            let end = min(i + 5552, d.count)
            while i < end { a += UInt32(d[i]); b += a; i += 1 }
            a %= 65521; b %= 65521
        }
        return b << 16 | a
    }

    static func compress(_ src: [UInt8]) -> [UInt8] {
        guard !src.isEmpty else { return [0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01] }
        let cap = src.count + src.count / 8 + 1024
        var out = [UInt8](repeating: 0, count: cap)
        let n = src.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                compression_encode_buffer(o.baseAddress!, cap, s.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        var w = ByteWriter()
        w.bytes([0x78, 0x9C])
        w.bytes(Array(out.prefix(n)))
        w.u32be(adler32(src))
        return w.b
    }

    /// `expected` = uncompressed size (BLF containers and MDF DZ blocks store it).
    static func decompress(_ src: [UInt8], expected: Int) throws -> [UInt8] {
        var s = src[...]
        if s.count >= 2, s[s.startIndex] & 0x0F == 8, (UInt16(s[s.startIndex]) << 8 | UInt16(s[s.startIndex + 1])) % 31 == 0 {
            s = s.dropFirst(2)
        }
        guard expected > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: expected)
        let body = Array(s)
        let n = body.withUnsafeBufferPointer { sp in
            out.withUnsafeMutableBufferPointer { op in
                compression_decode_buffer(op.baseAddress!, expected, sp.baseAddress!, body.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { throw TraceError.truncated("compressed block") }
        return n == expected ? out : Array(out.prefix(n))
    }
}

enum TraceFile {
    static func load(_ url: URL) throws -> TraceLoad {
        let d = [UInt8](try Data(contentsOf: url))
        let head = d.prefix(8)
        if head.starts(with: Array("LOGG".utf8)) { return try BLFFormat.parse(d) }
        if head.starts(with: Array("MDF     ".utf8)) { return try MF4Format.parse(d) }
        if head.starts(with: [0x0A, 0x0D, 0x0D, 0x0A]) { return try PCAPFormat.parseNG(d) }
        if d.count >= 4 {
            let m = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
            if [0xA1B2C3D4, 0xD4C3B2A1, 0xA1B23C4D, 0x4D3CB2A1].contains(m) { return try PCAPFormat.parse(d) }
        }
        let text = String(decoding: d, as: UTF8.self)
        if let r = ASCImport.parse(text), !r.frames.isEmpty { return r }
        if let r = CandumpImport.parse(text), !r.frames.isEmpty { return r }
        throw TraceError.unknownFormat
    }

    /// CAN FD length → DLC code and back.
    static let fdLengths = [0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64]
    static func dlc(_ len: Int) -> UInt8 { UInt8(fdLengths.firstIndex { $0 >= len } ?? 15) }
    static func length(_ dlc: Int) -> Int { fdLengths[max(0, min(15, dlc))] }

    static func sorted(_ frames: [CANFrame]) -> [CANFrame] {
        frames.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }
}

// MARK: - Vector BLF

/// Binary Logging Format as written by CANoe / CANalyzer. Layout and constants follow python-can's blf.py
/// (the reference used by most third-party tools): CAN_MESSAGE (1), CAN_MESSAGE2 (86), CAN_ERROR_EXT (73),
/// CAN_FD_MESSAGE (100), CAN_FD_MESSAGE_64 (101), zlib LOG_CONTAINER (10).
enum BLFFormat {
    static let headerSize = 144
    static let containerMax = 128 * 1024

    static func systemTime(_ t: Double?) -> [UInt16] {
        guard let t, t > 631_152_000 else { return Array(repeating: 0, count: 8) }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let ms = (t * 1000).rounded() / 1000
        let c = cal.dateComponents([.year, .month, .weekday, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: ms))
        let milli = Int((ms * 1000).truncatingRemainder(dividingBy: 1000))
        return [c.year!, c.month!, c.weekday! - 1, c.day!, c.hour!, c.minute!, c.second!, milli].map { UInt16($0) }
    }

    static func epoch(_ st: [UInt16]) -> Double? {
        guard st.count == 8, st[0] > 1980 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = DateComponents(year: Int(st[0]), month: Int(st[1]), day: Int(st[3]), hour: Int(st[4]), minute: Int(st[5]), second: Int(st[6]))
        return cal.date(from: c).map { $0.timeIntervalSince1970 + Double(st[7]) / 1000 }
    }

    static func render(_ frames: [CANFrame]) -> Data {
        let sorted = TraceFile.sorted(frames)
        let start = sorted.first.map { (($0.time * 1000).rounded(.down)) / 1000 }
        var objects = ByteWriter()
        var count: UInt32 = 0
        for f in sorted {
            let ch = UInt16(f.channel) + 1                     // BLF channels are 1-based
            let id = f.id | (f.ext ? 0x8000_0000 : 0)
            var body = ByteWriter()
            let type: UInt32
            if f.isError {
                type = 73
                body.u16(ch); body.u16(0); body.u32(0); body.u8(0); body.u8(0); body.u8(0); body.u8(0)
                body.u32(0); body.u32(0); body.u16(0); body.zeros(2); body.zeros(8)
            } else if f.fd {
                type = 100
                body.u16(ch); body.u8(f.isTx ? 1 : 0); body.u8(TraceFile.dlc(f.data.count)); body.u32(id)
                body.u32(0); body.u8(0); body.u8(1 | (f.brs ? 2 : 0)); body.u8(UInt8(f.data.count)); body.zeros(5)
                body.bytes(f.data); body.zeros(64 - f.data.count)
            } else {
                type = 1
                body.u16(ch); body.u8(f.isTx ? 1 : 0); body.u8(UInt8(f.data.count)); body.u32(id)
                body.bytes(f.data); body.zeros(8 - f.data.count)
            }
            let ts = UInt64(max(0, ((f.time - (start ?? f.time)) * 1e9).rounded()))
            objects.ascii("LOBJ"); objects.u16(32); objects.u16(1); objects.u32(UInt32(32 + body.count)); objects.u32(type)
            objects.u32(2); objects.u16(0); objects.u16(0); objects.u64(ts)   // flags 2 = timestamps in ns
            objects.bytes(body.b)
            objects.zeros(body.count % 4)
            count += 1
        }
        var out = ByteWriter()
        out.zeros(headerSize)
        var uncompressed = UInt64(headerSize)
        var i = 0
        while i < objects.count {
            let chunk = Array(objects.b[i..<min(i + containerMax, objects.count)])
            i += chunk.count
            let z = Zlib.compress(chunk)
            let size = 16 + 16 + z.count
            out.ascii("LOBJ"); out.u16(16); out.u16(1); out.u32(UInt32(size)); out.u32(10)
            out.u16(2); out.zeros(6); out.u32(UInt32(chunk.count)); out.zeros(4)   // method 2 = zlib
            out.bytes(z)
            out.zeros(size % 4)
            uncompressed += UInt64(32 + chunk.count)
        }
        var h = ByteWriter()
        h.ascii("LOGG"); h.u32(UInt32(headerSize)); h.u8(0)
        for v: UInt8 in [0, 0, 0, 2, 6, 8, 1] { h.u8(v) }                      // application / binlog version
        h.u64(UInt64(out.count)); h.u64(uncompressed); h.u32(count); h.u32(0)
        for v in systemTime(start) { h.u16(v) }
        for v in systemTime(sorted.last?.time) { h.u16(v) }
        out.b.replaceSubrange(0..<h.count, with: h.b)
        return Data(out.b)
    }

    static func parse(_ d: [UInt8]) throws -> TraceLoad {
        let r = ByteReader(d)
        let hsize = Int(try r.u32(4))
        let start = epoch(try (0..<8).map { try r.u16(40 + 2 * $0) }) ?? 0
        // 1) unpack all containers into one stream (objects may span containers)
        var stream: [UInt8] = []
        var pos = hsize
        while r.has(pos, 16) {
            guard r.ascii(pos, 4) == "LOBJ" else {
                if let n = (pos + 1..<min(pos + 8, d.count - 3)).first(where: { r.ascii($0, 4) == "LOBJ" }) { pos = n; continue }
                break
            }
            let size = Int(try r.u32(pos + 8)), type = try r.u32(pos + 12)
            guard size >= 16, r.has(pos, size) else { break }
            if type == 10 {
                let hs = Int(try r.u16(pos + 4))
                let method = try r.u16(pos + hs), usize = Int(try r.u32(pos + hs + 8))
                let data = try r.slice(pos + hs + 16, size - hs - 16)
                switch method {
                case 0: stream += data
                case 2: stream += try Zlib.decompress(data, expected: usize)
                default: throw TraceError.unsupported("BLF container compression \(method) is not supported")
                }
            } else {
                stream += try r.slice(pos, size)
            }
            pos += size + size % 4
        }
        // 2) objects
        let s = ByteReader(stream)
        var out = TraceLoad(frames: [], format: "Vector BLF")
        var p = 0
        while s.has(p, 16) {
            if s.ascii(p, 4) != "LOBJ" {
                guard let n = (p + 1..<min(p + 8, stream.count - 3)).first(where: { s.ascii($0, 4) == "LOBJ" }) else { break }
                p = n
            }
            let hs = Int(try s.u16(p + 4)), ver = try s.u16(p + 6), size = Int(try s.u32(p + 8)), type = try s.u32(p + 12)
            guard size >= 16, s.has(p, size) else { break }
            defer { p += size }
            let flags: UInt32, ts: UInt64
            switch ver {
            case 1: flags = try s.u32(p + 16); ts = try s.u64(p + 24)
            case 2: flags = try s.u32(p + 16); ts = try s.u64(p + 24)
            default: out.skipped += 1; continue
            }
            let time = start + Double(ts) * (flags == 1 ? 1e-5 : 1e-9)
            let o = p + hs
            func frame(_ ch: Int, _ id: UInt32, tx: Bool, data: [UInt8], fd: Bool = false, brs: Bool = false, error: Bool = false) -> CANFrame {
                CANFrame(channel: UInt8(clamping: max(ch - 1, 0)), isTx: tx, time: time, id: id & 0x1FFF_FFFF,
                         ext: id & 0x8000_0000 != 0, fd: fd, brs: brs, isError: error, data: data)
            }
            switch type {
            case 1, 86:
                let ch = Int(try s.u16(o)), fl = try s.u8(o + 2), dlc = Int(try s.u8(o + 3)), id = try s.u32(o + 4)
                if fl & 0x80 != 0 { out.skipped += 1; continue }                        // remote frame
                out.frames.append(frame(ch, id, tx: fl & 1 != 0, data: try s.slice(o + 8, min(dlc, 8))))
            case 73:
                let ch = Int(try s.u16(o))
                out.frames.append(frame(ch, 0, tx: false, data: [], error: true))
            case 100:
                let ch = Int(try s.u16(o)), fl = try s.u8(o + 2), id = try s.u32(o + 4)
                let fdf = try s.u8(o + 13), valid = Int(try s.u8(o + 14))
                if fl & 0x80 != 0 { out.skipped += 1; continue }
                out.frames.append(frame(ch, id, tx: fl & 1 != 0, data: try s.slice(o + 20, min(valid, 64)),
                                        fd: fdf & 1 != 0, brs: fdf & 2 != 0))
            case 101:
                let ch = Int(try s.u8(o)), valid = Int(try s.u8(o + 2)), id = try s.u32(o + 4)
                let fl = try s.u32(o + 12), dir = try s.u8(o + 34), extOff = Int(try s.u8(o + 35))
                if fl & 0x10 != 0 { out.skipped += 1; continue }
                let avail = max(0, (extOff == 0 ? size : extOff) - hs - 40)
                var data = try s.slice(o + 40, min(valid, avail, 64))
                if data.count < valid { data += Array(repeating: 0, count: min(valid, 64) - data.count) }
                out.frames.append(frame(ch, id, tx: dir != 0, data: data, fd: fl & 0x1000 != 0, brs: fl & 0x2000 != 0))
            default:
                if type != 10 { out.skipped += 1 }
            }
        }
        return out
    }
}

// MARK: - PCAP / PCAPNG

/// LINKTYPE_CAN_SOCKETCAN (227): 8-byte header with the CAN ID in network byte order (EFF/RTR/ERR flags in the
/// top bits), length, FD flags, then the data. PCAPNG keeps one interface per channel and the direction.
enum PCAPFormat {
    static let linkType: UInt16 = 227
    static let notSent = "not sent"
    static let eff: UInt32 = 0x8000_0000, rtr: UInt32 = 0x4000_0000, err: UInt32 = 0x2000_0000

    static func packet(_ f: CANFrame) -> [UInt8] {
        var w = ByteWriter()
        let id = f.isError ? (err | (f.id & 0x1FFF_FFFF)) : (f.id | (f.ext ? eff : 0))
        w.u32be(id)
        if f.fd {
            w.u8(UInt8(f.data.count)); w.u8(0x04 | (f.brs ? 0x01 : 0)); w.u8(0); w.u8(0)
            w.bytes(f.data); w.zeros(64 - f.data.count)                    // CANFD_MTU = 72
        } else {
            let data = f.isError ? Array(repeating: 0, count: 8) : f.data
            w.u8(UInt8(data.count)); w.u8(0); w.u8(0); w.u8(0)
            w.bytes(data); w.zeros(8 - data.count)                          // CAN_MTU = 16
        }
        return w.b
    }

    static func frame(_ p: [UInt8], time: Double, channel: Int, tx: Bool) -> CANFrame? {
        guard p.count >= 8 else { return nil }
        let r = ByteReader(p, big: true)
        guard let raw = try? r.u32(0) else { return nil }
        if raw & rtr != 0 && raw & err == 0 { return nil }
        let len = Int(p[4])
        let fd = p.count > 16 || p[5] & 0x04 != 0
        let data = Array(p[8..<min(p.count, 8 + min(len, fd ? 64 : 8))])
        if raw & err != 0 {
            return CANFrame(channel: UInt8(clamping: channel), time: time, id: raw & 0x1FFF_FFFF, ext: false, isError: true, data: [])
        }
        return CANFrame(channel: UInt8(clamping: channel), isTx: tx, time: time, id: raw & (raw & eff != 0 ? 0x1FFF_FFFF : 0x7FF),
                        ext: raw & eff != 0, fd: fd, brs: fd && p[5] & 0x01 != 0, data: data)
    }

    /// Classic pcap: one link, no channel and no direction (everything reads back as CH1 Rx).
    static func render(_ frames: [CANFrame]) -> Data {
        var w = ByteWriter()
        w.u32(0xA1B2_3C4D); w.u16(2); w.u16(4); w.u32(0); w.u32(0); w.u32(65535); w.u32(UInt32(linkType))   // ns timestamps
        for f in TraceFile.sorted(frames) {
            let p = packet(f)
            let ns = UInt64(max(0, (f.time * 1e9).rounded()))
            w.u32(UInt32(ns / 1_000_000_000)); w.u32(UInt32(ns % 1_000_000_000)); w.u32(UInt32(p.count)); w.u32(UInt32(p.count))
            w.bytes(p)
        }
        return Data(w.b)
    }

    static func renderNG(_ frames: [CANFrame]) -> Data {
        var w = ByteWriter()
        func block(_ type: UInt32, _ body: [UInt8]) {
            let len = UInt32(12 + body.count)
            w.u32(type); w.u32(len); w.bytes(body); w.u32(len)
        }
        func option(_ o: inout ByteWriter, _ code: UInt16, _ v: [UInt8]) {
            o.u16(code); o.u16(UInt16(v.count)); o.bytes(v); o.align(4)
        }
        var shb = ByteWriter()
        shb.u32(0x1A2B_3C4D); shb.u16(1); shb.u16(0); shb.u64(UInt64.max)
        option(&shb, 4, Array("BusTap \(AppVersion.string)".utf8))               // shb_userappl
        shb.u32(0)
        block(0x0A0D_0D0A, shb.b)
        let sorted = TraceFile.sorted(frames)
        var iface: [UInt8: UInt32] = [:]
        for ch in Set(sorted.map(\.channel)).sorted() {
            iface[ch] = UInt32(iface.count)
            var idb = ByteWriter()
            idb.u16(linkType); idb.u16(0); idb.u32(65535)
            option(&idb, 2, Array("vcan\(ch)".utf8))                              // if_name
            option(&idb, 3, Array("Vector CH\(Int(ch) + 1)".utf8))                // if_description
            option(&idb, 9, [9])                                                  // if_tsresol: ns
            idb.u32(0)
            block(1, idb.b)
        }
        for f in sorted {
            let p = packet(f)
            let ns = UInt64(max(0, (f.time * 1e9).rounded()))
            var epb = ByteWriter()
            epb.u32(iface[f.channel] ?? 0); epb.u32(UInt32(ns >> 32)); epb.u32(UInt32(ns & 0xFFFF_FFFF))
            epb.u32(UInt32(p.count)); epb.u32(UInt32(p.count)); epb.bytes(p); epb.align(4)
            var fl = ByteWriter(); fl.u32(f.isTx ? 2 : 1)                         // epb_flags: 1 inbound, 2 outbound
            option(&epb, 2, fl.b)
            if f.notOnBus {                                                       // opt_comment: shown by Wireshark
                option(&epb, 1, Array("\(notSent): CH\(Int(f.channel) + 1) was not connected to the hardware".utf8))
            }
            epb.u32(0)
            block(6, epb.b)
        }
        return Data(w.b)
    }

    static func parse(_ d: [UInt8]) throws -> TraceLoad {
        let magic = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
        let big = magic == 0xD4C3_B2A1 || magic == 0x4D3C_B2A1
        let nano = magic == 0xA1B2_3C4D || magic == 0x4D3C_B2A1
        let r = ByteReader(d, big: big)
        let lt = try r.u32(20) & 0x0FFF_FFFF
        guard lt == UInt32(linkType) else { throw TraceError.unsupported("PCAP link type \(lt) is not SocketCAN (227)") }
        var out = TraceLoad(frames: [], format: "PCAP", notes: ["PCAP has no channel or direction: all frames shown as CH1 Rx"])
        var p = 24
        while r.has(p, 16) {
            let sec = Double(try r.u32(p)), frac = Double(try r.u32(p + 4)), incl = Int(try r.u32(p + 8))
            guard r.has(p + 16, incl) else { break }
            if let f = frame(try r.slice(p + 16, incl), time: sec + frac * (nano ? 1e-9 : 1e-6), channel: 0, tx: false) {
                out.frames.append(f)
            } else { out.skipped += 1 }
            p += 16 + incl
        }
        return out
    }

    static func parseNG(_ d: [UInt8]) throws -> TraceLoad {
        var out = TraceLoad(frames: [], format: "PCAPNG")
        struct Iface { var link: UInt16; var res: Double; var channel: Int }
        var ifaces: [Iface] = []
        var big = false
        var p = 0
        while p + 12 <= d.count {
            var r = ByteReader(d, big: big)
            let type = try r.u32(p)
            if type == 0x0A0D_0D0A {
                let bom = ByteReader(d).u32
                big = (try bom(p + 8)) != 0x1A2B_3C4D
                r = ByteReader(d, big: big)
                ifaces = []
            }
            let len = Int(try r.u32(p + 4))
            guard len >= 12, r.has(p, len) else { break }
            let body = p + 8, end = p + len - 4
            func options(_ from: Int) -> [(UInt16, [UInt8])] {
                var o = from, res: [(UInt16, [UInt8])] = []
                while o + 4 <= end, let code = try? r.u16(o), let l = try? r.u16(o + 2), code != 0 {
                    res.append((code, (try? r.slice(o + 4, Int(l))) ?? []))
                    o += 4 + (Int(l) + 3) / 4 * 4
                }
                return res
            }
            switch type {
            case 1:
                var res = 1e-6
                var name = ""
                for (c, v) in options(body + 8) {
                    if c == 9, let x = v.first { res = x & 0x80 != 0 ? pow(2, -Double(x & 0x7F)) : pow(10, -Double(x)) }
                    if c == 2 { name = String(decoding: v, as: UTF8.self) }
                }
                ifaces.append(Iface(link: try r.u16(body), res: res, channel: channelNumber(name) ?? ifaces.count))
            case 6:
                let i = Int(try r.u32(body))
                guard i < ifaces.count, ifaces[i].link == linkType else { out.skipped += 1; break }
                let ts = UInt64(try r.u32(body + 4)) << 32 | UInt64(try r.u32(body + 8))
                let cap = Int(try r.u32(body + 12))
                let pkt = try r.slice(body + 20, cap)
                var tx = false, red = false
                for (c, v) in options(body + 20 + (cap + 3) / 4 * 4) {
                    if c == 2 && v.count == 4 { tx = ((try? ByteReader(v, big: big).u32(0)) ?? 0) & 3 == 2 }
                    if c == 1 && String(decoding: v, as: UTF8.self).hasPrefix(notSent) { red = true }
                }
                if var f = frame(pkt, time: Double(ts) * ifaces[i].res, channel: ifaces[i].channel, tx: tx) {
                    f.notOnBus = red && f.isTx
                    out.frames.append(f)
                }
                else { out.skipped += 1 }
            case 3:
                out.skipped += 1                                                // simple packet: no timestamp
            default: break
            }
            p += len
        }
        return out
    }

    /// "vcan2" / "can2" → 2, "CH3" / "Vector CH3" → 2.
    static func channelNumber(_ name: String) -> Int? {
        let n = name.lowercased()
        if let r = n.range(of: #"ch\s*(\d+)"#, options: .regularExpression), let v = Int(n[r].filter(\.isNumber)), v > 0 { return v - 1 }
        if let r = n.range(of: #"can(\d+)$"#, options: .regularExpression), let v = Int(n[r].filter(\.isNumber)) { return v }
        return nil
    }
}

// MARK: - ASC / candump import

enum ASCImport {
    static func date(_ s: String) -> Double? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        let t = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for fmt in ["EEE MMM d hh:mm:ss.SSS a yyyy", "EEE MMM d HH:mm:ss.SSS yyyy", "EEE MMM d hh:mm:ss a yyyy", "EEE MMM d HH:mm:ss yyyy"] {
            f.dateFormat = fmt
            if let d = f.date(from: t) { return d.timeIntervalSince1970 }
        }
        return nil
    }

    static func parse(_ text: String) -> TraceLoad? {
        var out = TraceLoad(frames: [], format: "Vector ASC")
        var base = 16, relative = false, start: Double? = nil, last = 0.0, sawHeader = false, trigger = false
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            let low = t.lowercased()
            if low.hasPrefix("date ") { if !trigger { start = date(String(t.dropFirst(5))) }; sawHeader = true; continue }
            if low.hasPrefix("begin triggerblock") {                    // the measurement start; the date line may be the save time
                if let d = date(String(t.dropFirst(18))) { start = d; trigger = true; last = 0 }
                continue
            }
            if low.hasPrefix("base ") {
                let k = low.split(separator: " ", omittingEmptySubsequences: true)
                if k.count > 1 { base = k[1] == "dec" ? 10 : 16 }
                if let i = k.firstIndex(of: "timestamps"), i + 1 < k.count { relative = k[i + 1] == "relative" }
                sawHeader = true; continue
            }
            if t.hasPrefix("//") || t.isEmpty { continue }
            let k = t.split(whereSeparator: \.isWhitespace).map(String.init)
            guard k.count >= 3, let ts = Double(k[0]) else { continue }
            let time = relative ? last + ts : ts
            last = time
            let abs = (start ?? 0) + time
            func id(_ s: String) -> (UInt32, Bool)? {
                let ext = s.lowercased().hasSuffix("x")
                guard let v = UInt32(ext ? String(s.dropLast()) : s, radix: base) else { return nil }
                return (v, ext || v > 0x7FF)
            }
            if k[1] == "CANFD" {
                guard k.count >= 5, let ch = Int(k[2]) else { continue }
                if k[3].lowercased() == "errorframe" || k[4].lowercased() == "errorframe" {
                    out.frames.append(CANFrame(channel: UInt8(clamping: ch - 1), time: abs, id: 0, ext: false, isError: true, data: []))
                    continue
                }
                guard let (cid, ext) = id(k[4]) else { continue }
                var i = 5
                if i < k.count, Int(k[i]) == nil { i += 1 }                           // symbolic name
                guard i + 3 < k.count, let brs = Int(k[i]), let n = Int(k[i + 3]) else { continue }
                let bytes = k.dropFirst(i + 4).prefix(n).compactMap { UInt8($0, radix: base) }
                guard bytes.count == n else { continue }
                guard ["rx", "tx"].contains(k[3].lowercased()) else { out.skipped += 1; continue }
                out.frames.append(CANFrame(channel: UInt8(clamping: ch - 1), isTx: k[3].lowercased() == "tx", time: abs,
                                           id: cid, ext: ext, fd: true, brs: brs == 1, data: bytes))
            } else if let ch = Int(k[1]) {
                if k[2].lowercased() == "errorframe" {
                    out.frames.append(CANFrame(channel: UInt8(clamping: ch - 1), time: abs, id: 0, ext: false, isError: true, data: []))
                    continue
                }
                guard k.count >= 5, let (cid, ext) = id(k[2]) else { continue }
                let dir = k[3].lowercased()
                guard dir == "rx" || dir == "tx" else { out.skipped += 1; continue }       // e.g. TxRq (transmit request)
                if k[4].lowercased() == "r" { out.skipped += 1; continue }
                guard k[4].lowercased() == "d", k.count >= 6, let n = Int(k[5], radix: base) else { continue }
                let bytes = k.dropFirst(6).prefix(min(n, 8)).compactMap { UInt8($0, radix: base) }
                guard bytes.count == min(n, 8) else { continue }
                out.frames.append(CANFrame(channel: UInt8(clamping: ch - 1), isTx: dir.hasPrefix("tx"), time: abs,
                                           id: cid, ext: ext, data: bytes))
            }
        }
        if start == nil && !out.frames.isEmpty { out.notes.append("ASC has no date line: times start at 1970") }
        return sawHeader || !out.frames.isEmpty ? out : nil
    }
}

enum CandumpImport {
    static func parse(_ text: String) -> TraceLoad? {
        var out = TraceLoad(frames: [], format: "candump log", notes: ["candump logs have no direction: all frames shown as Rx"])
        for line in text.split(whereSeparator: \.isNewline) {
            let k = line.split(whereSeparator: \.isWhitespace)
            guard k.count >= 3, k[0].hasPrefix("("), let ts = Double(k[0].dropFirst().dropLast()) else { continue }
            let ch = PCAPFormat.channelNumber(String(k[1])) ?? 0
            let parts = k[2].components(separatedBy: "#")
            guard parts.count >= 2, let id = UInt32(parts[0], radix: 16) else { continue }
            let fd = parts.count >= 3 && parts[1].isEmpty
            var hex = fd ? parts[2] : parts[1]
            var brs = false
            if fd, let flag = hex.first?.hexDigitValue { brs = flag & 1 != 0; hex.removeFirst() }
            if hex.uppercased().hasPrefix("R") { out.skipped += 1; continue }
            var data: [UInt8] = []
            var it = hex.makeIterator()
            while let a = it.next(), let b = it.next(), let v = UInt8(String([a, b]), radix: 16) { data.append(v) }
            let isErr = id & 0x2000_0000 != 0 && parts[0].count == 8
            out.frames.append(CANFrame(channel: UInt8(clamping: ch), time: ts, id: isErr ? id & 0x1FFF_FFFF : id,
                                       ext: parts[0].count == 8, fd: fd, brs: brs, isError: isErr, data: isErr ? [] : data))
        }
        return out.frames.isEmpty ? nil : out
    }
}
