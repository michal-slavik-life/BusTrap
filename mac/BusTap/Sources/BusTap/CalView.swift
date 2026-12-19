import SwiftUI

/// Menu item that opens the XCP/CCP window.
struct OpenCalWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("XCP / CCP Measurement…") { openWindow(id: "cal") }.keyboardShortcut("m", modifiers: [.command, .shift])
    }
}

/// XCP/CCP measuring from an A2L file.
struct CalView: View {
    @ObservedObject var cal: CalModel
    @ObservedObject var app: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button("Open A2L…") { cal.openPanel() }
                if let f = cal.a2l {
                    Text(f.fileName).font(.headline)
                    Text("· \(f.protocolName) · \(f.measurements.count) measurements").foregroundStyle(.secondary)
                } else {
                    Text("No A2L loaded").foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let f = cal.a2l, let t = cal.target {
                HStack(spacing: 14) {
                    Picker("Channel", selection: $cal.channel) {
                        ForEach(0..<AppModel.channelCount, id: \.self) { Text(AppModel.channelName($0)).tag($0) }
                    }
                    .frame(width: 140)
                    idView(t.proto == .xcp ? "Master" : "CRO", t.masterID, ext: $cal.masterExt)
                    idView(t.proto == .xcp ? "Slave" : "DTO", t.slaveID, ext: $cal.slaveExt)
                    if t.proto == .ccp { Text(String(format: "Station 0x%04X", t.station)).foregroundStyle(.secondary) }
                    LabeledContent("Interval ms") {
                        TextField("", value: $cal.intervalMs, format: .number.grouping(.never)).frame(width: 60)
                    }
                    Spacer()
                    Button(cal.running ? "Stop" : "Start") { cal.running ? cal.stop() : cal.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!cal.running && !app.connected)
                        .help(app.connected ? "CONNECT, then read the ticked measurements every interval" : "Connect the channel in the main window first")
                }
                ForEach(f.notes, id: \.self) { n in
                    Label(n, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                measurementList(f)
            }
            Divider()
            HStack {
                Circle().fill(cal.running ? Color.green : Color.secondary).frame(width: 8, height: 8)
                Text(cal.status).foregroundStyle(cal.statusError ? .red : .primary).lineLimit(2)
                Spacer()
                Text("Frames are also decoded in the Notes column of the receive table.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(minWidth: 860, minHeight: 420)
    }

    private func idView(_ label: String, _ id: UInt32, ext: Binding<Bool>) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            Text(ext.wrappedValue ? String(format: "0x%08X", id) : String(format: "0x%03X", id)).font(.system(.body, design: .monospaced))
            Toggle("EXT", isOn: ext).toggleStyle(.checkbox)
        }
    }

    private func measurementList(_ f: A2LFile) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(get: { cal.selected.count == f.measurements.count },
                                         set: { cal.selected = $0 ? Set(f.measurements.map(\.name)) : [] }))
                    .toggleStyle(.checkbox).labelsHidden().frame(width: 22)
                Text("Name").frame(width: 190, alignment: .leading)
                Text("Type").frame(width: 100, alignment: .leading)
                Text("Address").frame(width: 100, alignment: .leading)
                Text("Value").frame(width: 150, alignment: .trailing)
                Text("Unit").frame(width: 60, alignment: .leading)
                Text("Raw").frame(width: 90, alignment: .trailing)
                Text("Comment").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.vertical, 4)
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(f.measurements) { m in
                        let v = cal.values[m.name]
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(get: { cal.selected.contains(m.name) },
                                                     set: { if $0 { cal.selected.insert(m.name) } else { cal.selected.remove(m.name) } }))
                                .toggleStyle(.checkbox).labelsHidden().frame(width: 22)
                            Text(m.name).frame(width: 190, alignment: .leading).lineLimit(1)
                            Text(m.type.rawValue).frame(width: 100, alignment: .leading).foregroundStyle(.secondary)
                            Text(String(format: "0x%08X", m.address)).font(.system(.body, design: .monospaced)).frame(width: 100, alignment: .leading)
                            Text(v?.text ?? "—").font(.system(.body, design: .monospaced)).frame(width: 150, alignment: .trailing)
                                .foregroundStyle(v?.error == true ? .red : .primary).lineLimit(1).help(v?.text ?? "")
                            Text(f.compu[m.conversion]?.unit ?? "").frame(width: 60, alignment: .leading).foregroundStyle(.secondary)
                            Text(v?.raw.map { String(format: "%.0f", $0) } ?? "").font(.system(.body, design: .monospaced))
                                .frame(width: 90, alignment: .trailing).foregroundStyle(.secondary)
                            Text(m.comment).frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
        }
    }
}
