import Foundation

/// XCP on CAN (ASAM MCD-1 XCP) and CCP 2.1: names for the tracer and a small polling master.
enum CalProto: String { case xcp = "XCP", ccp = "CCP" }

enum CalDecode {
    static let xcpCommands: [UInt8: String] = [
        0xFF: "CONNECT", 0xFE: "DISCONNECT", 0xFD: "GET_STATUS", 0xFC: "SYNCH", 0xFB: "GET_COMM_MODE_INFO", 0xFA: "GET_ID",
        0xF9: "SET_REQUEST", 0xF8: "GET_SEED", 0xF7: "UNLOCK", 0xF6: "SET_MTA", 0xF5: "UPLOAD", 0xF4: "SHORT_UPLOAD",
        0xF3: "BUILD_CHECKSUM", 0xF2: "TRANSPORT_LAYER_CMD", 0xF1: "USER_CMD", 0xF0: "DOWNLOAD", 0xEF: "DOWNLOAD_NEXT",
        0xEE: "DOWNLOAD_MAX", 0xED: "SHORT_DOWNLOAD", 0xEC: "MODIFY_BITS", 0xEB: "SET_CAL_PAGE", 0xEA: "GET_CAL_PAGE",
        0xE9: "GET_PAG_PROCESSOR_INFO", 0xE8: "GET_SEGMENT_INFO", 0xE7: "GET_PAGE_INFO", 0xE6: "SET_SEGMENT_MODE",
        0xE5: "GET_SEGMENT_MODE", 0xE4: "COPY_CAL_PAGE", 0xE3: "CLEAR_DAQ_LIST", 0xE2: "SET_DAQ_PTR", 0xE1: "WRITE_DAQ",
        0xE0: "SET_DAQ_LIST_MODE", 0xDF: "GET_DAQ_LIST_MODE", 0xDE: "START_STOP_DAQ_LIST", 0xDD: "START_STOP_SYNCH",
        0xDC: "GET_DAQ_CLOCK", 0xDB: "READ_DAQ", 0xDA: "GET_DAQ_PROCESSOR_INFO", 0xD9: "GET_DAQ_RESOLUTION_INFO",
        0xD8: "GET_DAQ_LIST_INFO", 0xD7: "GET_DAQ_EVENT_INFO", 0xD6: "FREE_DAQ", 0xD5: "ALLOC_DAQ", 0xD4: "ALLOC_ODT",
        0xD3: "ALLOC_ODT_ENTRY", 0xD2: "PROGRAM_START", 0xD1: "PROGRAM_CLEAR", 0xD0: "PROGRAM", 0xCF: "PROGRAM_RESET",
        0xCE: "GET_PGM_PROCESSOR_INFO", 0xCD: "GET_SECTOR_INFO", 0xCC: "PROGRAM_PREPARE", 0xCB: "PROGRAM_FORMAT",
        0xCA: "PROGRAM_NEXT", 0xC9: "PROGRAM_MAX", 0xC8: "PROGRAM_VERIFY", 0xC7: "WRITE_DAQ_MULTIPLE", 0xC0: "LEVEL_1_CMD",
    ]
    static let xcpErrors: [UInt8: String] = [
        0x00: "ERR_CMD_SYNCH", 0x10: "ERR_CMD_BUSY", 0x11: "ERR_DAQ_ACTIVE", 0x12: "ERR_PGM_ACTIVE", 0x20: "ERR_CMD_UNKNOWN",
        0x21: "ERR_CMD_SYNTAX", 0x22: "ERR_OUT_OF_RANGE", 0x23: "ERR_WRITE_PROTECTED", 0x24: "ERR_ACCESS_DENIED",
        0x25: "ERR_ACCESS_LOCKED", 0x26: "ERR_PAGE_NOT_VALID", 0x27: "ERR_MODE_NOT_VALID", 0x28: "ERR_SEGMENT_NOT_VALID",
        0x29: "ERR_SEQUENCE", 0x2A: "ERR_DAQ_CONFIG", 0x30: "ERR_MEMORY_OVERFLOW", 0x31: "ERR_GENERIC", 0x32: "ERR_VERIFY",
        0x33: "ERR_RESOURCE_TEMPORARY_NOT_ACCESSIBLE",
    ]
    static let ccpCommands: [UInt8: String] = [
        0x01: "CONNECT", 0x1B: "GET_CCP_VERSION", 0x17: "EXCHANGE_ID", 0x12: "GET_SEED", 0x13: "UNLOCK", 0x02: "SET_MTA",
        0x03: "DNLOAD", 0x23: "DNLOAD_6", 0x04: "UPLOAD", 0x0F: "SHORT_UP", 0x11: "SELECT_CAL_PAGE", 0x14: "GET_DAQ_SIZE",
        0x15: "SET_DAQ_PTR", 0x16: "WRITE_DAQ", 0x06: "START_STOP", 0x07: "DISCONNECT", 0x0C: "SET_S_STATUS",
        0x0D: "GET_S_STATUS", 0x0E: "BUILD_CHKSUM", 0x10: "CLEAR_MEMORY", 0x18: "PROGRAM", 0x22: "PROGRAM_6", 0x19: "MOVE",
        0x05: "TEST", 0x09: "GET_ACTIVE_CAL_PAGE", 0x08: "START_STOP_ALL", 0x20: "DIAG_SERVICE", 0x21: "ACTION_SERVICE",
    ]
    static let ccpErrors: [UInt8: String] = [
        0x00: "ACKNOWLEDGE", 0x01: "DAQ_PROCESSOR_OVERLOAD", 0x10: "CMD_PROCESSOR_BUSY", 0x11: "DAQ_PROCESSOR_BUSY",
        0x12: "INTERNAL_TIMEOUT", 0x18: "KEY_REQUEST", 0x19: "SESSION_STATUS_REQUEST", 0x20: "COLD_START_REQUEST",
        0x21: "CAL_DATA_INIT_REQUEST", 0x22: "DAQ_LIST_INIT_REQUEST", 0x23: "CODE_UPDATE_REQUEST", 0x30: "UNKNOWN_COMMAND",
        0x31: "COMMAND_SYNTAX", 0x32: "PARAMETER_OUT_OF_RANGE", 0x33: "ACCESS_DENIED", 0x34: "OVERLOAD",
        0x35: "ACCESS_LOCKED", 0x36: "RESOURCE_NOT_AVAILABLE",
    ]

    static func hex(_ b: ArraySlice<UInt8>) -> String { b.map { String(format: "%02X", $0) }.joined(separator: " ") }

    static func address(_ b: ArraySlice<UInt8>, bigEndian: Bool) -> UInt32 {
        let x = bigEndian ? Array(b) : Array(b.reversed())
        return x.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// Master → slave frame.
    static func command(_ p: CalProto, _ d: [UInt8], bigEndian: Bool) -> String {
        guard let c = d.first else { return "\(p.rawValue) (empty)" }
        switch p {
        case .xcp:
            let name = xcpCommands[c] ?? String(format: "STIM / cmd 0x%02X", c)
            switch c {
            case 0xF4 where d.count >= 8:
                return "XCP SHORT_UPLOAD \(d[1]) B @ " + String(format: "0x%08X", address(d[4...7], bigEndian: bigEndian)) + (d[3] != 0 ? " ext \(d[3])" : "")
            case 0xF6 where d.count >= 8:
                return "XCP SET_MTA " + String(format: "0x%08X", address(d[4...7], bigEndian: bigEndian)) + (d[3] != 0 ? " ext \(d[3])" : "")
            case 0xF5 where d.count >= 2: return "XCP UPLOAD \(d[1]) B"
            case 0xFF where d.count >= 2: return "XCP CONNECT mode \(d[1])"
            default: return "XCP " + name
            }
        case .ccp:
            let name = ccpCommands[c] ?? String(format: "cmd 0x%02X", c)
            let ctr = d.count > 1 ? " ctr \(d[1])" : ""
            switch c {
            case 0x0F where d.count >= 8:
                return "CCP SHORT_UP \(d[2]) B @ " + String(format: "0x%08X", address(d[4...7], bigEndian: bigEndian)) + ctr
            case 0x02 where d.count >= 8:
                return "CCP SET_MTA " + String(format: "0x%08X", address(d[4...7], bigEndian: bigEndian)) + ctr
            case 0x04 where d.count >= 3: return "CCP UPLOAD \(d[2]) B" + ctr
            case 0x01 where d.count >= 4: return "CCP CONNECT station " + String(format: "0x%04X", UInt16(d[3]) << 8 | UInt16(d[2])) + ctr
            default: return "CCP " + name + ctr
            }
        }
    }

    /// Slave → master frame; `cmd` = the last master frame before it (for naming and value decoding).
    static func response(_ p: CalProto, _ d: [UInt8], cmd: [UInt8]?, value: (([UInt8], [UInt8]) -> String?)? = nil) -> String {
        guard let pid = d.first else { return "\(p.rawValue) (empty)" }
        switch p {
        case .xcp:
            let to = cmd.flatMap { $0.first }.map { " (" + (xcpCommands[$0] ?? String(format: "0x%02X", $0)) + ")" } ?? ""
            switch pid {
            case 0xFF:
                if let cmd, let v = value?(cmd, Array(d.dropFirst())) { return "XCP RES" + to + " " + v }
                return "XCP RES" + to + (d.count > 1 ? " " + hex(d[1...]) : "")
            case 0xFE: return "XCP ERR" + to + " " + (d.count > 1 ? xcpErrors[d[1]] ?? String(format: "0x%02X", d[1]) : "")
            case 0xFD: return "XCP EV" + (d.count > 1 ? String(format: " 0x%02X", d[1]) : "")
            case 0xFC: return "XCP SERV"
            default: return "XCP DAQ PID \(pid)"
            }
        case .ccp:
            switch pid {
            case 0xFF:
                let rc = d.count > 1 ? d[1] : 0
                let to = cmd.flatMap { $0.first }.map { " (" + (ccpCommands[$0] ?? String(format: "0x%02X", $0)) + ")" } ?? ""
                let rcs = rc == 0 ? "" : " " + (ccpErrors[rc] ?? String(format: "0x%02X", rc))
                if rc == 0, let cmd, d.count > 3, let v = value?(cmd, Array(d.dropFirst(3))) { return "CCP CRM" + to + " " + v }
                return "CCP CRM" + to + rcs + (d.count > 3 && rc == 0 ? " " + hex(d[3...]) : "")
            case 0xFE: return "CCP EVENT" + (d.count > 1 ? " " + (ccpErrors[d[1]] ?? String(format: "0x%02X", d[1])) : "")
            default: return "CCP DAQ PID \(pid)"
            }
        }
    }
}

/// What the master talks to and how values are decoded (taken from the A2L plus the user's ID choice).
struct CalTarget {
    var proto: CalProto
    var channel: Int
    var masterID: UInt32, masterExt: Bool
    var slaveID: UInt32, slaveExt: Bool
    var station: UInt16 = 0
    var protoBigEndian: Bool           // address byte order (XCP: until CONNECT tells otherwise)
    var modBigEndian: Bool?
}

/// One measurement as the master needs it.
struct CalItem {
    let m: A2LMeasurement
    let compu: A2LCompuMethod?
}

struct CalValue: Equatable {
    var raw: Double?
    var text: String
    var unit: String
    var time: Date
    var error: Bool = false
}

/// Routes received frames of the slave ID to the master without waiting for the 10 Hz table update.
final class CalRouter {
    private let lock = NSLock()
    private var match: (channel: UInt8, id: UInt32)? = nil
    private var handler: ((CANFrame) -> Void)? = nil

    func set(channel: Int, id: UInt32, handler: @escaping (CANFrame) -> Void) {
        lock.lock(); match = (UInt8(channel), id); self.handler = handler; lock.unlock()
    }
    func clear() { lock.lock(); match = nil; handler = nil; lock.unlock() }
    func feed(_ f: CANFrame) {
        lock.lock(); let m = match, h = handler; lock.unlock()
        if let m, let h, f.channel == m.channel, f.id == m.id, !f.isError { h(f) }
    }
}

/// Polling master: CONNECT, then reads every selected measurement with SHORT_UPLOAD (falls back to SET_MTA + UPLOAD),
/// repeats every `intervalMs`, DISCONNECT on stop. Runs on its own serial queue.
final class CalMaster {
    var send: (([UInt8]) -> Void)?                          // command frame (8 bytes) to put on the bus
    var onValue: ((String, CalValue) -> Void)?              // main queue
    var onStatus: ((String, Bool) -> Void)?                 // main queue (text, isError)

    let target: CalTarget
    let items: [CalItem]
    let intervalMs: Int
    let vtabs: [String: [Int: String]]
    let timeout: Double = 0.3                               // socketcand + TCP round trip, not the A2L T1
    private let q = DispatchQueue(label: "bustap.calmaster")
    private var running = false
    private var bigEndian: Bool
    private var useShort = true
    private var ctr: UInt8 = 0
    private var pending: (ctr: UInt8?, done: (Result<[UInt8], CalFailure>) -> Void)? = nil
    private var timer: DispatchWorkItem? = nil

    enum CalFailure: Error { case timeout, error(UInt8, String) }

    init(target: CalTarget, items: [CalItem], intervalMs: Int, vtabs: [String: [Int: String]]) {
        self.target = target; self.items = items; self.intervalMs = max(intervalMs, 10); self.vtabs = vtabs
        bigEndian = target.protoBigEndian
    }

    func start() { q.async { self.running = true; self.connect() } }

    func stop() {
        q.async {
            guard self.running else { return }
            self.running = false
            self.timer?.cancel(); self.pending = nil
            switch self.target.proto {
            case .xcp: self.raw([0xFE])
            case .ccp: self.raw([0x07, self.nextCtr(), 0x01, 0x00, UInt8(self.target.station & 0xFF), UInt8(self.target.station >> 8)])
            }
        }
    }

    /// Frame from the slave/DTO ID (any thread).
    func receive(_ f: CANFrame) { q.async { self.handle(f.data) } }

    // MARK: protocol

    private func connect() {
        status("\(target.proto.rawValue) CONNECT…")
        switch target.proto {
        case .xcp:
            request([0xFF, 0x00]) { r in
                switch r {
                case .success(let d):
                    // RES: RESOURCE, COMM_MODE_BASIC (bit 0: 1 = Motorola), MAX_CTO, MAX_DTO(2), versions
                    if d.count > 1 { self.bigEndian = d[1] & 0x01 != 0 }
                    self.status("XCP connected (byte order \(self.bigEndian ? "Motorola" : "Intel")\(d.count > 0 && d[0] & 0x04 != 0 ? ", DAQ" : ""))")
                    self.poll()
                case .failure(let e): self.fail("CONNECT", e)
                }
            }
        case .ccp:
            request([0x01, nextCtr(), UInt8(target.station & 0xFF), UInt8(target.station >> 8)]) { r in
                switch r {
                case .success: self.status(String(format: "CCP connected (station 0x%04X)", self.target.station)); self.poll()
                case .failure(let e): self.fail("CONNECT", e)
                }
            }
        }
    }

    private func poll() {
        guard running else { return }
        let started = Date()
        read(0) {
            guard self.running else { return }
            let wait = max(0, Double(self.intervalMs) / 1000 - Date().timeIntervalSince(started))
            self.q.asyncAfter(deadline: .now() + wait) { self.poll() }
        }
    }

    private func read(_ i: Int, then: @escaping () -> Void) {
        guard running else { return }
        guard i < items.count else { then(); return }
        let it = items[i]
        let n = it.m.type.size
        let maxShort = target.proto == .xcp ? 7 : 5
        guard n <= maxShort else {
            value(it, nil, "\(it.m.type.rawValue) longer than one CAN frame – not supported", error: true)
            read(i + 1, then: then); return
        }
        upload(it.m, n) { r in
            switch r {
            case .success(let d) where d.count >= n:
                var raw = it.m.type.decode(Array(d.prefix(n)), bigEndian: it.m.bigEndian ?? self.valueBigEndian)
                if let mask = it.m.bitMask, it.m.type.size <= 8 {
                    var u = UInt64(max(0, raw)) & mask
                    var sh = mask; while sh != 0 && sh & 1 == 0 { sh >>= 1; u >>= 1 }
                    raw = Double(u)
                }
                let ph = it.compu?.physical(raw, vtabs: self.vtabs) ?? (raw, String(raw))
                self.value(it, raw, ph.text, error: false)
            case .success: self.value(it, nil, "short response", error: true)
            case .failure(.error(let code, let name)) where self.isLocked(code):
                self.value(it, nil, name, error: true)
                self.status("ECU is locked (\(name)) – seed & key is needed, which BusTap cannot compute", error: true)
            case .failure(.error(_, let name)): self.value(it, nil, name, error: true)
            case .failure(.timeout): self.value(it, nil, "no response", error: true)
            }
            self.read(i + 1, then: then)
        }
    }

    private var valueBigEndian: Bool { target.proto == .xcp ? bigEndian : (target.modBigEndian ?? target.protoBigEndian) }

    private func isLocked(_ code: UInt8) -> Bool {
        target.proto == .xcp ? code == 0x25 : (code == 0x35 || code == 0x33 || code == 0x18)
    }

    private func upload(_ m: A2LMeasurement, _ n: Int, done: @escaping (Result<[UInt8], CalFailure>) -> Void) {
        let a = addr(m.address)
        switch target.proto {
        case .xcp:
            if useShort {
                request([0xF4, UInt8(n), 0x00, m.addressExtension] + a) { r in
                    if case .failure(let e) = r, self.shortUnsupported(e) {
                        self.useShort = false
                        self.status("SHORT_UPLOAD not answered – using SET_MTA + UPLOAD")
                        self.upload(m, n, done: done)
                    } else { done(r) }
                }
            } else {
                request([0xF6, 0x00, 0x00, m.addressExtension] + a) { r in
                    if case .failure(let e) = r { done(.failure(e)); return }
                    self.request([0xF5, UInt8(n)], done: done)
                }
            }
        case .ccp:
            if useShort {
                request([0x0F, nextCtr(), UInt8(n), m.addressExtension] + a) { r in
                    if case .failure(let e) = r, self.shortUnsupported(e) {
                        self.useShort = false
                        self.status("SHORT_UP not answered – using SET_MTA + UPLOAD")
                        self.upload(m, n, done: done)
                    } else { done(r) }
                }
            } else {
                request([0x02, nextCtr(), 0x00, m.addressExtension] + a) { r in
                    if case .failure(let e) = r { done(.failure(e)); return }
                    self.request([0x04, self.nextCtr(), UInt8(n)], done: done)
                }
            }
        }
    }

    private func shortUnsupported(_ e: CalFailure) -> Bool {
        switch e {
        case .timeout: return true
        case .error(let c, _): return target.proto == .xcp ? c == 0x20 : c == 0x30
        }
    }

    private func addr(_ a: UInt32) -> [UInt8] {
        let be = [UInt8(a >> 24), UInt8(a >> 16 & 0xFF), UInt8(a >> 8 & 0xFF), UInt8(a & 0xFF)]
        return bigEndian ? be : be.reversed()
    }

    private func nextCtr() -> UInt8 { ctr &+= 1; return ctr }

    /// Sends a command and waits for its positive or negative response.
    private func request(_ cmd: [UInt8], done: @escaping (Result<[UInt8], CalFailure>) -> Void) {
        guard running else { return }
        let c: UInt8? = target.proto == .ccp ? cmd[1] : nil
        pending = (c, done)
        timer?.cancel()
        let t = DispatchWorkItem { [weak self] in
            guard let self, let p = self.pending else { return }
            self.pending = nil
            p.done(.failure(.timeout))
        }
        timer = t
        q.asyncAfter(deadline: .now() + timeout, execute: t)
        raw(cmd)
    }

    private func raw(_ cmd: [UInt8]) {
        var f = cmd
        if f.count < 8 { f += Array(repeating: 0, count: 8 - f.count) }   // DLC 8 (padding)
        send?(Array(f.prefix(8)))
    }

    private func handle(_ d: [UInt8]) {
        guard let p = pending, let pid = d.first else { return }
        switch target.proto {
        case .xcp:
            if pid == 0xFF { finish(.success(Array(d.dropFirst()))) }
            else if pid == 0xFE { let c = d.count > 1 ? d[1] : 0; finish(.failure(.error(c, CalDecode.xcpErrors[c] ?? String(format: "ERR 0x%02X", c)))) }
        case .ccp:
            guard pid == 0xFF, d.count >= 3, p.ctr == nil || d[2] == p.ctr else { return }
            let rc = d[1]
            if rc == 0 { finish(.success(Array(d.dropFirst(3)))) }
            else { finish(.failure(.error(rc, CalDecode.ccpErrors[rc] ?? String(format: "error 0x%02X", rc)))) }
        }
    }

    private func finish(_ r: Result<[UInt8], CalFailure>) {
        guard let p = pending else { return }
        pending = nil
        timer?.cancel()
        p.done(r)
    }

    private func fail(_ what: String, _ e: CalFailure) {
        running = false
        switch e {
        case .timeout: status("\(target.proto.rawValue) \(what): no response from the ECU", error: true)
        case .error(_, let n): status("\(target.proto.rawValue) \(what): \(n)", error: true)
        }
    }

    private func status(_ s: String, error: Bool = false) {
        let cb = onStatus
        DispatchQueue.main.async { cb?(s, error) }
    }

    private func value(_ it: CalItem, _ raw: Double?, _ text: String, error: Bool) {
        let cb = onValue
        let v = CalValue(raw: raw, text: text, unit: it.compu?.unit ?? "", time: Date(), error: error)
        DispatchQueue.main.async { cb?(it.m.name, v) }
    }
}
