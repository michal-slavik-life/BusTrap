import AppKit
import Foundation
import UniformTypeIdentifiers

/// State of the XCP/CCP window: loaded A2L, chosen channel/IDs, selected measurements and their latest values.
@MainActor
final class CalModel: ObservableObject {
    unowned let app: AppModel
    @Published private(set) var a2l: A2LFile? = nil
    @Published var channel = UserDefaults.standard.object(forKey: "calChannel") as? Int ?? 0 {
        didSet { UserDefaults.standard.set(channel, forKey: "calChannel") }
    }
    @Published var masterExt = false
    @Published var slaveExt = false
    @Published var intervalMs = 100
    @Published var selected: Set<String> = []
    @Published private(set) var values: [String: CalValue] = [:]
    @Published private(set) var running = false
    @Published private(set) var status = "Load an A2L file"
    @Published private(set) var statusError = false
    @Published private(set) var loadError: String? = nil
    private var master: CalMaster? = nil

    init(app: AppModel) {
        self.app = app
        if let p = UserDefaults.standard.string(forKey: "calA2L"), FileManager.default.fileExists(atPath: p) {
            load(URL(fileURLWithPath: p))
        }
    }

    var proto: CalProto? { a2l?.xcp != nil ? .xcp : a2l?.ccp != nil ? .ccp : nil }

    func openPanel() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [UTType(filenameExtension: "a2l") ?? .plainText, .plainText]
        p.allowsOtherFileTypes = true
        if p.runModal() == .OK, let u = p.url { load(u) }
    }

    func load(_ url: URL) {
        stop()
        do {
            let f = try A2LParser.load(url: url)
            a2l = f
            loadError = nil
            values = [:]
            selected = Set(f.measurements.map(\.name))
            if let x = f.xcp { masterExt = x.master.ext; slaveExt = x.slave.ext }
            if let c = f.ccp { masterExt = c.cro.ext; slaveExt = c.dto.ext }
            UserDefaults.standard.set(url.path, forKey: "calA2L")
            setStatus(proto == nil ? "\(f.fileName): no XCP on CAN or CCP transport found" : "\(f.fileName): \(f.measurements.count) measurements, \(f.protocolName)",
                      error: proto == nil)
        } catch {
            loadError = error.localizedDescription
            setStatus("Cannot read A2L: \(error.localizedDescription)", error: true)
        }
    }

    var target: CalTarget? {
        guard let f = a2l else { return nil }
        if let x = f.xcp {
            return CalTarget(proto: .xcp, channel: channel, masterID: x.master.id, masterExt: masterExt, slaveID: x.slave.id,
                             slaveExt: slaveExt, protoBigEndian: x.bigEndian, modBigEndian: f.modBigEndian)
        }
        if let c = f.ccp {
            return CalTarget(proto: .ccp, channel: channel, masterID: c.cro.id, masterExt: masterExt, slaveID: c.dto.id,
                             slaveExt: slaveExt, station: c.station, protoBigEndian: c.bigEndian, modBigEndian: f.modBigEndian)
        }
        return nil
    }

    func start() {
        stop()
        guard let f = a2l, let t = target else { return }
        guard app.connected, app.connectedChannels.contains(channel) else {
            setStatus("Connect \(AppModel.channelName(channel)) first", error: true); return
        }
        let items = f.measurements.filter { selected.contains($0.name) }.map { CalItem(m: $0, compu: f.compu[$0.conversion]) }
        guard !items.isEmpty else { setStatus("Select at least one measurement", error: true); return }
        let m = CalMaster(target: t, items: items, intervalMs: intervalMs, vtabs: f.vtabs)
        m.send = { [weak self] bytes in
            DispatchQueue.main.async {
                guard let self else { return }
                if !self.app.sendRaw(channel: t.channel, id: t.masterID, ext: t.masterExt, data: bytes) {
                    self.setStatus("Not connected", error: true)
                }
            }
        }
        m.onValue = { [weak self] name, v in self?.values[name] = v }
        m.onStatus = { [weak self] s, e in self?.setStatus(s, error: e); if e { self?.running = false } }
        app.calRouter.set(channel: t.channel, id: t.slaveID) { [weak m] f in m?.receive(f) }
        master = m
        running = true
        m.start()
    }

    func stop() {
        guard let m = master else { return }
        m.stop()
        app.calRouter.clear()
        master = nil
        running = false
        setStatus("Stopped")
    }

    private func setStatus(_ s: String, error: Bool = false) { status = s; statusError = error }

    // MARK: tracer

    /// XCP/CCP meaning of a frame in the receive table (computed when the row is drawn).
    func note(_ f: CANFrame, index: Int) -> String? {
        guard let t = target, Int(f.channel) == t.channel, !f.isError else { return nil }
        let addrBE = t.protoBigEndian
        if f.id == t.masterID { return CalDecode.command(t.proto, f.data, bigEndian: addrBE) }
        guard f.id == t.slaveID else { return nil }
        // the command this answers: the last master frame on this channel before it
        var cmd: [UInt8]? = nil
        var i = index - 1
        let frames = app.frames
        while i >= 0 && i >= index - 400 {
            let g = frames[i]
            if g.channel == f.channel && g.id == t.masterID { cmd = g.data; break }
            i -= 1
        }
        return CalDecode.response(t.proto, f.data, cmd: cmd) { [a2l] c, data in
            guard let a2l else { return nil }
            // value of an uploaded measurement: SHORT_UPLOAD / SHORT_UP carry the address themselves
            let isShort = (t.proto == .xcp && c.first == 0xF4) || (t.proto == .ccp && c.first == 0x0F)
            guard isShort, c.count >= 8 else { return nil }
            let a = CalDecode.address(c[4...7], bigEndian: addrBE)
            guard let m = a2l.measurements.first(where: { $0.address == a }), data.count >= m.type.size else { return nil }
            let raw = m.type.decode(Array(data.prefix(m.type.size)), bigEndian: m.bigEndian ?? a2l.modBigEndian ?? addrBE)
            let ph = a2l.compu[m.conversion]?.physical(raw, vtabs: a2l.vtabs).text ?? String(raw)
            let unit = a2l.compu[m.conversion]?.unit ?? ""
            return "\(m.name) = \(ph)\(unit.isEmpty ? "" : " " + unit)"
        }
    }
}
