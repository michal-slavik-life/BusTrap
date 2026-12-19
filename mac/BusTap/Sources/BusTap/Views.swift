import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate()
        // Safety net: if macOS state restoration left us without a window, show it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
            }
        }
    }

    // Clicking the Dock icon with no window open brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // Do not let macOS restore a "no window" state from a previous run.
    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool { false }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

struct BusTapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    init() {
        // Only a bare SwiftPM executable (no bundle) needs this; for BusTap.app it is already set by
        // Info.plist, and changing it this early made the first launch come up without a window.
        if Bundle.main.bundleIdentifier == nil { NSApplication.shared.setActivationPolicy(.regular) }
    }

    var body: some Scene {
        Window("BusTap \(AppVersion.string)", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 980, minHeight: 600)
                .onAppear {
                    if CommandLine.arguments.contains("--connect") { model.connect() }
                    if CommandLine.arguments.contains("--about") { AboutPanel.show() }
                }
        }
        Window("XCP / CCP – BusTap \(AppVersion.string)", id: "cal") {
            CalView(cal: model.cal, app: model)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appInfo) { Button("About BusTap") { AboutPanel.show() } }
            CommandMenu("CAN") {
                Button(model.connected ? "Disconnect" : "Connect") { model.toggleConnection() }
                    .keyboardShortcut("k")
                Button("Clear Receive Table") { model.clear() }.keyboardShortcut("l")
                Button("Open Trace…") { model.openTrace() }.keyboardShortcut("o", modifiers: [.command, .option])
                Button("Save Trace as Vector ASC…") { model.exportTrace(.asc) }.keyboardShortcut("s")
                Button("Save Trace as Vector BLF…") { model.exportTrace(.blf) }
                Button("Save Trace as MF4 (ASAM MDF4)…") { model.exportTrace(.mf4) }
                Button("Save Trace as PCAPNG (Wireshark)…") { model.exportTrace(.pcapng) }
                Button("Save Trace as PCAP…") { model.exportTrace(.pcap) }
                Button("Save Trace as candump Log…") { model.exportTrace(.candump) }
                Divider()
                Button("Open Transmit List…") { model.loadTxList(append: false) }.keyboardShortcut("o")
                Button("Append Transmit List…") { model.loadTxList(append: true) }
                Button("Save Transmit List…") { model.saveTxList() }.keyboardShortcut("s", modifiers: [.command, .shift])
                Divider()
                Button("Stop All Cyclic Transmissions") { model.stopAllCyclic() }.keyboardShortcut(".")
                Divider()
                Button("DBC Files…") { model.showDBCSheet = true }.keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Sync Setup…") { model.showSync = true }
                OpenCalWindowButton()
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ConnectionBar(model: model)
            Divider()
            VSplitView {
                RxPane(model: model).frame(minHeight: 200)
                TxPane(model: model).frame(minHeight: 140, idealHeight: 220)
            }
            Divider()
            StatusBar(model: model)
        }
        .sheet(isPresented: $model.showBitrates) { BitrateSheet(model: model) }
        .sheet(isPresented: $model.showDBCSheet) { DBCSheet(model: model) }
        .sheet(isPresented: $model.showSync) { SyncSheet(model: model) }
        .sheet(isPresented: Binding(get: { model.e2eEditRow != nil }, set: { if !$0 { model.e2eEditRow = nil } })) {
            if let id = model.e2eEditRow, let i = model.txRows.firstIndex(where: { $0.id == id }) {
                E2ESheet(row: $model.txRows[i], model: model)
            }
        }
    }
}

struct InterfaceInfo: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let d = model.daemon {
                if let b = d.bridged {
                    Text("Interface: \(b.title)").font(.body.weight(.semibold))
                    Text("USB 1248:\(b.pid), port \(b.port) in the VM · CH1–CH4 → vcan0–vcan3"
                         + (b.serial.isEmpty ? " · serial number not reported yet" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                } else if d.active {
                    Text("Interface: vn1640d is running, device not identified").foregroundStyle(.secondary)
                } else {
                    Text("Interface: none bridged (vn1640d stopped)").foregroundStyle(.orange)
                }
                let others = d.devices.filter { $0.address != d.openedPort }
                if !others.isEmpty {
                    Text("Also attached, not bridged: " + others.map { "\($0.title) (port \($0.port))" }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.orange)
                }
            } else {
                Text("Interface: unknown (reading from the VM…)").foregroundStyle(.secondary)
            }
        }
    }
}

struct BitrateSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Channel Settings (vn1640d)").font(.headline)
            InterfaceInfo(model: model)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text("Channel"); Text("Running"); Text("Mode"); Text("Bitrate"); Text("Listen only")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(0..<DaemonControl.channelCount, id: \.self) { ch in
                    GridRow {
                        Text("\(model.interfaceName(ch)) (vcan\(ch))")
                        Text(runningText(ch)).monospacedDigit()
                            .foregroundStyle(model.daemon?.running[ch] == nil ? Color.secondary : Color.primary)
                        Picker("", selection: .constant(0)) {
                            Text("CAN").tag(0)
                            Text("CAN FD").tag(1)
                        }
                        .labelsHidden().frame(width: 90).disabled(true)
                        .help("CAN FD needs an FD-capable CANpiggy and FD support in vn1640d/vectord – not available yet")
                        Picker("", selection: bitrateBinding(ch)) {
                            ForEach(DaemonControl.bitrates, id: \.self) { Text(DaemonControl.label($0) + "bit/s").tag($0) }
                        }
                        .labelsHidden().frame(width: 120)
                        Toggle("", isOn: listenBinding(ch)).labelsHidden().toggleStyle(.checkbox)
                    }
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text("\(model.interfaceName(AppModel.peakChannel)) (vcan4)")
                    Text(peakRunning).monospacedDigit()
                        .foregroundStyle(model.daemon?.peak.running == nil ? Color.secondary : Color.primary)
                    Picker("", selection: $model.editPeak.bitrate) {
                        ForEach(DaemonControl.bitrates, id: \.self) { Text(DaemonControl.label($0) + "bit/s").tag($0) }
                    }
                    .labelsHidden().frame(width: 120)
                    Toggle("Listen only", isOn: $model.editPeak.listenOnly).toggleStyle(.checkbox)
                    Button("Apply && Restart pcand") { model.applyPeak() }
                        .disabled(model.daemonBusy || model.daemon?.peak.serviceActive != true || model.editPeak == model.daemon?.peak.configured)
                        .help("Rewrites /etc/default/pcand and restarts pcand; only the PEAK channel drops")
                }
            }
            HStack {
                Text("ssh target")
                TextField("ubuntu@orb", text: $model.sshTarget).frame(width: 160)
                Button("Refresh") { model.refreshDaemon(resetEdit: true) }
                if model.daemonBusy { ProgressView().controlSize(.small) }
            }
            if let e = model.daemonError {
                Text(e).foregroundStyle(.red).font(.caption).lineLimit(3)
            } else if let d = model.daemon {
                Text("vn1640d is \(d.active ? "running" : "stopped") · VN1640D_ARGS=\"\(d.args)\"")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("vn1640d cannot change bitrates while running: Apply rewrites /etc/default/vn1640d and restarts the service. All four channels drop for a few seconds; cyclic jobs keep running on the vcans.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Close") { model.showBitrates = false }.keyboardShortcut(.cancelAction)
                Button("Apply && Restart vn1640d") { confirmApply() }
                    .disabled(model.daemonBusy || model.daemon == nil || model.editCfg == model.daemon?.configured)
            }
        }
        .padding(20)
        .frame(width: 620)
    }

    private var peakRunning: String {
        guard let p = model.daemon?.peak else { return "?" }
        if let r = p.running { return DaemonControl.label(r.bitrate) + "bit/s" + (r.listenOnly ? ", listen only" : "") }
        return p.present ? "pcand stopped" : "not attached"
    }

    private func runningText(_ ch: Int) -> String {
        guard let d = model.daemon else { return "?" }
        guard let r = d.running[ch] else { return d.active ? "not running" : "stopped" }
        return DaemonControl.label(r.bitrate) + "bit/s" + (r.listenOnly ? ", listen only" : "")
    }

    private func bitrateBinding(_ ch: Int) -> Binding<Int> {
        Binding(get: { model.editCfg[ch]?.bitrate ?? 500_000 },
                set: { model.editCfg[ch, default: ChannelSetting(bitrate: $0)].bitrate = $0 })
    }

    private func listenBinding(_ ch: Int) -> Binding<Bool> {
        Binding(get: { model.editCfg[ch]?.listenOnly ?? false },
                set: { model.editCfg[ch, default: ChannelSetting(bitrate: 500_000)].listenOnly = $0 })
    }

    private func confirmApply() {
        let a = NSAlert()
        a.messageText = "Restart vn1640d with new settings?"
        a.informativeText = "VN1640D_ARGS=\"\(DaemonControl.buildArgs(model.editCfg))\"\n\nAll channels stop for a few seconds. Do not do this while someone else is testing on the bus."
        a.addButton(withTitle: "Restart")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { model.applyBitrates() }
    }
}

struct ConnectionBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let locked = model.connected || model.connecting
        HStack(spacing: 10) {
            Button(action: model.toggleConnection) {
                Label(model.connected ? "Disconnect" : (model.connecting ? "Cancel" : "Connect"),
                      systemImage: model.connected ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
            }
            .tint(model.connected ? .green : nil)
            Text("Server")
            TextField("host", text: $model.host).frame(width: 150).disabled(locked)
            TextField("port", value: $model.port, format: .number.grouping(.never)).frame(width: 64).disabled(locked)
            Text("Channels")
            ForEach(0..<AppModel.channelCount, id: \.self) { ch in
                HStack(spacing: 2) {
                    Toggle(AppModel.channelName(ch), isOn: Binding(
                        get: { model.channels.contains(ch) },
                        set: { on in if on { model.channels.insert(ch) } else { model.channels.remove(ch) } }))
                        .disabled(locked)
                    if let b = model.bitrateLabel(ch) {
                        Text(b.text)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(b.live ? Color.primary : Color.secondary)
                    }
                }
                .help("\(model.interfaceName(ch)) = vcan\(ch) in the VM. Bitrate as used by \(ch == AppModel.peakChannel ? "pcand" : ch == AppModel.vn7610Channel ? "vn7610d" : ch == AppModel.vn5620Channel ? "vn5620d" : AppModel.vn7600Channels.contains(ch) ? "vn7600d" : "vn1640d"); “(off)” = channel not running.")
            }
            .toggleStyle(.checkbox)
            Button("Bitrate…") { model.openBitrates() }
                .help("Show and change the CAN bitrate per channel (restarts vn1640d in the VM)")
            Button("Sync…") { model.showSync = true }
                .help("Sync Setup: interfaces on the SYNC cable, their measured drift and offset, compensation of the time stamps")
            Spacer()
            Text("socketcand").font(.caption).foregroundStyle(.secondary)
        }
        .padding(8)
    }
}

struct RxPane: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text("Receive").font(.headline)
                Toggle("Autoscroll", isOn: $model.autoscroll)
                Picker("", selection: $model.byID) {
                    Text("Time").tag(false)
                    Text("By ID").tag(true)
                }
                .pickerStyle(.segmented).frame(width: 120)
                .help("Time: every frame in order. By ID: one row per channel + ID + Rx/Tx, updated in place with the last data, Δt and count; new IDs add rows")
                Toggle("Δt per ID", isOn: $model.deltaTime)
                    .disabled(model.byID)
                    .help("Time since the previous frame with the same ID on the same channel (cycle time check); always on in By ID view")
                Picker("", selection: $model.hex) {
                    Text("HEX").tag(true)
                    Text("DEC").tag(false)
                }
                .pickerStyle(.segmented).frame(width: 110)
                Spacer()
                Toggle("Filter", isOn: $model.filterOn)
                Picker("", selection: $model.dirFilter) {
                    Text("Rx+Tx").tag(DirFilter.all)
                    Text("Rx").tag(DirFilter.rx)
                    Text("Tx").tag(DirFilter.tx)
                }
                .pickerStyle(.segmented).frame(width: 140)
                .help("Tx = frames sent by this app")
                TextField("Search ID, data or name…", text: $model.search)
                    .textFieldStyle(.roundedBorder).frame(width: 200)
                Text("\(model.visible.count)/\(AppModel.capacity)")
                    .monospacedDigit().foregroundStyle(.secondary)
                Button("Clear") { model.clear() }
                Button(model.dbcs.isEmpty ? "DBC…" : "DBC (\(model.dbcs.count))…") { model.showDBCSheet = true }
                    .help("Load DBC files: message and signal names in the receive table")
                Menu("Save…") {
                    ForEach(AppModel.TraceFormat.allCases, id: \.self) { f in
                        Button(f.title + "…") { model.exportTrace(f) }
                    }
                }
                .fixedSize()
                .help("Saves the whole trace: Vector ASC / BLF, MF4, PCAPNG / PCAP or candump log")
            }
            .toggleStyle(.checkbox)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            RxTableView(model: model)
        }
    }
}

struct TxPane: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text("Transmit").font(.headline)
                Text("cycles run in the VM kernel (BCM) and stop on disconnect")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { model.addRow() } label: { Image(systemName: "plus") }
                    .help("Add row")
                Button { model.removeRows(model.txSelection); model.txSelection = [] } label: { Image(systemName: "minus") }
                    .disabled(model.txSelection.isEmpty).help("Delete selected rows")
                Button("Open…") { model.loadTxList(append: false) }
                    .help("Load a transmit list (.json), replacing the current rows")
                Button("Save…") { model.saveTxList() }
                    .help("Save the transmit rows to a .json file")
                Button("Stop All") { model.stopAllCyclic() }
                Button("Send Selected") { model.txSelection.forEach(model.sendOnce) }
                    .disabled(model.txSelection.isEmpty || !model.connected)
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            TxHeader()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach($model.txRows) { $row in
                        TxRowView(row: $row, model: model, selected: model.txSelection.contains(row.id))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if NSEvent.modifierFlags.contains(.command) {
                                    if model.txSelection.contains(row.id) { model.txSelection.remove(row.id) } else { model.txSelection.insert(row.id) }
                                } else {
                                    model.txSelection = [row.id]
                                }
                            }
                    }
                }
            }
        }
    }
}

private enum TxCol {
    static let cyc: CGFloat = 34, ch: CGFloat = 70, ival: CGFloat = 80, id: CGFloat = 100, ext: CGFloat = 40,
               len: CGFloat = 50, data: CGFloat = 210, e2e: CGFloat = 86, send: CGFloat = 84
}

struct TxHeader: View {
    var body: some View {
        HStack(spacing: 6) {
            Text("∞").frame(width: TxCol.cyc).help("Cyclic transmission on")
            Text("Channel").frame(width: TxCol.ch, alignment: .leading)
            Text("Interval ms").frame(width: TxCol.ival, alignment: .leading)
            Text("CAN ID (hex)").frame(width: TxCol.id, alignment: .leading)
            Text("EXT").frame(width: TxCol.ext)
            Text("Len").frame(width: TxCol.len)
            Text("Data (hex)").frame(width: TxCol.data, alignment: .leading)
            Text("E2E").frame(width: TxCol.e2e, alignment: .leading).help("AUTOSAR E2E protection (counter + CRC per frame)")
            Text("Name").frame(maxWidth: .infinity, alignment: .leading)
            Text("").frame(width: TxCol.send)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
    }
}

struct TxRowView: View {
    @Binding var row: TxRow
    @ObservedObject var model: AppModel
    let selected: Bool

    var body: some View {
        let parsed = row.parsed()
        let len: String = { if case .success(let (_, d)) = parsed { return "\(d.count)" }; return "!" }()
        let e2eProblem: String? = {
            guard let e = row.e2e, case .success(let (_, d)) = parsed else { return nil }
            return e.problem(length: d.count)
        }()
        HStack(spacing: 6) {
            Toggle("", isOn: $row.cyclic)
                .toggleStyle(.checkbox).labelsHidden()
                .frame(width: TxCol.cyc)
                .onChange(of: row.cyclic) { model.applyRow(row.id) }
            Picker("", selection: $row.channel) {
                ForEach(0..<AppModel.channelCount, id: \.self) { Text(AppModel.channelName($0)).tag($0) }
            }
            .labelsHidden()
            .frame(width: TxCol.ch)
            .onChange(of: row.channel) { model.applyRow(row.id) }
            TextField("", value: $row.intervalMs, format: .number.grouping(.never))
                .frame(width: TxCol.ival)
                .onSubmit { model.applyRow(row.id) }
            TextField("", text: $row.canID)
                .font(.system(.body, design: .monospaced))
                .frame(width: TxCol.id)
                .onSubmit { model.applyRow(row.id) }
            Toggle("", isOn: $row.ext)
                .toggleStyle(.checkbox).labelsHidden()
                .frame(width: TxCol.ext)
                .onChange(of: row.ext) { model.applyRow(row.id) }
            if case .success(let v) = parsed {
                // DLC 0–8: picking a length trims the data or pads it with 00.
                Picker("", selection: Binding(get: { v.1.count }, set: { n in
                    var b = v.1; if b.count > n { b.removeLast(b.count - n) } else { b += Array(repeating: 0, count: n - b.count) }
                    row.data = b.map { String(format: "%02X", $0) }.joined(separator: " ")
                    model.applyRow(row.id)
                })) { ForEach(0...8, id: \.self) { Text("\($0)").tag($0) } }
                .labelsHidden().frame(width: TxCol.len)
                .help("Data length (DLC 0–8); also follows the number of bytes typed in Data")
            } else {
                Text(len).frame(width: TxCol.len).foregroundStyle(.red)
                    .help({ if case .failure(let e) = parsed { return e }; return "" }())
            }
            TextField("", text: $row.data)
                .font(.system(.body, design: .monospaced))
                .frame(width: TxCol.data)
                .onChange(of: row.data) {
                    let f = TxRow.formatHex(row.data)
                    if f != row.data { row.data = f }
                }
                .onSubmit { model.applyRow(row.id) }
            Button(row.e2e?.label ?? "—") { model.e2eEditRow = row.id }
                .font(.system(.caption, design: .monospaced))
                .frame(width: TxCol.e2e, alignment: .leading)
                .foregroundStyle(e2eProblem != nil ? .red : .primary)
                .help(e2eProblem ?? (row.e2e == nil ? "No E2E protection – click to set up" : "E2E \(row.e2e!.label) – click to edit"))
            TextField("", text: $row.name)
                .frame(maxWidth: .infinity)
            let blocked = model.txBlockReason(row.channel)
            Button("Send now") { model.sendOnce(row.id) }
                .frame(width: TxCol.send)
                .disabled(!model.connected)
                .help(blocked ?? "Sends this frame once now, also while the row is cyclic")
                .overlay(alignment: .leading) {
                    if blocked != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .offset(x: -16).help(blocked ?? "")
                    }
                }
        }
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(selected ? Color.accentColor.opacity(0.18) : (row.cyclic ? Color.green.opacity(0.10) : Color.clear))
    }
}

struct StatusBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack {
            Circle().fill(model.connected ? Color.green : (model.connecting ? Color.orange : Color.gray))
                .frame(width: 8, height: 8)
            Text(model.status)
                .foregroundStyle(model.statusIsError ? Color.red : Color.primary)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("\(model.rateFps) frames/s · \(model.activeCount) cyclic")
                .monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

/// Standard About panel with the contact e-mail.
enum AboutPanel {
    static let email = "michal@slavik.life"

    static func show() {
        let credits = NSMutableAttributedString()
        let center = NSMutableParagraphStyle(); center.alignment = .center
        credits.append(NSAttributedString(string: "Michal Slavik\n", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)]))
        credits.append(NSAttributedString(string: email, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .link: URL(string: "mailto:\(email)")!]))
        credits.addAttribute(.paragraphStyle, value: center, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "BusTap",
            .applicationVersion: AppVersion.string,
            .version: "",
            .credits: credits,
        ])
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// E2E settings of one transmit row.
struct E2ESheet: View {
    @Binding var row: TxRow
    @ObservedObject var model: AppModel

    var body: some View {
        let profile = Binding<E2EProfile?>(
            get: { row.e2e?.profile },
            set: { p in
                guard let p else { row.e2e = nil; return }
                var c = row.e2e ?? E2EConfig()
                c.profile = p
                if !p.modes.isEmpty && !p.modes.contains(c.mode) { c.mode = .both }
                row.e2e = c
            })
        VStack(alignment: .leading, spacing: 12) {
            Text("E2E protection – \(AppModel.channelName(row.channel)) ID \(row.canID)\(row.name.isEmpty ? "" : " (\(row.name))")")
                .font(.headline)
            Picker("Profile", selection: profile) {
                Text("None").tag(E2EProfile?.none)
                ForEach(E2EProfile.allCases) { Text(Self.title($0)).tag(E2EProfile?.some($0)) }
            }
            .frame(width: 420)
            if let e = row.e2e {
                let cfg = Binding<E2EConfig>(get: { row.e2e ?? e }, set: { row.e2e = $0 })
                if e.profile.usesDataIDList {
                    LabeledContent("DataIDList (16 bytes, hex)") {
                        TextField("01 02 03 … 10", text: cfg.dataIDList).font(.system(.body, design: .monospaced)).frame(width: 420)
                    }
                } else {
                    LabeledContent("Data ID (hex)") {
                        TextField("0123", text: cfg.dataID).font(.system(.body, design: .monospaced)).frame(width: 80)
                    }
                }
                if !e.profile.modes.isEmpty {
                    Picker("Data ID mode", selection: cfg.mode) {
                        ForEach(e.profile.modes) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).frame(width: 320)
                }
                Stepper("Header at byte \(e.offset)", value: cfg.offset, in: 0...6)
                Text(Self.layout(e.profile, offset: e.offset)).font(.callout).foregroundStyle(.secondary)
                preview(e)
            } else {
                Text("Without E2E the data is sent unchanged.").foregroundStyle(.secondary)
            }
            Text("The sequence for a full counter cycle is calculated here and sent by the VM kernel (CAN_BCM, multi-frame), so the timing stays in the VM.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { model.e2eEditRow = nil; model.applyRow(row.id) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640)
    }

    @ViewBuilder private func preview(_ e: E2EConfig) -> some View {
        if case .success(let (_, d)) = row.parsed() {
            if let p = e.problem(length: d.count) {
                Text(p).foregroundStyle(.red)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Frames (counter 0, 1, 2 … \(e.profile.counterModulo - 1)):").font(.caption).foregroundStyle(.secondary)
                    ForEach([0, 1, 2, e.profile.counterModulo - 1], id: \.self) { n in
                        Text(String(format: "%3d  ", n) + e.protect(d, counter: n).map { String(format: "%02X", $0) }.joined(separator: " "))
                            .font(.system(.body, design: .monospaced))
                    }
                }
            }
        } else {
            Text("Fix ID / data of the row first.").foregroundStyle(.red)
        }
    }

    static func title(_ p: E2EProfile) -> String {
        switch p {
        case .p01: return "Profile 1 – CRC8 0x1D, counter 0–14"
        case .p02: return "Profile 2 – CRC8 0x2F, DataIDList, counter 0–15 (VW)"
        case .p05: return "Profile 5 – CRC16 0x1021, counter 8 bit"
        case .p11: return "Profile 11 – CRC8 0x1D, counter 0–14"
        case .p22: return "Profile 22 – CRC8 0x2F, DataIDList, counter 0–15"
        }
    }

    static func layout(_ p: E2EProfile, offset o: Int) -> String {
        switch p {
        case .p05: return "CRC16 in bytes \(o)–\(o + 1) (low byte first), counter in byte \(o + 2)."
        default: return "CRC in byte \(o), counter in the low nibble of byte \(o + 1)."
        }
    }
}

/// Loaded DBC files and the channel each one applies to.
struct DBCSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("DBC Files").font(.headline)
            Text("Message names and decoded signals appear in the Message and Notes columns; hover a row for the full signal list.")
                .font(.callout).foregroundStyle(.secondary)
            if model.dbcs.isEmpty {
                Text("No DBC loaded").foregroundStyle(.secondary).padding(.vertical, 8)
            }
            ForEach(model.dbcs) { e in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(e.file.fileName).lineLimit(1).truncationMode(.middle)
                        Text("\(e.file.messages.count) messages, \(e.file.messages.values.reduce(0) { $0 + $1.signals.count }) signals")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .help(e.path)
                    Spacer()
                    Picker("", selection: Binding(get: { e.channel ?? -1 }, set: { model.setDBCChannel(e.id, $0 < 0 ? nil : $0) })) {
                        Text("All channels").tag(-1)
                        ForEach(0..<AppModel.channelCount, id: \.self) { Text(AppModel.channelName($0)).tag($0) }
                    }
                    .frame(width: 140)
                    Button(role: .destructive) { model.removeDBC(e.id) } label: { Image(systemName: "trash") }
                        .help("Remove this DBC")
                }
                Divider()
            }
            HStack {
                Button("Add DBC…") { model.addDBC() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560)
    }
}
