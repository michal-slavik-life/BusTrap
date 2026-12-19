import AppKit
import SwiftUI

/// Receive table backed by NSTableView (SwiftUI Table is too slow for thousands of frames per second).
struct RxTableView: NSViewRepresentable {
    @ObservedObject var model: AppModel

    private static let columns: [(id: String, title: String, width: CGFloat)] = [
        ("nr", "#", 64), ("time", "Time", 110), ("ch", "Ch", 40), ("dir", "Dir", 34), ("id", "CAN ID", 92), ("msg", "Message", 150),
        ("type", "Type", 64), ("len", "Len", 36),
    ] + (0..<8).map { ("d\($0)", "\($0)", 38) } + [("count", "Count", 64), ("notes", "Notes", 420)]

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.rowHeight = 18
        table.intercellSpacing = NSSize(width: 4, height: 1)
        table.style = .plain
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for c in Self.columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(c.id))
            col.title = c.title
            col.width = c.width
            col.minWidth = 24
            table.addTableColumn(col)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let c = context.coordinator
        guard c.lastVersion != model.version || c.lastHex != model.hex || c.lastDelta != (model.deltaTime || model.byID) else { return }
        c.lastVersion = model.version
        c.lastHex = model.hex
        c.lastDelta = model.deltaTime || model.byID
        guard let table = c.table else { return }
        table.reloadData()
        let n = model.visible.count
        if model.autoscroll, !model.byID, n > 0 { table.scrollRowToVisible(n - 1) }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: AppModel
        weak var table: NSTableView?
        var lastVersion = -1
        var lastHex = true
        var lastDelta = false
        private let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

        init(model: AppModel) { self.model = model }

        func numberOfRows(in tableView: NSTableView) -> Int {
            MainActor.assumeIsolated { model.visible.count }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let col = tableColumn?.identifier else { return nil }
            let cell: NSTextField
            if let v = tableView.makeView(withIdentifier: col, owner: nil) as? NSTextField {
                cell = v
            } else {
                cell = NSTextField(labelWithString: "")
                cell.identifier = col
                cell.font = font
                cell.lineBreakMode = .byTruncatingTail
            }
            let (text, color) = MainActor.assumeIsolated { () -> (String, NSColor) in
                let c = content(col.rawValue, row)
                // Tx that never reached the bus: whole row red, like an error in the CANoe trace.
                if row < model.visible.count, model.frames[model.visible[row]].notOnBus, col.rawValue != "nr" { return (c.0, .systemRed) }
                return c
            }
            cell.stringValue = text
            cell.textColor = color
            cell.toolTip = MainActor.assumeIsolated { signalTip(col.rawValue, row) }
            return cell
        }

        /// Full signal list of a DBC message as tooltip on the Message and Notes cells.
        @MainActor
        private func signalTip(_ col: String, _ row: Int) -> String? {
            guard col == "msg" || col == "notes", row < model.visible.count else { return nil }
            let f = model.frames[model.visible[row]]
            guard let m = model.dbcMessage(f) else { return nil }
            var lines = ["\(m.name)  (\(m.sender.isEmpty ? "?" : m.sender))" + (m.comment.isEmpty ? "" : " – " + m.comment)]
            for (s, r) in m.decode(f.data) {
                lines.append("  \(s.name) = \(s.text(r))" + (s.values[s.integer(r)] != nil || s.factor != 1 || s.offset != 0 ? "   (raw \(s.integer(r)))" : "")
                             + (s.comment.isEmpty || s.comment == s.name ? "" : "   // " + s.comment))
            }
            return lines.joined(separator: "\n")
        }

        @MainActor
        private func content(_ col: String, _ row: Int) -> (String, NSColor) {
            guard row < model.visible.count else { return ("", .labelColor) }
            let f = model.frames[model.visible[row]]
            switch col {
            case "nr": return ("\(f.seq)", .secondaryLabelColor)
            case "ch": return (AppModel.channelName(Int(f.channel)), .labelColor)
            case "dir":
                if f.isError { return ("", .labelColor) }
                return f.isTx ? ("Tx", .systemOrange) : ("Rx", .systemGreen)
            case "time":
                if model.deltaTime || model.byID {
                    return (f.dtSameID == 0 ? "—" : String(format: "%.3f ms", f.dtSameID * 1000), .labelColor)
                }
                return (String(format: "%.6f", f.time - (model.t0 ?? f.time)), .labelColor)
            case "id":
                if f.isError { return (String(format: "0x%03X", f.id), .systemRed) }
                return (f.ext ? String(format: "0x%08X", f.id) : String(format: "0x%03X", f.id), .labelColor)
            case "type":
                if f.isError { return ("ERROR", .systemRed) }
                var t = f.ext ? "EXT" : "STD"
                if f.fd { t += f.brs ? " FD+BRS" : " FD" }
                return (t, f.ext ? .systemBlue : .secondaryLabelColor)
            case "count": return (f.isError ? "" : "\(f.count)", .labelColor)
            case "msg": return (model.dbcMessage(f)?.name ?? "", .labelColor)
            case "len": return (f.isError ? "" : "\(f.data.count)", .labelColor)
            case "notes":
                var n = model.txNames[f.chKey] ?? ""
                if f.isError { n = errorText(f.id) }
                if let m = model.dbcMessage(f) {
                    let sig = m.decode(f.data).map { "\($0.signal.name)=\($0.signal.text($0.raw))" }.joined(separator: "  ")
                    n = n.isEmpty ? sig : n + "  " + sig
                }
                if let c = model.cal.note(f, index: model.visible[row]) { n = n.isEmpty ? c : n + "  " + c }
                if f.notOnBus { n = (n.isEmpty ? "" : n + "  ") + "not on bus: \(AppModel.channelName(Int(f.channel))) not connected to the hardware" }
                if f.data.count > 8 {
                    let rest = f.data[8...].map { String(format: "%02X", $0) }.joined(separator: " ")
                    n = (n.isEmpty ? "" : n + "  ") + "+ " + rest
                }
                return (n, f.isError ? .systemRed : .labelColor)
            default:
                guard col.hasPrefix("d"), let i = Int(col.dropFirst()), i < f.data.count else { return ("", .labelColor) }
                return (model.hex ? String(format: "%02X", f.data[i]) : "\(f.data[i])", .labelColor)
            }
        }

        private func errorText(_ cls: UInt32) -> String {
            var p: [String] = []
            if cls & 0x001 != 0 { p.append("TX timeout") }
            if cls & 0x002 != 0 { p.append("lost arbitration") }
            if cls & 0x004 != 0 { p.append("controller") }
            if cls & 0x008 != 0 { p.append("protocol") }
            if cls & 0x010 != 0 { p.append("transceiver") }
            if cls & 0x020 != 0 { p.append("no ACK") }
            if cls & 0x040 != 0 { p.append("bus-off") }
            if cls & 0x080 != 0 { p.append("bus error") }
            if cls & 0x100 != 0 { p.append("restart") }
            return "Error frame: " + (p.isEmpty ? "?" : p.joined(separator: ", "))
        }
    }
}
