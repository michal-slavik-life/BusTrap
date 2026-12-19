import Foundation

/// Vector ASC (ASCII log) as read by CANoe / CANalyzer. Layout follows python-can's ASCWriter,
/// which is the de-facto reference for third-party ASC files.
enum ASCFormat {
    static func dateString(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "EEE MMM dd HH:mm:ss"
        let ms = Int((d.timeIntervalSince1970 * 1000).rounded(.down)) % 1000
        let y = Calendar(identifier: .gregorian).component(.year, from: d)
        return f.string(from: d) + String(format: ".%03d %d", ms, y)
    }

    private static func event(_ t: Double, _ msg: String) -> String {
        String(format: "% 9.6f ", t) + msg + "\n"
    }

    /// `frames` may come from several channels; they are written in time order.
    /// ASC channels are 1-based, so vcan0 / Vector CH1 = channel 1.
    static func render(_ frames: [CANFrame]) -> String {
        let sorted = frames.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
        let start = sorted.first?.time ?? Date().timeIntervalSince1970
        let date = dateString(Date(timeIntervalSince1970: start))
        var out = "date \(date)\nbase hex  timestamps absolute\ninternal events logged\n"
        out += "Begin Triggerblock \(date)\n"
        out += event(0, "Start of measurement")
        out.reserveCapacity(out.count + sorted.count * 60)
        for f in sorted {
            let t = max(0, f.time - start)
            let ch = Int(f.channel) + 1
            if f.isError {
                out += event(t, "\(ch)  ErrorFrame")
                continue
            }
            var id = String(f.id, radix: 16, uppercase: true)
            if f.ext { id += "x" }
            let dir = f.isTx ? "Tx" : "Rx"
            let data = f.data.map { String(format: "%02X", $0) }.joined(separator: " ")
            if f.fd {
                let dlc = canFDDLC(f.data.count)
                let flags = (1 << 12) | (f.brs ? 1 << 13 : 0)
                let parts = ["CANFD", pad(String(ch), 3, left: true), pad(dir, 4), pad(id, 8, left: true) + "  " + pad("", 32, left: true),
                             f.brs ? "1" : "0", "0", String(dlc, radix: 16), pad(String(f.data.count), 2, left: true), data,
                             pad("0", 8, left: true), pad("0", 4, left: true), pad(String(flags, radix: 16, uppercase: true), 8, left: true),
                             pad("0", 8, left: true), pad("0", 8, left: true), pad("0", 8, left: true), pad("0", 8, left: true), pad("0", 8, left: true)]
                out += event(t, parts.joined(separator: " "))
            } else {
                out += event(t, "\(ch)  \(pad(id, 15)) \(pad(dir, 4)) d \(String(f.data.count, radix: 16)) \(data)")
            }
        }
        out += "End TriggerBlock\n"
        return out
    }

    private static func pad(_ s: String, _ w: Int, left: Bool = false) -> String {
        guard s.count < w else { return s }
        let p = String(repeating: " ", count: w - s.count)
        return left ? p + s : s + p
    }

    private static func canFDDLC(_ len: Int) -> Int {
        let table = [0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64]
        return table.firstIndex { $0 >= len } ?? 15
    }
}

/// candump -L log format (replayable with canplayer in the VM).
enum CandumpFormat {
    static func render(_ frames: [CANFrame]) -> String {
        var out = ""
        out.reserveCapacity(frames.count * 40)
        for f in frames where !f.isError {
            let id = Socketcand.idString(f.id, ext: f.ext)
            let d = f.data.map { String(format: "%02X", $0) }.joined()
            out += String(format: "(%.6f) ", f.time) + "vcan\(f.channel) " + id + (f.fd ? "##\(f.brs ? 1 : 0)" : "#") + d + "\n"
        }
        return out
    }
}

/// Transmit list file: plain JSON, readable and editable by hand.
struct TxListFile: Codable {
    var format = "bustap-tx-list"
    var version = 1
    var rows: [TxRow]
}
