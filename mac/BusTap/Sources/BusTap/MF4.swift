import Foundation

/// ASAM MDF 4.1 with the ASAM bus-logging layout ("CAN_DataFrame" channel group), as used by CANoe, CANedge and asammdf.
/// Export: one data group, fixed-size records, uncompressed DT. Import: DT / DZ (deflate, transposed) / DL / HL,
/// record IDs, VLSD data bytes (SD blocks or 4.2 VLSC groups), CAN_DataFrame and CAN_ErrorFrame groups.
enum MF4Format {
    // record layout of the export
    static let recordSize = 88
    // offsets: 0 Timestamp f64 · 8 BusChannel · 9..12 ID (29 bit) · 13 IDE · 14 DLC · 15 DataLength
    //          16 bit0 Dir, bit1 EDL, bit2 BRS, bit3 ESI · 24..87 DataBytes

    private final class Writer {
        var w = ByteWriter()
        @discardableResult
        func block(_ id: String, links: [UInt64], data: [UInt8]) -> UInt64 {
            w.align(8)
            let at = UInt64(w.count)
            var d = data
            while (24 + 8 * links.count + d.count) % 8 != 0 { d.append(0) }
            w.ascii("##" + id); w.zeros(4); w.u64(UInt64(24 + 8 * links.count + d.count)); w.u64(UInt64(links.count))
            for l in links { w.u64(l) }
            w.bytes(d)
            return at
        }
        func link(_ block: UInt64, _ i: Int, _ v: UInt64) { w.setU64(Int(block) + 24 + 8 * i, v) }
        func text(_ s: String) -> UInt64 { block("TX", links: [], data: Array(s.utf8) + [0]) }
        func md(_ s: String) -> UInt64 { block("MD", links: [], data: Array(s.utf8) + [0]) }

        /// CN block; links: next, composition, name, source, conversion, data, unit, comment.
        func channel(_ name: String, type: UInt8 = 0, sync: UInt8 = 0, dataType: UInt8, byte: UInt32, bit: UInt8 = 0,
                     bits: UInt32, unit: String? = nil) -> UInt64 {
            let n = text(name)
            let u = unit.map { text($0) } ?? 0
            var d = ByteWriter()
            d.u8(type); d.u8(sync); d.u8(dataType); d.u8(bit); d.u32(byte); d.u32(bits); d.u32(0); d.u32(0)
            d.u8(0); d.u8(0); d.u16(0)
            for _ in 0..<6 { d.f64(0) }
            return block("CN", links: [0, 0, n, 0, 0, 0, u, 0], data: d.b)
        }
    }

    static func render(_ frames: [CANFrame]) -> Data {
        let sorted = TraceFile.sorted(frames).filter { !$0.isError }
        let start = sorted.first?.time ?? Date().timeIntervalSince1970
        let x = Writer()
        // ID block
        x.w.ascii("MDF     "); x.w.ascii("4.10    "); x.w.ascii("BusTap  "); x.w.zeros(4); x.w.u16(410); x.w.zeros(30)
        x.w.u16(0); x.w.u16(0)
        // HD: dg, fh, ch, at, ev, comment
        var hd = ByteWriter()
        hd.u64(UInt64(max(0, start * 1e9))); hd.i16(0); hd.i16(0); hd.u8(0); hd.u8(0); hd.u8(0); hd.u8(0); hd.f64(0); hd.f64(0)
        let hdAt = x.block("HD", links: [0, 0, 0, 0, 0, 0], data: hd.b)
        let fhComment = x.md("<FHcomment><TX>CAN trace exported by BusTap</TX><tool_id>BusTap</tool_id><tool_vendor>BusTap</tool_vendor>"
                             + "<tool_version>\(AppVersion.string)</tool_version></FHcomment>")
        var fh = ByteWriter()
        fh.u64(UInt64(Date().timeIntervalSince1970 * 1e9)); fh.i16(0); fh.i16(0); fh.u8(0); fh.zeros(3)
        let fhAt = x.block("FH", links: [0, fhComment], data: fh.b)
        x.link(hdAt, 1, fhAt)
        // source: CAN bus
        let siName = x.text("CAN"), siPath = x.text("CAN")
        var si = ByteWriter(); si.u8(2); si.u8(2); si.u8(0); si.zeros(5)           // type BUS, bus type CAN
        let siAt = x.block("SI", links: [siName, siPath, 0], data: si.b)
        // channels
        let ts = x.channel("Timestamp", type: 2, sync: 1, dataType: 4, byte: 0, bits: 64, unit: "s")
        let frame = x.channel("CAN_DataFrame", dataType: 10, byte: 8, bits: UInt32(recordSize - 8) * 8)
        let kids: [UInt64] = [
            x.channel("CAN_DataFrame.BusChannel", dataType: 0, byte: 8, bits: 8),
            x.channel("CAN_DataFrame.ID", dataType: 0, byte: 9, bits: 29),
            x.channel("CAN_DataFrame.IDE", dataType: 0, byte: 13, bits: 1),
            x.channel("CAN_DataFrame.DLC", dataType: 0, byte: 14, bits: 4),
            x.channel("CAN_DataFrame.DataLength", dataType: 0, byte: 15, bits: 8),
            x.channel("CAN_DataFrame.Dir", dataType: 0, byte: 16, bit: 0, bits: 1),
            x.channel("CAN_DataFrame.EDL", dataType: 0, byte: 16, bit: 1, bits: 1),
            x.channel("CAN_DataFrame.BRS", dataType: 0, byte: 16, bit: 2, bits: 1),
            x.channel("CAN_DataFrame.ESI", dataType: 0, byte: 16, bit: 3, bits: 1),
            x.channel("CAN_DataFrame.DataBytes", dataType: 10, byte: 24, bits: 64 * 8),
        ]
        x.link(ts, 0, frame)
        x.link(frame, 1, kids[0])
        for (a, b) in zip(kids, kids.dropFirst()) { x.link(a, 0, b) }
        // CG: next, cn, acq name, acq source, sr, comment
        let acq = x.text("CAN_DataFrame")
        var cg = ByteWriter()
        cg.u64(0); cg.u64(UInt64(sorted.count)); cg.u16(0x0002 | 0x0004); cg.u16(0x2E); cg.zeros(4)   // bus event, plain bus event
        cg.u32(UInt32(recordSize)); cg.u32(0)
        let cgAt = x.block("CG", links: [0, ts, acq, siAt, 0, 0], data: cg.b)
        // records
        var rec = ByteWriter()
        rec.b.reserveCapacity(sorted.count * recordSize)
        for f in sorted {
            let base = rec.count
            rec.f64(f.time - start)
            rec.u8(f.channel &+ 1)                                                // BusChannel is 1-based (CAN 1 = CH1)
            rec.u32(f.id & 0x1FFF_FFFF)
            rec.u8(f.ext ? 1 : 0)
            rec.u8(f.fd ? TraceFile.dlc(f.data.count) : UInt8(f.data.count))
            rec.u8(UInt8(f.data.count))
            rec.u8((f.isTx ? 1 : 0) | (f.fd ? 2 : 0) | (f.brs ? 4 : 0))
            rec.zeros(7)
            rec.bytes(f.data)
            rec.zeros(base + recordSize - rec.count)
        }
        let dtAt = x.block("DT", links: [], data: rec.b)
        var dg = ByteWriter(); dg.u8(0); dg.zeros(7)
        let dgAt = x.block("DG", links: [0, cgAt, dtAt, 0], data: dg.b)
        x.link(hdAt, 0, dgAt)
        return Data(x.w.b)
    }

    // MARK: import

    private struct Block {
        let id: String
        let links: [UInt64]
        let data: Int          // offset of the data section
        let length: Int
    }

    private struct Chan {
        var name: String
        var type: UInt8, dataType: UInt8, bitOffset: Int, byteOffset: Int, bits: Int
        var dataLink: UInt64
        var conv: (Double) -> Double = { $0 }
    }

    private struct Group {
        var recordID: UInt64
        var size: Int              // data + invalidation bytes (fixed records)
        var vlsd: Bool             // cg_flags bit 0: variable-length records with a UInt32 length prefix
        var at: UInt64
        var name: String
        var chans: [String: Chan] = [:]
        var master: Chan? = nil
    }

    static func parse(_ d: [UInt8]) throws -> TraceLoad {
        let r = ByteReader(d)
        let ver = Int(try r.u16(28))
        guard ver >= 400 else { throw TraceError.unsupported("MDF version \(ver / 100).\(ver % 100) is not supported (MDF 4 needed)") }

        func block(_ at: UInt64) throws -> Block {
            let o = Int(at)
            guard r.has(o, 24), r.ascii(o, 2) == "##" else { throw TraceError.truncated("MDF block at \(o)") }
            let len = Int(try r.u64(o + 8)), n = Int(try r.u64(o + 16))
            guard len >= 24 + 8 * n, r.has(o, len) else { throw TraceError.truncated("MDF block at \(o)") }
            return Block(id: r.ascii(o + 2, 2), links: try (0..<n).map { try r.u64(o + 24 + 8 * $0) }, data: o + 24 + 8 * n, length: len)
        }
        func text(_ at: UInt64) -> String {
            guard at != 0, let b = try? block(at), b.id == "TX" || b.id == "MD" else { return "" }
            let bytes = d[b.data..<(Int(at) + b.length)]
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        /// Concatenated payload of a DT/SD/RD block or a list of them (DL, HL, DZ).
        func payload(_ at: UInt64) throws -> [UInt8] {
            guard at != 0 else { return [] }
            let b = try block(at)
            switch b.id {
            case "DT", "SD", "RD", "DV":
                return try r.slice(b.data, Int(at) + b.length - b.data)
            case "DZ":
                let zipType = try r.u8(b.data + 2), param = Int(try r.u32(b.data + 4))
                let orgLen = Int(try r.u64(b.data + 8)), zLen = Int(try r.u64(b.data + 16))
                var raw = try Zlib.decompress(try r.slice(b.data + 24, zLen), expected: orgLen)
                if zipType == 1, param > 0 {                                       // transposition + deflate
                    let rows = orgLen / param, n = rows * param
                    var t = raw
                    for c in 0..<param { for row in 0..<rows { t[row * param + c] = raw[c * rows + row] } }
                    raw = Array(t[0..<n]) + Array(raw[n...])
                } else if zipType > 1 {
                    throw TraceError.unsupported("MDF compression \(zipType) is not supported")
                }
                return raw
            case "DL":
                var out: [UInt8] = []
                var cur: UInt64 = at
                while cur != 0 {
                    let l = try block(cur)
                    for x in l.links.dropFirst() { out += try payload(x) }
                    cur = l.links.first ?? 0
                }
                return out
            case "HL":
                return try payload(b.links.first ?? 0)
            default:
                throw TraceError.unsupported("MDF data block ##\(b.id) is not supported")
            }
        }
        func conversion(_ at: UInt64) -> (Double) -> Double {
            guard at != 0, let b = try? block(at), b.id == "CC", let t = try? r.u8(b.data) else { return { $0 } }
            if t == 1, let p1 = try? r.f64(b.data + 24), let p2 = try? r.f64(b.data + 32) { return { p1 + p2 * $0 } }
            return { $0 }
        }
        func channels(_ first: UInt64, prefix: String, into g: inout Group) throws {
            var at = first
            var guardCount = 0
            while at != 0 && guardCount < 10_000 {
                guardCount += 1
                let b = try block(at)
                guard b.id == "CN" else { break }
                var c = Chan(name: text(b.links[2]), type: try r.u8(b.data), dataType: try r.u8(b.data + 2),
                             bitOffset: Int(try r.u8(b.data + 3)), byteOffset: Int(try r.u32(b.data + 4)),
                             bits: Int(try r.u32(b.data + 8)), dataLink: b.links[5])
                c.conv = conversion(b.links[4])
                if !prefix.isEmpty && !c.name.contains(".") { c.name = prefix + "." + c.name }
                if c.type == 2 || c.type == 3 { g.master = c } else { g.chans[c.name] = c }
                if b.links[1] != 0, let comp = try? block(b.links[1]), comp.id == "CN" {
                    try channels(b.links[1], prefix: c.name, into: &g)
                }
                at = b.links[0]
            }
        }

        let hd = try block(64)
        let startNs = try r.u64(hd.data)
        var start = Double(startNs) / 1e9
        if try r.u8(hd.data + 12) & 0x03 == 0x01 {                // local time without offsets: shift to UTC
            start -= Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: start)))
        }
        var out = TraceLoad(frames: [], format: "ASAM MDF4")
        var dgAt = hd.links[0]
        var foundBus = false
        while dgAt != 0 {
            let dg = try block(dgAt)
            let recID = Int(try r.u8(dg.data))
            var groups: [Group] = []
            var cgAt = dg.links[1]
            while cgAt != 0 {
                let cg = try block(cgAt)
                let flags = try r.u16(cg.data + 16)
                var g = Group(recordID: try r.u64(cg.data), size: Int(try r.u32(cg.data + 24)) + Int(try r.u32(cg.data + 28)),
                              vlsd: flags & 1 != 0, at: cgAt, name: text(cg.links[2]))
                try channels(cg.links[1], prefix: "", into: &g)
                groups.append(g)
                cgAt = cg.links[0]
            }
            func kind(_ g: Group) -> String? {
                for k in ["CAN_DataFrame", "CAN_ErrorFrame", "CAN_RemoteFrame"] where g.chans[k] != nil || g.chans[k + ".ID"] != nil
                    || g.chans[k + ".BusChannel"] != nil { return k }
                return nil
            }
            guard groups.contains(where: { kind($0) != nil }) else { dgAt = dg.links[0]; continue }
            foundBus = true
            let data = try payload(dg.links[2])
            // split records per group (also collects VLSC streams)
            var records: [Int: [Int]] = [:]           // group index → record offsets (after the record ID)
            var vlsc: [UInt64: [UInt8]] = [:]         // CG address → stream of [len32][bytes]
            var p = 0
            while p < data.count {
                var gi = 0
                if recID > 0 {
                    guard p + recID <= data.count else { break }
                    var v: UInt64 = 0
                    for i in 0..<recID { v |= UInt64(data[p + i]) << (8 * UInt64(i)) }
                    guard let i = groups.firstIndex(where: { $0.recordID == v }) else { break }
                    gi = i; p += recID
                }
                if groups[gi].vlsd {
                    guard p + 4 <= data.count else { break }
                    let n = Int(UInt32(data[p]) | UInt32(data[p + 1]) << 8 | UInt32(data[p + 2]) << 16 | UInt32(data[p + 3]) << 24)
                    vlsc[groups[gi].at, default: []] += Array(data[p..<min(data.count, p + 4 + n)])
                    p += 4 + n
                } else {
                    records[gi, default: []].append(p)
                    p += groups[gi].size
                }
            }
            var sdCache: [UInt64: [UInt8]] = [:]
            func value(_ c: Chan, _ o: Int) -> UInt64? {
                let start = o + c.byteOffset
                let nbytes = (c.bitOffset + c.bits + 7) / 8
                guard c.bits <= 64, start + nbytes <= data.count else { return nil }
                var v: UInt64 = 0
                let be = c.dataType == 1 || c.dataType == 3 || c.dataType == 5
                for i in 0..<min(nbytes, 8) { v |= UInt64(data[start + (be ? nbytes - 1 - i : i)]) << (8 * UInt64(i)) }
                if !be { v >>= UInt64(c.bitOffset) }
                return c.bits >= 64 ? v : v & ((1 << UInt64(c.bits)) - 1)
            }
            for (gi, g) in groups.enumerated() {
                guard let k = kind(g), let offs = records[gi] else { continue }
                if k == "CAN_RemoteFrame" { out.skipped += offs.count; continue }
                func number(_ name: String, _ o: Int) -> Int? { g.chans[k + "." + name].flatMap { value($0, o) }.map { Int(truncatingIfNeeded: $0) } }
                func bytes(_ o: Int) throws -> [UInt8] {
                    guard let c = g.chans[k + ".DataBytes"] else { return [] }
                    if c.type == 1 {                                                   // VLSD: value = offset into the SD stream
                        guard let off = value(Chan(name: "", type: 0, dataType: 0, bitOffset: 0, byteOffset: c.byteOffset, bits: 64,
                                                   dataLink: 0), o) else { return [] }
                        let stream: [UInt8]
                        if let s = sdCache[c.dataLink] { stream = s } else {
                            let target = try block(c.dataLink)
                            stream = target.id == "CG" ? vlsc[c.dataLink] ?? [] : try payload(c.dataLink)
                            sdCache[c.dataLink] = stream
                        }
                        let i = Int(off)
                        guard i + 4 <= stream.count else { return [] }
                        let n = Int(UInt32(stream[i]) | UInt32(stream[i + 1]) << 8 | UInt32(stream[i + 2]) << 16 | UInt32(stream[i + 3]) << 24)
                        return Array(stream[(i + 4)..<min(stream.count, i + 4 + n)])
                    }
                    let s = o + c.byteOffset, n = c.bits / 8
                    guard s + n <= data.count else { return [] }
                    return Array(data[s..<s + n])
                }
                for o in offs {
                    var t = 0.0
                    if let m = g.master {
                        if m.dataType == 4 || m.dataType == 5, m.bits == 64, let v = value(m, o) { t = m.conv(Double(bitPattern: v)) }
                        else if m.dataType == 4, m.bits == 32, let v = value(m, o) { t = m.conv(Double(Float(bitPattern: UInt32(v)))) }
                        else if let v = value(m, o) { t = m.conv(Double(v)) }
                    }
                    let ch = number("BusChannel", o) ?? 1                       // raw for now, made 0-based at the end
                    if k == "CAN_ErrorFrame" {
                        out.frames.append(CANFrame(channel: UInt8(clamping: ch), time: start + t, id: 0, ext: false, isError: true, data: []))
                        continue
                    }
                    let rawID = number("ID", o) ?? 0
                    let ext = number("IDE", o).map { $0 != 0 } ?? (rawID & 0x8000_0000 != 0)
                    let fd = (number("EDL", o) ?? 0) != 0
                    var payloadBytes = try bytes(o)
                    let n = number("DataLength", o) ?? (fd ? TraceFile.length(number("DLC", o) ?? 0) : min(number("DLC", o) ?? 0, 8))
                    payloadBytes = Array(payloadBytes.prefix(min(n, 64)))
                    out.frames.append(CANFrame(channel: UInt8(clamping: ch), isTx: (number("Dir", o) ?? 0) == 1, time: start + t,
                                               id: UInt32(truncatingIfNeeded: rawID) & 0x1FFF_FFFF, ext: ext, fd: fd,
                                               brs: (number("BRS", o) ?? 0) != 0, data: payloadBytes))
                }
            }
            dgAt = dg.links[0]
        }
        // BusChannel is 1-based in CANoe / CANedge files; python-can writes 0-based ones (a 0 anywhere gives it away)
        if !out.frames.contains(where: { $0.channel == 0 }) {
            for i in out.frames.indices { out.frames[i].channel -= 1 }
        }
        guard foundBus else { throw TraceError.unsupported("MDF file has no CAN bus logging (CAN_DataFrame) group") }
        return out
    }
}
