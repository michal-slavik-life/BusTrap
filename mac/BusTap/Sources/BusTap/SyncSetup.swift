import Foundation
import SwiftUI

/// Status written by vnsync in the VM (/run/vector/sync.json): interfaces on the SYNC cable,
/// their drift against the master and the measured constant offset (shared CAN frames).
struct SyncStatus: Decodable, Equatable {
    struct Device: Decodable, Equatable, Identifiable {
        var id: String { name }
        let name: String
        let master: Bool
        let connected: Bool
        let pulses: Int
        let frames: Int
        let tick_hz: Int
        var drift_ppm: Double? = nil
        var residual_rms_ns: Double? = nil
        var residual_max_ns: Double? = nil
        var fit_pulses: Int? = nil
        var frame_offset_ns: Double? = nil
        var frame_spread_ns: Double? = nil
        var frame_matches: Int? = nil
    }
    let master: String
    var pulse_source: String? = nil
    let time: Double
    let devices: [Device]

    static func parse(_ s: String) -> SyncStatus? { try? JSONDecoder().decode(SyncStatus.self, from: Data(s.utf8)) }
}

/// One line of the vnsync frame stream (tcp 29621 in the VM), parsed. Pure, unit-tested.
struct SyncedFrame: Equatable {
    let vcan: Int
    let id: UInt32
    let ext: Bool
    let data: [UInt8]
    let epoch: Double      // seconds, host wall clock, from the common time base
    let synced: Bool

    var key: String { "\(vcan):\(ext ? "x" : "")\(String(id, radix: 16)):\(data.map { String(format: "%02X", $0) }.joined())" }

    /// "CAN VN7600 if=vcan7 id=1D5 dlc=1 data=05 t=121718054921 te=1797699822369254656 sync=1"
    static func parse(_ line: Substring) -> SyncedFrame? {
        var kv: [Substring: Substring] = [:]
        let f = line.split(separator: " ")
        guard f.count > 3, f[0] == "CAN" else { return nil }
        for x in f.dropFirst(2) { if let e = x.firstIndex(of: "=") { kv[x[..<e]] = x[x.index(after: e)...] } }
        guard let ifn = kv["if"], ifn.hasPrefix("vcan"), let vc = Int(ifn.dropFirst(4)),
              let idS = kv["id"], let raw = UInt32(idS, radix: 16), let te = kv["te"], let ten = Double(te) else { return nil }
        let ext = raw & 0x8000_0000 != 0     // CAN_EFF_FLAG
        let hex = Array(kv["data"] ?? "")
        var data: [UInt8] = []
        var i = 0
        while i + 1 < hex.count { if let b = UInt8(String(hex[i...i + 1]), radix: 16) { data.append(b) }; i += 2 }
        return SyncedFrame(vcan: vc, id: raw & 0x1FFF_FFFF, ext: ext, data: data, epoch: ten / 1e9, synced: kv["sync"] == "1")
    }
}

/// Reads the vnsync frame stream over ssh and keeps the synced time stamps until the same frame
/// arrives through socketcand (FIFO per channel + ID + data: both paths deliver one vcan's frames in order).
final class SyncStream {
    private var proc: Process?
    private let lock = NSLock()
    private var pending: [String: [(epoch: Double, seen: Double)]] = [:]
    private(set) var matched = 0
    var onMessage: ((String, Bool) -> Void)?

    func start(target: String) {
        stop()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=4", "-o", "ServerAliveInterval=5", target,
                       "exec nc 127.0.0.1 29621"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        var rest = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            rest += String(decoding: d, as: UTF8.self)
            guard let nl = rest.lastIndex(of: "\n") else { return }
            let now = Date().timeIntervalSince1970
            self.lock.lock()
            for line in rest[..<nl].split(separator: "\n") {
                if let f = SyncedFrame.parse(line), f.synced { self.pending[f.key, default: []].append((f.epoch, now)) }
            }
            self.lock.unlock()
            rest = String(rest[rest.index(after: nl)...])
        }
        p.terminationHandler = { [weak self] pr in
            out.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { self?.onMessage?("Sync stream ended (ssh status \(pr.terminationStatus))", pr.terminationStatus != 0) }
        }
        do { try p.run(); proc = p } catch { onMessage?("Sync stream: cannot start ssh (\(error.localizedDescription))", true) }
    }

    func stop() {
        proc?.terminate()
        proc = nil
        lock.lock(); pending.removeAll(); lock.unlock()
    }

    var running: Bool { proc?.isRunning == true }

    /// The common-time-base stamp for this frame, if vnsync delivered one.
    func take(_ f: CANFrame) -> Double? {
        let key = SyncedFrame(vcan: Int(f.channel), id: f.id, ext: f.ext, data: f.data, epoch: 0, synced: true).key
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        guard var q = pending[key] else { return nil }
        q.removeAll { now - $0.seen > 2 }               // stale: the socketcand copy was lost
        guard !q.isEmpty else { pending[key] = nil; return nil }
        let e = q.removeFirst()
        pending[key] = q.isEmpty ? nil : q
        matched += 1
        return e.epoch
    }
}

extension DaemonControl {
    static let syncStatusScript = """
    echo "active=$(systemctl is-active vnsync 2>/dev/null)"
    cat /run/vector/sync.json 2>/dev/null
    """
    static let syncResetScript = "sudo -n /usr/local/bin/vnsync reset; sleep 1.2\n" + syncStatusScript
    /// name is checked alphanumeric by the caller
    static func syncMasterScript(_ name: String) -> String { "sudo -n /usr/local/bin/vnsync master \(name); sleep 1.5\n" + syncStatusScript }
}

struct SyncSheet: View {
    @ObservedObject var model: AppModel
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var masterChoices: [String] {
        let st = model.syncStatus
        var names = (st?.devices ?? []).filter { $0.connected || $0.master }.map(\.name)
        if let m = st?.master, !m.isEmpty, !names.contains(m) { names.insert(m, at: 0) }
        return names
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sync Setup").font(.title2)
            Text("Interfaces connected with the SYNC cable share one time base. One interface sends a pulse every second; vnsync measures each interface's drift against the master and the constant offset between interfaces from CAN frames they both receive.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Picker("Master (time base)", selection: Binding(get: { model.syncStatus?.master ?? "" }, set: { model.setSyncMaster($0) })) {
                    ForEach(masterChoices, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 280)
                .help("The reference time base. Any interface on the SYNC cable can be the master; all others are mapped onto its clock.")
                Text("Pulses from: \(model.syncStatus?.pulse_source.flatMap { $0.isEmpty ? nil : $0 } ?? "none (vn1640d -S not set)")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    Text("Interface").bold(); Text("SYNC cable").bold(); Text("Drift").bold()
                    Text("Pulse fit").bold(); Text("Offset (shared frames)").bold()
                }
                Divider().gridCellColumns(5)
                ForEach(model.syncStatus?.devices ?? []) { d in
                    GridRow {
                        Text(d.name + (d.master ? " (master)" : ""))
                        Text(d.connected ? "connected" : "not connected").foregroundStyle(d.connected ? Color.green : Color.secondary)
                        Text(d.drift_ppm.map { String(format: "%+.2f ppm", $0) } ?? (d.master ? "reference" : "–")).monospacedDigit()
                        Text(d.residual_rms_ns.map { String(format: "±%.0f ns (%d pulses)", $0, d.fit_pulses ?? 0) } ?? "–").monospacedDigit()
                        Text(d.frame_offset_ns.map { String(format: "%.0f ns, spread %.0f ns", $0, d.frame_spread_ns ?? 0) }
                             ?? (d.master || !d.connected ? "–" : "waiting for a shared CAN frame")).monospacedDigit()
                    }
                }
            }
            if model.syncStatus?.devices.isEmpty ?? true {
                Text(model.syncError ?? "No data yet – is vnsync running in the VM and the bridges sending?").foregroundStyle(.secondary)
            }
            Toggle("Compensate: show and save received frames in the common time base", isOn: $model.syncCompensate)
                .toggleStyle(.checkbox)
            if model.syncCompensate {
                Text(model.syncStream.running ? "Active · \(model.syncStream.matched) frames re-stamped" : "Starts with Connect")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let e = model.syncError { Text(e).foregroundStyle(.red).font(.caption).lineLimit(3) }
            HStack {
                Button("Re-measure Offsets") { model.refreshSync(reset: true) }
                    .help("Forget the measured constant offsets; vnsync measures them again from the next shared CAN frames")
                Button("Refresh") { model.refreshSync() }
                Spacer()
                Button("Close") { model.showSync = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720)
        .onAppear { model.refreshSync() }
        .onReceive(timer) { _ in model.refreshSync() }
    }
}
