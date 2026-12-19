import AppKit
import Foundation
import UniformTypeIdentifiers

/// A row of the transmit table (cyclic or one-shot).
struct TxRow: Identifiable, Codable, Equatable {
    var id = UUID()
    var cyclic = false
    var channel = 0          // vcan index
    var intervalMs = 100
    var canID = "100"
    var ext = false
    var data = "00 00 00 00 00 00 00 00"
    var name = ""
    var e2e: E2EConfig? = nil   // AUTOSAR E2E counter + CRC, filled in per frame

    enum CodingKeys: String, CodingKey { case id, cyclic, channel, intervalMs, canID, ext, data, name, e2e }

    init(id: UUID = UUID(), cyclic: Bool = false, channel: Int = 0, intervalMs: Int = 100, canID: String = "100",
         ext: Bool = false, data: String = "00 00 00 00 00 00 00 00", name: String = "") {
        self.id = id; self.cyclic = cyclic; self.channel = channel; self.intervalMs = intervalMs
        self.canID = canID; self.ext = ext; self.data = data; self.name = name
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        cyclic = try c.decodeIfPresent(Bool.self, forKey: .cyclic) ?? false
        channel = try c.decodeIfPresent(Int.self, forKey: .channel) ?? 0
        intervalMs = try c.decodeIfPresent(Int.self, forKey: .intervalMs) ?? 100
        canID = try c.decodeIfPresent(String.self, forKey: .canID) ?? "100"
        ext = try c.decodeIfPresent(Bool.self, forKey: .ext) ?? false
        data = try c.decodeIfPresent(String.self, forKey: .data) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        e2e = try c.decodeIfPresent(E2EConfig.self, forKey: .e2e)
    }

    enum Parsed { case success((UInt32, [UInt8])), failure(String) }

    /// Parsed and validated (id, data) or an error text.
    /// Normalises typed data: hex digits only, upper case, paired into bytes ("11 22 3"), at most 8 bytes.
    static func formatHex(_ s: String) -> String {
        var digits = s.uppercased().replacingOccurrences(of: "0X", with: "").filter { $0.isHexDigit }
        if digits.count > 16 { digits = String(digits.prefix(16)) }
        var out = ""
        for (i, c) in digits.enumerated() { if i > 0 && i % 2 == 0 { out.append(" ") }; out.append(c) }
        return out
    }

    func parsed() -> Parsed {
        var s = canID.trimmingCharacters(in: .whitespaces).uppercased()
        if s.hasPrefix("0X") { s.removeFirst(2) }
        guard let idv = UInt32(s, radix: 16) else { return .failure("Invalid CAN ID “\(canID)”") }
        if ext ? idv > 0x1FFF_FFFF : idv > 0x7FF {
            return .failure("CAN ID 0x\(String(idv, radix: 16, uppercase: true)) exceeds \(ext ? "29" : "11") bits")
        }
        let compact = data.replacingOccurrences(of: "0x", with: "").replacingOccurrences(of: "0X", with: "")
        var bytes: [UInt8] = []
        for tok in compact.split(whereSeparator: { $0 == " " || $0 == "," }) {
            var t = Substring(tok)
            if t.count % 2 == 1 { t = Substring("0" + t) }
            guard let b = Socketcand.hexBytes(t) else { return .failure("Invalid data “\(data)”") }
            bytes += b
        }
        if bytes.count > 8 { return .failure("More than 8 data bytes (\(bytes.count))") }
        return .success((idv, bytes))
    }
}

/// Frames arrive on network queues; collected here and moved to the UI 10× per second.
final class FrameInbox {
    private var lock = NSLock()
    private var frames: [CANFrame] = []
    func push(_ f: CANFrame) { lock.lock(); frames.append(f); lock.unlock() }
    func take() -> [CANFrame] {
        lock.lock(); defer { lock.unlock() }
        let f = frames; frames = []
        return f
    }
}

/// Raw (receive) + BCM (transmit) connection to one vcan.
final class ChannelLink {
    let channel: Int
    let raw: SocketcandConnection
    let bcm: SocketcandConnection
    var ready = 0
    init(channel: Int, raw: SocketcandConnection, bcm: SocketcandConnection) {
        self.channel = channel; self.raw = raw; self.bcm = bcm
    }
}

enum DirFilter: Int { case all, rx, tx }

@MainActor
final class AppModel: ObservableObject {
    static let capacity = 1_000_000
    static let channelCount = 10         // vcan0..3 = Vector CH1..CH4 (vn1640d), vcan4 = PEAK (pcand), vcan5 = VN7610 (vn7610d), vcan6 = VN5620 (vn5620d), vcan7..9 = VN7600 CAN1..3 (vn7600d)
    static let peakChannel = 4
    static let vn7610Channel = 5         // BusTap never restarts vn7610d / vn5620d (the device then needs a USB replug)
    static let vn5620Channel = 6
    static let vn7600Channels = 7...9
    /// One-channel Vector bridges BusTap only reads: channel -> (state, daemon name).
    static func readOnlyBridge(_ ch: Int, _ d: DaemonState) -> (state: PeakState, daemon: String)? {
        if vn7600Channels.contains(ch) { return (d.vn7600[ch - 7], "vn7600d") }
        return ch == vn7610Channel ? (d.vn7610, "vn7610d") : ch == vn5620Channel ? (d.vn5620, "vn5620d") : nil
    }

    // Connection settings (persisted)
    @Published var host = UserDefaults.standard.string(forKey: "host") ?? "ubuntu.orb.local" {
        didSet { UserDefaults.standard.set(host, forKey: "host") }
    }
    @Published var port = UserDefaults.standard.object(forKey: "port") as? Int ?? 29536 {
        didSet { UserDefaults.standard.set(port, forKey: "port") }
    }
    @Published var channels: Set<Int> = Set(UserDefaults.standard.array(forKey: "channels") as? [Int] ?? [0]) {
        didSet { UserDefaults.standard.set(channels.sorted(), forKey: "channels") }
    }
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var connectedChannels: [Int] = []
    @Published var status = "Disconnected"
    @Published var statusIsError = false

    // Receive view options
    @Published var autoscroll = true
    @Published var deltaTime = false      // time column: since start vs. delta to previous frame of the same ID
    @Published var hex = true
    @Published var filterOn = true { didSet { refilter() } }
    @Published var search = "" { didSet { refilter() } }
    @Published var dirFilter: DirFilter = .all { didSet { refilter() } }
    /// One row per channel + ID + direction, updated in place (like CANoe's fixed trace); new IDs add rows.
    @Published var byID = false { didSet { refilter() } }
    private var idSlot: [UInt64: Int] = [:]      // by-ID key → row in `visible`
    @Published private(set) var version = 0   // bumps when the table must reload
    @Published private(set) var rateFps = 0
    @Published var txSelection: Set<UUID> = []

    // Data
    private(set) var frames: [CANFrame] = []
    private(set) var visible: [Int] = []     // indices into frames
    private(set) var t0: Double? = nil
    private var tableFromFile = false
    private var seq = 0
    private var lastTime: [UInt64: Double] = [:]
    private var idCount: [UInt64: Int] = [:]
    private let inbox = FrameInbox()
    private var timer: Timer?
    private var daemonTimer: Timer?
    private var rateCount = 0
    private var rateStamp = Date()

    // Transmit
    @Published var txRows: [TxRow] = AppModel.loadRows() {
        didSet { saveRows(); rebuildNames() }
    }
    private(set) var txNames: [UInt64: String] = [:]
    private struct Job {
        let channel: Int; let id: UInt32; let ext: Bool
        let datas: Set<[UInt8]>      // one payload, or the whole E2E counter cycle
        var viaSequence = false      // registered by the SequenceSender helper instead of socketcand
        init(channel: Int, id: UInt32, ext: Bool, data: [UInt8]) { self.channel = channel; self.id = id; self.ext = ext; datas = [data] }
        init(channel: Int, id: UInt32, ext: Bool, sequence: [[UInt8]]) {
            self.channel = channel; self.id = id; self.ext = ext; datas = Set(sequence); viaSequence = true
        }
    }
    private var seqSender: SequenceSender?
    private var onceCounter: [UUID: Int] = [:]   // E2E counter of one-shot sends per row
    /// Cyclic jobs currently registered in the VM kernel (BCM), row id → job.
    private var activeJobs: [UUID: Job] = [:]
    /// One-shot frames sent but not yet seen coming back from the vcan.
    private var pendingOnce: [(job: Job, deadline: Date)] = []
    /// Stopped jobs: frames they generated just before the stop are still in flight
    /// (VM → socketcand → TCP → 10 Hz UI batch) and must still count as Tx.
    private var retiredJobs: [(job: Job, stoppedAt: Double)] = []
    /// min(arrival − VM timestamp) seen so far = clock offset VM→Mac plus the fastest path latency.
    private var minLag: Double? = nil

    private var links: [Int: ChannelLink] = [:]
    /// XCP/CCP measuring (A2L); receives the slave frames straight from the socket.
    let calRouter = CalRouter()
    lazy var cal = CalModel(app: self)

    // Bridge daemon (vn1640d) settings, read and changed over ssh
    @Published var sshTarget = UserDefaults.standard.string(forKey: "sshTarget") ?? "ubuntu@orb" {
        didSet { UserDefaults.standard.set(sshTarget, forKey: "sshTarget") }
    }
    @Published private(set) var daemon: DaemonState? = nil
    @Published private(set) var daemonBusy = false
    @Published private(set) var daemonError: String? = nil
    @Published var showBitrates = false
    @Published var e2eEditRow: UUID? = nil   // row whose E2E settings are open
    @Published var editCfg: [Int: ChannelSetting] = [:]
    @Published var editPeak = ChannelSetting(bitrate: 500_000)

    // Sync Setup (vnsync in the VM): common time base over the SYNC cable
    @Published var showSync = false
    @Published private(set) var syncStatus: SyncStatus? = nil
    @Published private(set) var syncError: String? = nil
    private var syncBusy = false
    let syncStream = SyncStream()
    @Published var syncCompensate = UserDefaults.standard.bool(forKey: "syncCompensate") {
        didSet {
            UserDefaults.standard.set(syncCompensate, forKey: "syncCompensate")
            if syncCompensate && connected { syncStream.start(target: sshTarget) } else if !syncCompensate { syncStream.stop() }
        }
    }

    func refreshSync(reset: Bool = false) {
        guard !syncBusy else { return }
        syncBusy = true
        DaemonControl.run(target: sshTarget, script: reset ? DaemonControl.syncResetScript : DaemonControl.syncStatusScript, timeout: 10) { [weak self] out, err in
            guard let self else { return }
            self.syncBusy = false
            if let err { self.syncError = err; return }
            guard let out else { return }
            if out.contains("active=active") == false { self.syncError = "vnsync is not running in the VM (systemctl start vnsync)"; return }
            let json = out.split(separator: "\n", maxSplits: 1).dropFirst().joined()
            self.syncError = nil
            if let st = SyncStatus.parse(json), st != self.syncStatus { self.syncStatus = st }
        }
    }

    func setSyncMaster(_ name: String) {
        guard !name.isEmpty, name != syncStatus?.master, name.allSatisfy({ $0.isLetter || $0.isNumber }) else { return }
        syncBusy = true
        DaemonControl.run(target: sshTarget, script: DaemonControl.syncMasterScript(name), timeout: 10) { [weak self] out, err in
            guard let self else { return }
            self.syncBusy = false
            if let err { self.syncError = err; return }
            let json = (out ?? "").split(separator: "\n", maxSplits: 1).dropFirst().joined()
            if let st = SyncStatus.parse(json) { self.syncStatus = st; self.syncError = nil }
            self.setStatus("Sync master: \(name)")
        }
    }

    func refreshDaemon(resetEdit: Bool = false) {
        guard !daemonBusy else { return }
        daemonBusy = true
        DaemonControl.run(target: sshTarget, script: DaemonControl.readScript, timeout: 10) { [weak self] out, err in
            guard let self else { return }
            self.daemonBusy = false
            self.daemonError = err
            if let out {
                let st = DaemonControl.parseState(out)
                self.daemon = st
                if resetEdit || self.editCfg.isEmpty { self.editCfg = st.configured; self.editPeak = st.peak.configured }
            }
        }
    }

    /// Rewrites PCAND_ARGS and restarts pcand (PEAK channel only).
    func applyPeak() {
        let args = PeakState.args(editPeak)
        daemonBusy = true
        setStatus("Restarting pcand with \(args)…")
        DaemonControl.run(target: sshTarget, script: DaemonControl.peakApplyScript(args: args), timeout: 20) { [weak self] out, err in
            guard let self else { return }
            self.daemonBusy = false
            self.daemonError = err
            if let out {
                let st = DaemonControl.parseState(out)
                self.daemon = st
                self.editPeak = st.peak.configured
                self.setStatus(st.peak.running != nil ? "pcand restarted: \(st.peak.args)" : "pcand did not start – check the VM (journalctl -u pcand)",
                               error: st.peak.running == nil)
            } else if let err {
                self.setStatus(err, error: true)
            }
        }
    }

    func openBitrates() {
        showBitrates = true
        refreshDaemon(resetEdit: true)
    }

    /// Rewrites VN1640D_ARGS and restarts vn1640d (all channels drop for a few seconds).
    func applyBitrates() {
        let args = DaemonControl.buildArgs(editCfg)
        daemonBusy = true
        setStatus("Restarting vn1640d with \(args)…")
        DaemonControl.run(target: sshTarget, script: DaemonControl.applyScript(args: args), timeout: 30) { [weak self] out, err in
            guard let self else { return }
            self.daemonBusy = false
            self.daemonError = err
            if let out {
                let st = DaemonControl.parseState(out)
                self.daemon = st
                self.editCfg = st.configured
                self.setStatus(st.active ? "vn1640d restarted: \(st.args)" : "vn1640d did not start – check the VM (journalctl -u vn1640d)",
                               error: !st.active)
            } else if let err {
                self.setStatus(err, error: true)
            }
        }
    }

    /// Bitrate label for the channel bar: what the running daemon uses, else the configured value.
    /// "VN1640A CH2" when the bridged interface is known.
    func interfaceName(_ ch: Int) -> String {
        if ch == Self.peakChannel {
            let s = daemon?.peak.serial ?? ""
            return "PCAN-USB" + (s.isEmpty || s == "FFFFFFFF" ? "" : " S/N \(s)")
        }
        if ch == Self.vn7610Channel || ch == Self.vn5620Channel { return "Vector \(Self.channelName(ch)) CAN" }
        if Self.vn7600Channels.contains(ch) { return "Vector VN7600 CAN\(ch - 6)" }
        guard let d = daemon?.bridged else { return "Vector \(Self.channelName(ch))" }
        return "\(d.title) \(Self.channelName(ch))"
    }

    func bitrateLabel(_ ch: Int) -> (text: String, live: Bool)? {
        guard let d = daemon else { return nil }
        if ch == Self.peakChannel {
            if let r = d.peak.running { return (DaemonControl.label(r.bitrate) + (r.listenOnly ? " LO" : ""), true) }
            return d.peak.present || d.peak.serviceActive ? (DaemonControl.label(d.peak.configured.bitrate) + " (off)", false) : nil
        }
        if let (b, _) = Self.readOnlyBridge(ch, d) {
            if let r = b.running, b.serviceActive { return (DaemonControl.label(r.bitrate) + (r.listenOnly ? " LO" : ""), true) }
            return b.present || b.serviceActive ? (DaemonControl.label(b.configured.bitrate) + " (off)", false) : nil
        }
        if let s = d.bridgeState[ch], s != "active", let c = d.configured[ch] { return (DaemonControl.label(c.bitrate) + " (off)", false) }
        if let r = d.running[ch] { return (DaemonControl.label(r.bitrate) + (r.listenOnly ? " LO" : ""), true) }
        if let c = d.configured[ch] { return (DaemonControl.label(c.bitrate) + (d.active ? " (off)" : ""), false) }
        return nil
    }

    static func channelName(_ ch: Int) -> String { ch == peakChannel ? "PEAK" : ch == vn7610Channel ? "VN7610" : ch == vn5620Channel ? "VN5620" : vn7600Channels.contains(ch) ? "7600/\(ch - 6)" : "CH\(ch + 1)" }

    /// Why transmitting on this channel would not reach the bus, or nil when it does (or the state is unknown).
    /// Sending stays allowed; such Tx frames are shown red in the receive table (as CANoe marks them).
    /// vcan0..3 exist even when vn1640d does not bridge them: frames would stay in the VM and still echo back as Tx.
    func txBlockReason(_ ch: Int) -> String? {
        guard let d = daemon else { return nil }          // no state read (e.g. isolated test setup)
        let name = Self.channelName(ch)
        if ch == Self.peakChannel {
            if d.peak.running == nil { return "PEAK: pcand is not running\(d.peak.present ? "" : " and no PCAN-USB is attached to the VM") – frames would stay on virtual vcan4" }
            return d.peak.running!.listenOnly ? "PEAK is listen-only – frames stay on virtual vcan4" : nil
        }
        if let (b, daemon) = Self.readOnlyBridge(ch, d) {
            if b.running == nil || !b.serviceActive { return "\(name): \(daemon) is not running – frames would stay on virtual vcan\(ch)" }
            return b.running!.listenOnly ? "\(name) is listen-only – frames stay on virtual vcan\(ch)" : nil
        }
        if !d.active { return "\(name): vn1640d is not running – frames would stay on virtual vcan\(ch) and not reach the bus" }
        if let s = d.bridgeState[ch] {
            return s == "active" ? nil : "\(name) is not connected to the hardware (vn1640d: \(s)) – frames would stay on virtual vcan\(ch)"
        }
        if d.running[ch] == nil { return "\(name) is not bridged by vn1640d – frames would stay on virtual vcan\(ch)" }
        return nil
    }

    init() {
        rebuildNames()
        loadSavedDBCs()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.drain() }
        }
        if !CommandLine.arguments.contains("--selftest") {
            refreshDaemon()
            // Keep the bridge state current (it decides whether a channel may transmit).
            daemonTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { if self?.connected == true { self?.refreshDaemon() } }
            }
        }
    }

    // MARK: - Connection

    func toggleConnection() { (connected || connecting) ? disconnect() : connect() }

    func connect() {
        disconnect()
        if tableFromFile { clear() }                             // an opened trace does not mix with live frames
        let chs = channels.sorted()
        guard !chs.isEmpty else { setStatus("Select at least one channel", error: true); return }
        connecting = true
        setStatus("Connecting to \(host):\(port) \(chs.map(Self.channelName).joined(separator: ", "))…")
        let p = UInt16(clamping: port)
        let inbox = self.inbox
        let router = calRouter
        var newLinks: [Int: ChannelLink] = [:]
        for ch in chs {
            let bus = "vcan\(ch)"
            let r = SocketcandConnection(host: host, port: p, bus: bus, mode: .raw)
            let b = SocketcandConnection(host: host, port: p, bus: bus, mode: .bcm)
            let link = ChannelLink(channel: ch, raw: r, bcm: b)
            let chByte = UInt8(ch)
            r.onFrame = { var f = $0; f.channel = chByte; f.arrival = Date().timeIntervalSince1970; inbox.push(f); router.feed(f) }
            for c in [r, b] {
                c.onStatus = { [weak self] txt, err in
                    DispatchQueue.main.async { self?.setStatus("\(Self.channelName(ch)): \(txt)", error: err) }
                }
                c.onReady = { [weak self, weak link] in
                    DispatchQueue.main.async {
                        guard let self, let link, self.links[ch] === link else { return }
                        link.ready += 1
                        self.checkAllReady()
                    }
                }
                c.onClosed = { [weak self, weak link] reason in
                    DispatchQueue.main.async {
                        guard let self, let link, self.links[ch] === link else { return }
                        self.disconnect()
                        if let reason { self.setStatus("\(Self.channelName(ch)): \(reason)", error: true) }
                    }
                }
            }
            newLinks[ch] = link
        }
        links = newLinks
        for l in newLinks.values { l.raw.start(); l.bcm.start() }
    }

    private func checkAllReady() {
        guard connecting, !links.isEmpty, links.values.allSatisfy({ $0.ready >= 2 }) else { return }
        connecting = false
        connected = true
        connectedChannels = links.keys.sorted()
        setStatus("Connected to \(host):\(port), \(connectedChannels.map(Self.channelName).joined(separator: ", ")) (socketcand)")
        restartCyclic()
        refreshDaemon()
        if syncCompensate { syncStream.start(target: sshTarget) }
    }

    func disconnect() {
        for l in links.values { l.raw.close(); l.bcm.close() }  // closing BCM sockets stops all cyclic jobs in the kernel
        seqSender?.stop()                                         // same for the E2E sequence jobs
        cal.stop()
        seqSender = nil
        syncStream.stop()
        links = [:]
        for j in activeJobs.values { retiredJobs.append((j, Date().timeIntervalSince1970)) }
        activeJobs.removeAll()
        minLag = nil
        pendingOnce.removeAll()
        if connected || connecting { setStatus("Disconnected") }
        connected = false
        connecting = false
        connectedChannels = []
    }

    private func setStatus(_ s: String, error: Bool = false) {
        status = s
        statusIsError = error
    }

    // MARK: - Receive

    /// Marks a frame as TX when it matches a frame this app put on that channel.
    private func classify(_ f: CANFrame) -> Bool {
        guard !f.isError else { return false }
        let ch = Int(f.channel)
        let lag = f.arrival - f.time
        if minLag == nil || lag < minLag! { minLag = lag }
        if let i = pendingOnce.firstIndex(where: {
            $0.job.channel == ch && $0.job.id == f.id && $0.job.ext == f.ext && $0.job.datas.contains(f.data)
        }) {
            pendingOnce.remove(at: i)
            return true
        }
        if activeJobs.values.contains(where: { $0.channel == ch && $0.id == f.id && $0.ext == f.ext && $0.datas.contains(f.data) }) {
            return true
        }
        // Earliest Mac time this frame could have been created: its VM timestamp shifted onto the Mac clock.
        // The BCM delete reaches the VM after `stoppedAt`, so anything created before that (+20 ms slack) was ours.
        let createdMac = f.time + (minLag ?? 0)
        return retiredJobs.contains {
            $0.job.channel == ch && $0.job.id == f.id && $0.job.ext == f.ext && $0.job.datas.contains(f.data)
                && createdMac <= $0.stoppedAt + 0.02
        }
    }

    private func drain() {
        let new = inbox.take()
        rateCount += new.count
        let now = Date()
        if now.timeIntervalSince(rateStamp) >= 1 {
            rateFps = Int(Double(rateCount) / now.timeIntervalSince(rateStamp))
            rateCount = 0
            rateStamp = now
        }
        if !pendingOnce.isEmpty { pendingOnce.removeAll { $0.deadline < now } }
        if !retiredJobs.isEmpty { retiredJobs.removeAll { $0.stoppedAt < now.timeIntervalSince1970 - 10 } }
        guard !new.isEmpty else { return }
        let q = searchKey
        frames.reserveCapacity(frames.count + new.count)
        for var f in new {
            seq += 1
            f.seq = seq
            f.isTx = classify(f)
            if syncCompensate, !f.isError, let t = syncStream.take(f) { f.time = t }
            if f.isTx && !f.isError { f.notOnBus = txBlockReason(Int(f.channel)) != nil }
            if t0 == nil { t0 = f.time }
            if !f.isError {
                if let last = lastTime[f.chKey] { f.dtSameID = f.time - last }
                lastTime[f.chKey] = f.time
                idCount[f.chKey, default: 0] += 1
                f.count = idCount[f.chKey]!
            }
            frames.append(f)
            if matches(f, q) { show(frames.count - 1) }
        }
        if frames.count > Self.capacity {
            frames.removeFirst(frames.count - Self.capacity + Self.capacity / 10)
            refilter(bump: false)
        }
        version &+= 1
    }

    func clear() {
        tableFromFile = false
        _ = inbox.take()
        frames = []
        visible = []
        idSlot = [:]
        lastTime = [:]
        idCount = [:]
        t0 = nil
        seq = 0
        version &+= 1
    }

    private func matches(_ f: CANFrame, _ q: String) -> Bool {
        guard filterOn else { return true }
        switch dirFilter {
        case .rx where f.isTx, .tx where !f.isTx: return false
        default: break
        }
        if q.isEmpty { return true }
        let idHex = String(f.id, radix: 16, uppercase: true)
        if idHex.contains(q) { return true }
        if let n = txNames[f.chKey], n.uppercased().contains(q) { return true }
        if let m = dbcMessage(f), m.name.uppercased().contains(q) { return true }
        let dataHex = f.data.map { String(format: "%02X", $0) }.joined()
        return dataHex.contains(q.replacingOccurrences(of: " ", with: ""))
    }

    private var searchKey: String {
        var q = search.trimmingCharacters(in: .whitespaces).uppercased()
        if q.hasPrefix("0X") { q.removeFirst(2) }
        return q
    }

    private static func slotKey(_ f: CANFrame) -> UInt64 {
        f.isError ? (UInt64(f.channel) << 32 | 0x4000_0000_0000_0000) : (f.chKey | (f.isTx ? 0x8000_0000_0000_0000 : 0))
    }

    private func show(_ i: Int) {
        guard byID else { visible.append(i); return }
        let k = Self.slotKey(frames[i])
        if let s = idSlot[k] { visible[s] = i } else { idSlot[k] = visible.count; visible.append(i) }
    }

    private func refilter(bump: Bool = true) {
        let q = searchKey
        visible = []
        idSlot = [:]
        for i in frames.indices where matches(frames[i], q) { show(i) }
        if bump { version &+= 1 }
    }

    enum TraceFormat: CaseIterable {
        case asc, blf, mf4, pcapng, pcap, candump
        var ext: String { switch self { case .asc: "asc"; case .blf: "blf"; case .mf4: "mf4"; case .pcapng: "pcapng"; case .pcap: "pcap"; case .candump: "log" } }
        var title: String {
            switch self {
            case .asc: "Vector ASC"; case .blf: "Vector BLF"; case .mf4: "ASAM MDF4 (MF4)"
            case .pcapng: "PCAPNG (Wireshark)"; case .pcap: "PCAP"; case .candump: "candump log"
            }
        }
        var note: String {
            switch self {
            case .asc: "Vector ASC trace (CANoe / CANalyzer)"
            case .blf: "Vector Binary Logging Format (CANoe / CANalyzer)"
            case .mf4: "ASAM MDF 4.1 bus logging (CAN_DataFrame); error frames are not stored"
            case .pcapng: "PCAPNG with SocketCAN link type: one interface per channel, Rx/Tx kept"
            case .pcap: "Classic PCAP with SocketCAN link type: channel and Rx/Tx are not stored"
            case .candump: "candump log (canplayer)"
            }
        }
        /// PCAPNG keeps frames that never reached the bus (red in the table) with a packet comment; the other formats
        /// have no way to mark them, so they are left out.
        var marksNotSent: Bool { self == .pcapng }

        func render(_ all: [CANFrame]) -> Data {
            let frames = marksNotSent ? all : all.filter { !$0.notOnBus }
            switch self {
            case .asc: return Data(ASCFormat.render(frames).utf8)
            case .blf: return BLFFormat.render(frames)
            case .mf4: return MF4Format.render(frames)
            case .pcapng: return PCAPFormat.renderNG(frames)
            case .pcap: return PCAPFormat.render(frames)
            case .candump: return Data(CandumpFormat.render(frames).utf8)
            }
        }
    }

    func exportTrace(_ fmt: TraceFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "bustap-\(Self.fileStamp()).\(fmt.ext)"
        panel.allowedContentTypes = [UTType(filenameExtension: fmt.ext) ?? .data]
        panel.message = fmt.note
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try fmt.render(frames).write(to: url, options: .atomic)
            let red = frames.filter(\.notOnBus).count
            let n = fmt.marksNotSent ? frames.count : frames.count - red
            var s = "Saved \(n) frames to \(url.lastPathComponent) (\(fmt.title))"
            if red > 0 { s += fmt.marksNotSent ? ", \(red) marked as not sent" : ", \(red) not sent (red) left out" }
            setStatus(s)
        } catch {
            setStatus("Save failed: \(error.localizedDescription)", error: true)
        }
    }

    // MARK: - DBC

    struct DBCEntry: Identifiable {
        let id = UUID()
        var path: String
        var channel: Int?               // nil = all channels
        var file: DBCFile
    }
    @Published private(set) var dbcs: [DBCEntry] = []
    @Published var showDBCSheet = false

    /// Message definition for a received frame (first DBC that covers its channel and has the ID).
    func dbcMessage(_ f: CANFrame) -> DBCMessage? {
        guard !f.isError, !dbcs.isEmpty else { return nil }
        for e in dbcs where e.channel == nil || e.channel == Int(f.channel) {
            if let m = e.file.message(id: f.id, ext: f.ext) { return m }
        }
        return nil
    }

    func addDBC() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "dbc") ?? .plainText]
        panel.allowsOtherFileTypes = true
        panel.allowsMultipleSelection = true
        panel.message = "CAN database (.dbc): message and signal names for the receive table"
        guard panel.runModal() == .OK else { return }
        for u in panel.urls { addDBC(path: u.path, channel: nil) }
    }

    func addDBC(path: String, channel: Int?) {
        do {
            let f = try DBCParser.load(url: URL(fileURLWithPath: path))
            dbcs.removeAll { $0.path == path }
            dbcs.append(DBCEntry(path: path, channel: channel, file: f))
            let n = f.messages.values.reduce(0) { $0 + $1.signals.count }
            setStatus("Loaded \(f.fileName): \(f.messages.count) messages, \(n) signals")
            dbcChanged()
        } catch {
            setStatus("Cannot read \(URL(fileURLWithPath: path).lastPathComponent): \(error.localizedDescription)", error: true)
        }
    }

    func removeDBC(_ id: UUID) { dbcs.removeAll { $0.id == id }; dbcChanged() }

    func setDBCChannel(_ id: UUID, _ ch: Int?) {
        guard let i = dbcs.firstIndex(where: { $0.id == id }) else { return }
        dbcs[i].channel = ch
        dbcChanged()
    }

    private func dbcChanged() {
        UserDefaults.standard.set(dbcs.map { ["path": $0.path, "channel": $0.channel ?? -1] as [String: Any] }, forKey: "dbcFiles")
        refilter()
    }

    private func loadSavedDBCs() {
        guard let list = UserDefaults.standard.array(forKey: "dbcFiles") as? [[String: Any]] else { return }
        for e in list {
            guard let p = e["path"] as? String, let f = try? DBCParser.load(url: URL(fileURLWithPath: p)) else { continue }
            let ch = e["channel"] as? Int ?? -1
            dbcs.append(DBCEntry(path: p, channel: ch < 0 ? nil : ch, file: f))
        }
    }

    /// Opens a trace file (format detected from its content) into the receive table.
    func openTrace() {
        guard !connected else { setStatus("Disconnect first: an opened trace replaces the live receive table", error: true); return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = TraceFormat.allCases.compactMap { UTType(filenameExtension: $0.ext) } + [.data, .plainText]
        panel.allowsOtherFileTypes = true
        panel.message = "Vector BLF / ASC, MF4, PCAP / PCAPNG or candump log"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let r = try TraceFile.load(url)
            let n = loadFrames(r.frames)
            var s = "Opened \(url.lastPathComponent) (\(r.format)): \(n) frames"
            if n < r.frames.count { s += " (first \(n) of \(r.frames.count), table limit)" }
            if r.skipped > 0 { s += ", \(r.skipped) records skipped (remote frames / other objects)" }
            if !r.notes.isEmpty { s += ". " + r.notes.joined(separator: ". ") }
            setStatus(s)
        } catch {
            setStatus("Cannot open \(url.lastPathComponent): \(error.localizedDescription)", error: true)
        }
    }

    /// Replaces the table with frames from a file: direction, channel and time come from the file, not the live heuristics.
    @discardableResult
    func loadFrames(_ list: [CANFrame]) -> Int {
        clear()
        let sorted = TraceFile.sorted(list).prefix(Self.capacity)
        frames.reserveCapacity(sorted.count)
        for var f in sorted {
            seq += 1
            f.seq = seq
            f.arrival = f.time
            if t0 == nil { t0 = f.time }
            if !f.isError {
                if let last = lastTime[f.chKey] { f.dtSameID = f.time - last }
                lastTime[f.chKey] = f.time
                idCount[f.chKey, default: 0] += 1
                f.count = idCount[f.chKey]!
            }
            frames.append(f)
        }
        tableFromFile = true
        refilter()
        return frames.count
    }

    private static func fileStamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    // MARK: - Transmit list file

    func saveTxList() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "transmit-list.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(TxListFile(rows: txRows)).write(to: url, options: .atomic)
            setStatus("Saved \(txRows.count) transmit rows to \(url.lastPathComponent)")
        } catch {
            setStatus("Save failed: \(error.localizedDescription)", error: true)
        }
    }

    /// Loads a transmit list; `append` keeps the current rows. Loaded rows never start transmitting by themselves.
    func loadTxList(append: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let rows = try Self.decodeTxList(Data(contentsOf: url))
            if !append {
                stopAllCyclic()
                txRows = rows
            } else {
                txRows += rows
            }
            setStatus("Loaded \(rows.count) transmit rows from \(url.lastPathComponent)")
        } catch {
            setStatus("Load failed: \(error.localizedDescription)", error: true)
        }
    }

    nonisolated static func decodeTxList(_ data: Data) throws -> [TxRow] {
        let dec = JSONDecoder()
        let rows: [TxRow]
        if let file = try? dec.decode(TxListFile.self, from: data) { rows = file.rows }
        else { rows = try dec.decode([TxRow].self, from: data) }
        return rows.map { var r = $0; r.id = UUID(); r.cyclic = false; return r }
    }

    // MARK: - Transmit

    func addRow() {
        txRows.append(TxRow(channel: channels.min() ?? 0))
    }

    func removeRows(_ ids: Set<UUID>) {
        for id in ids { stopJob(id) }
        txRows.removeAll { ids.contains($0.id) }
    }

    private func link(for row: TxRow) -> ChannelLink? {
        guard connected else { setStatus("Connect first", error: true); return nil }
        guard let l = links[row.channel] else {
            setStatus("\(Self.channelName(row.channel)) is not connected – select it in the channel list and reconnect", error: true)
            return nil
        }
        return l
    }

    func sendOnce(_ rowID: UUID) {
        guard let row = txRows.first(where: { $0.id == rowID }), let l = link(for: row) else { return }
        let warn = txBlockReason(row.channel)
        switch row.parsed() {
        case .failure(let e): setStatus(e, error: true)
        case .success(let (id, plain)):
            var data = plain
            if let e = row.e2e {
                if let p = e.problem(length: data.count) { setStatus(p, error: true); return }
                let n = onceCounter[rowID] ?? 0
                data = e.protect(plain, counter: n)
                onceCounter[rowID] = (n + 1) % e.profile.counterModulo
            }
            pendingOnce.append((Job(channel: row.channel, id: id, ext: row.ext, data: data), Date().addingTimeInterval(2)))
            l.bcm.send(Socketcand.cmdSend(id: id, ext: row.ext, data: data))
            if let warn { setStatus("Sent, but not on the bus: " + warn, error: true) }
            else { setStatus("Sent \(Self.channelName(row.channel)) \(Socketcand.idString(id, ext: row.ext)) [\(data.count)]") }
        }
    }

    /// Sends one frame for another part of the app (XCP/CCP master); counted as Tx in the table.
    @discardableResult
    func sendRaw(channel: Int, id: UInt32, ext: Bool, data: [UInt8]) -> Bool {
        guard connected, let l = links[channel] else { return false }
        pendingOnce.append((Job(channel: channel, id: id, ext: ext, data: data), Date().addingTimeInterval(2)))
        l.bcm.send(Socketcand.cmdSend(id: id, ext: ext, data: data))
        return true
    }

    /// Applies a row's cyclic state to the VM (call after toggling or editing a row).
    func applyRow(_ rowID: UUID) {
        guard let idx = txRows.firstIndex(where: { $0.id == rowID }) else { return }
        let row = txRows[idx]
        stopJob(rowID)
        guard row.cyclic else { return }
        guard connected else { return }   // started on connect
        guard let l = link(for: row) else { txRows[idx].cyclic = false; return }
        switch row.parsed() {
        case .failure(let e):
            txRows[idx].cyclic = false
            setStatus(e, error: true)
        case .success(let (id, data)):
            if row.intervalMs < 1 {
                txRows[idx].cyclic = false
                setStatus("Interval must be at least 1 ms", error: true)
                return
            }
            if activeJobs.values.contains(where: { $0.channel == row.channel && $0.id == id && $0.ext == row.ext }) {
                txRows[idx].cyclic = false
                setStatus("\(Self.channelName(row.channel)) ID \(Socketcand.idString(id, ext: row.ext)) is already sent cyclically by another row", error: true)
                return
            }
            if let e = row.e2e {
                if let p = e.problem(length: data.count) { txRows[idx].cyclic = false; setStatus(p, error: true); return }
                let seq = e.sequence(data)
                sequenceSender().setup(channel: row.channel, id: id, ext: row.ext, intervalMs: row.intervalMs, frames: seq)
                activeJobs[rowID] = Job(channel: row.channel, id: id, ext: row.ext, sequence: seq)
                setStatus("Cyclic \(Self.channelName(row.channel)) \(Socketcand.idString(id, ext: row.ext)) every \(row.intervalMs) ms, E2E \(e.label) (\(seq.count)-frame cycle, timed in the VM)")
                return
            }
            l.bcm.send(Socketcand.cmdAdd(intervalMs: row.intervalMs, id: id, ext: row.ext, data: data))
            activeJobs[rowID] = Job(channel: row.channel, id: id, ext: row.ext, data: data)
            setStatus("Cyclic \(Self.channelName(row.channel)) \(Socketcand.idString(id, ext: row.ext)) every \(row.intervalMs) ms (timed in the VM)")
        }
    }

    func stopAllCyclic() {
        for i in txRows.indices where txRows[i].cyclic { txRows[i].cyclic = false }
        for id in Array(activeJobs.keys) { stopJob(id) }
    }

    var activeCount: Int { activeJobs.count }

    private func stopJob(_ rowID: UUID) {
        guard let job = activeJobs.removeValue(forKey: rowID) else { return }
        retiredJobs.append((job, Date().timeIntervalSince1970))
        if job.viaSequence { seqSender?.delete(channel: job.channel, id: job.id, ext: job.ext) }
        else { links[job.channel]?.bcm.send(Socketcand.cmdDelete(id: job.id, ext: job.ext)) }
    }

    private func sequenceSender() -> SequenceSender {
        if let s = seqSender { return s }
        let s = SequenceSender(target: sshTarget)
        s.onMessage = { [weak self] text, err in self?.setStatus(text, error: err) }
        seqSender = s
        return s
    }

    private func restartCyclic() {
        activeJobs.removeAll()
        for r in txRows where r.cyclic { applyRow(r.id) }
    }

    private func rebuildNames() {
        var m: [UInt64: String] = [:]
        for r in txRows where !r.name.isEmpty {
            if case .success(let (id, _)) = r.parsed() {
                let k = UInt64(r.channel) << 32 | UInt64(r.ext ? id | 0x8000_0000 : id)
                if m[k] == nil { m[k] = r.name }   // first row with this ID names it
            }
        }
        txNames = m
    }

    private func saveRows() {
        if let d = try? JSONEncoder().encode(txRows) { UserDefaults.standard.set(d, forKey: "txRows") }
    }

    private static func loadRows() -> [TxRow] {
        if let d = UserDefaults.standard.data(forKey: "txRows"),
           let r = try? JSONDecoder().decode([TxRow].self, from: d) {
            // Never start transmitting on launch without the user switching it on.
            return r.map { var x = $0; x.cyclic = false; return x }
        }
        return [TxRow(intervalMs: 1000, canID: "2000", ext: true, data: "00 00 00 00 00 00 08 00", name: "Keep Alive")]
    }
}
