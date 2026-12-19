import Foundation
import Network

/// One CAN frame as received from the bus (via socketcand raw mode).
struct CANFrame {
    var seq: Int = 0
    var channel: UInt8 = 0    // vcan index (Vector CH = channel + 1)
    var isTx = false          // sent by this app (matched against its own jobs)
    var time: Double          // seconds (epoch, VM clock / kernel timestamp)
    var dtSameID: Double = 0  // seconds since previous frame with the same ID (0 = first)
    var count: Int = 0        // running number of frames with this channel + ID (1 = first)
    var notOnBus = false      // Tx on a channel vn1640d does not bridge: never reached the bus (shown red, like CANoe)
    var arrival: Double = 0   // Mac wall clock when the frame reached the app
    var id: UInt32
    var ext: Bool
    var fd: Bool = false
    var brs: Bool = false
    var isError: Bool = false
    var data: [UInt8]

    var key: UInt32 { ext ? (id | 0x8000_0000) : id }
    var chKey: UInt64 { UInt64(channel) << 32 | UInt64(key) }
}

/// Messages of the socketcand text protocol (https://github.com/linux-can/socketcand, doc/protocol.md).
enum SCMessage: Equatable {
    case hi
    case ok
    case echo
    case protocolError(String)
    case frame(id: UInt32, ext: Bool, time: Double, data: [UInt8])
    case fdFrame(id: UInt32, ext: Bool, flags: UInt8, time: Double, data: [UInt8])
    case errorFrame(errClass: UInt32, time: Double)
    case other(String)
}

enum Socketcand {
    /// Splits a byte stream into "< ... >" messages. Keeps an incomplete tail in `buffer`.
    static func extract(_ buffer: inout [UInt8]) -> [String] {
        var out: [String] = []
        var start: Int? = nil
        var consumed = 0
        for i in buffer.indices {
            let b = buffer[i]
            if b == UInt8(ascii: "<") {
                start = i
            } else if b == UInt8(ascii: ">"), let s = start {
                out.append(String(decoding: buffer[(s + 1)..<i], as: UTF8.self))
                start = nil
                consumed = i + 1
            }
        }
        if start == nil { consumed = buffer.count }
        else if let s = start { consumed = max(consumed, s) }
        if consumed > 0 { buffer.removeFirst(consumed) }
        return out
    }

    static func hexBytes(_ s: Substring) -> [UInt8]? {
        let chars = Array(s.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nib(chars[i]), let lo = nib(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    private static func nib(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }

    /// Parses the inside of one "< ... >" message.
    static func parse(_ body: String) -> SCMessage {
        let t = body.split(separator: " ", omittingEmptySubsequences: true)
        guard let cmd = t.first else { return .other(body) }
        switch cmd {
        case "hi": return .hi
        case "ok": return .ok
        case "echo": return .echo
        case "frame":
            guard t.count >= 3, let id = UInt32(t[1], radix: 16), let ts = Double(t[2]) else { return .other(body) }
            let data = t.count >= 4 ? (hexBytes(t[3]) ?? []) : []
            return .frame(id: id, ext: t[1].count == 8, time: ts, data: data)
        case "fdframe":
            guard t.count >= 4, let id = UInt32(t[1], radix: 16), let fl = UInt8(t[2], radix: 16),
                  let ts = Double(t[3]) else { return .other(body) }
            let data = t.count >= 5 ? (hexBytes(t[4]) ?? []) : []
            return .fdFrame(id: id, ext: t[1].count == 8, flags: fl, time: ts, data: data)
        case "error":
            if t.count == 3, let cls = UInt32(t[1], radix: 16), let ts = Double(t[2]) {
                return .errorFrame(errClass: cls, time: ts)
            }
            return .protocolError(t.dropFirst().joined(separator: " "))
        default:
            return .other(body)
        }
    }

    /// socketcand decides 11/29 bit by the length of the ID string: 8 hex digits = extended.
    static func idString(_ id: UInt32, ext: Bool) -> String {
        ext ? String(format: "%08X", id) : String(format: "%03X", id)
    }

    static func dataString(_ d: [UInt8]) -> String {
        d.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    static func cmdSend(id: UInt32, ext: Bool, data: [UInt8]) -> String {
        let bytes = data.isEmpty ? "" : " " + dataString(data)
        return "< send \(idString(id, ext: ext)) \(data.count)\(bytes) >"
    }

    static func cmdAdd(intervalMs: Int, id: UInt32, ext: Bool, data: [UInt8]) -> String {
        let sec = intervalMs / 1000, usec = (intervalMs % 1000) * 1000
        let bytes = data.isEmpty ? "" : " " + dataString(data)
        return "< add \(sec) \(usec) \(idString(id, ext: ext)) \(data.count)\(bytes) >"
    }

    static func cmdDelete(id: UInt32, ext: Bool) -> String {
        "< delete \(idString(id, ext: ext)) >"
    }
}

/// One TCP connection to socketcand, either in raw mode (receive) or BCM mode (cyclic send).
final class SocketcandConnection {
    enum Mode { case raw, bcm }
    enum Phase { case connecting, waitHi, waitOpen, waitRaw, ready, closed }

    let mode: Mode
    let bus: String
    private var conn: NWConnection
    private let host: String
    private let port: UInt16
    private let queue: DispatchQueue
    private var buffer: [UInt8] = []
    private(set) var phase: Phase = .connecting
    private var pendingWhileHandshake: [String] = []

    /// Called on `queue` for every frame (hot path, keep cheap).
    var onFrame: ((CANFrame) -> Void)?
    /// Called on `queue` for state changes and protocol messages.
    var onStatus: ((String, Bool) -> Void)?   // text, isError
    var onReady: (() -> Void)?
    var onClosed: ((String?) -> Void)?

    init(host: String, port: UInt16, bus: String, mode: Mode) {
        self.mode = mode
        self.bus = bus
        self.queue = DispatchQueue(label: "socketcand.\(bus).\(mode)")
        self.host = host
        self.port = port
        conn = Self.makeConnection(host: host, port: port)
    }

    private static func makeConnection(host: String, port: UInt16) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        return NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
    }

    /// Network.framework resolves *.local only via mDNS and never sees OrbStack's resolver
    /// (/etc/resolver/orb.local), so the name is resolved with getaddrinfo like other tools do.
    static func resolve(_ host: String) -> String? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }
        var best: UnsafeMutablePointer<addrinfo>? = nil
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {                        // prefer IPv4 (socketcand listens on eth0 IPv4)
            if a.pointee.ai_family == AF_INET { best = a; break }
            if best == nil { best = a }
            p = a.pointee.ai_next
        }
        guard let a = best else { return nil }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(a.pointee.ai_addr, a.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0
        else { return nil }
        return String(cString: buf)
    }

    func start() {
        queue.async {
            // *.local goes through mDNSResponder; for an app bundle macOS may hold the lookup until the
            // user answers the "Local Network" privacy prompt, so never wait for it forever.
            let sem = DispatchSemaphore(value: 0)
            var resolved: String?
            let h = self.host
            DispatchQueue.global().async { resolved = Self.resolve(h); sem.signal() }
            guard sem.wait(timeout: .now() + 4) == .success else {
                self.finish("Could not resolve \(h) within 4 s – allow BusTap in System Settings › Privacy & Security › Local Network, or enter the VM IP address")
                return
            }
            guard let ip = resolved else {
                self.finish("Cannot resolve host \(h)")
                return
            }
            if ProcessInfo.processInfo.environment["CANVIEW_DEBUG"] != nil { FileHandle.standardError.write("[\(self.bus)] \(self.host) -> \(ip)\n".data(using: .utf8)!) }
            if ip != self.host { self.conn = Self.makeConnection(host: ip, port: self.port) }
            self.startConnection()
        }
    }

    private func startConnection() {
        conn.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            if ProcessInfo.processInfo.environment["CANVIEW_DEBUG"] != nil { FileHandle.standardError.write("[\(self.bus) \(self.mode)] \(st)\n".data(using: .utf8)!) }
            switch st {
            case .ready:
                self.phase = .waitHi
                self.receive()
            case .failed(let e):
                self.finish("Connection failed: \(e.localizedDescription)")
            case .waiting(let e):
                self.onStatus?("Waiting for network: \(e.localizedDescription)", true)
            case .cancelled:
                self.finish(nil)
            default: break
            }
        }
        conn.start(queue: queue)
    }

    func close() {
        queue.async { self.conn.cancel() }
    }

    /// Sends a protocol command; commands issued before the handshake is done are queued.
    func send(_ cmd: String) {
        queue.async {
            if self.phase == .ready { self.write(cmd) } else { self.pendingWhileHandshake.append(cmd) }
        }
    }

    private func write(_ s: String) {
        conn.send(content: s.data(using: .ascii), completion: .contentProcessed { [weak self] err in
            if let err { self?.onStatus?("Write error: \(err.localizedDescription)", true) }
        })
    }

    private func finish(_ reason: String?) {
        guard phase != .closed else { return }
        phase = .closed
        onClosed?(reason)
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                for m in Socketcand.extract(&self.buffer) { self.handle(Socketcand.parse(m)) }
            }
            if let err { self.finish("Connection lost: \(err.localizedDescription)"); return }
            if done { self.finish("Server closed the connection"); self.conn.cancel(); return }
            self.receive()
        }
    }

    private func handle(_ m: SCMessage) {
        switch (phase, m) {
        case (.waitHi, .hi):
            phase = .waitOpen
            write("< open \(bus) >")
        case (.waitOpen, .ok):
            if mode == .raw { phase = .waitRaw; write("< rawmode >") } else { becomeReady() }
        case (.waitRaw, .ok):
            becomeReady()
        case (_, .frame(let id, let ext, let ts, let data)):
            onFrame?(CANFrame(time: ts, id: id, ext: ext, data: data))
        case (_, .fdFrame(let id, let ext, let fl, let ts, let data)):
            onFrame?(CANFrame(time: ts, id: id, ext: ext, fd: true, brs: fl & 0x01 != 0, data: data))
        case (_, .errorFrame(let cls, let ts)):
            onFrame?(CANFrame(time: ts, id: cls, ext: false, isError: true, data: []))
        case (_, .protocolError(let txt)):
            onStatus?("socketcand: \(txt)", true)
            if phase != .ready { conn.cancel() }
        default:
            break
        }
    }

    private func becomeReady() {
        phase = .ready
        onReady?()
        let q = pendingWhileHandshake
        pendingWhileHandshake = []
        q.forEach(write)
    }
}
