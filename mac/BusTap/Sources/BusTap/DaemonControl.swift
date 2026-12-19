import Foundation

/// Per-channel CAN settings of the bridge daemon in the VM (vn1640d).
struct ChannelSetting: Equatable {
    var bitrate: Int
    var listenOnly = false
}

/// What the VM reports about vn1640d.
struct DaemonState: Equatable {
    var active = false
    var args = ""                          // VN1640D_ARGS from /etc/default/vn1640d
    var configured: [Int: ChannelSetting] = [:]
    var bridgeState: [Int: String] = [:]   // vcan index -> state from /run/vector/vn1640a-vcan.json ("active", "not_detected" …)
    var running: [Int: ChannelSetting] = [:]   // from the log lines of the running process
    var devices: [VectorDevice] = []           // Vector USB devices attached to the VM
    var openedPort: String? = nil              // USB port vn1640d opened ("1-1"), from its log
    var bridged: VectorDevice? { devices.first { $0.address == openedPort } }
    var peak = PeakState()
    var vn7610 = PeakState()                   // VN7610 CAN bridged by vn7610d to vcan5 (same file layout as pcand)
    var vn5620 = PeakState()                   // VN5620 CAN bridged by vn5620d to vcan6
    var vn7600: [PeakState] = Array(repeating: PeakState(), count: 3)   // VN7600 CAN1..3 bridged by vn7600d to vcan7..9
}

/// PEAK PCAN-USB bridged by pcand to vcan4 (state from /run/vector/pcan-vcan4.json).
/// Also used for the VN7610 (vn7610d, vcan5, vn7610-vcan5.json) and the VN5620 (vn5620d, vcan6, vn5620-vcan6.json).
struct PeakState: Equatable {
    var present = false                    // 0c72:000c attached to the VM
    var serviceActive = false              // systemd pcand.service
    var args = ""                          // PCAND_ARGS from /etc/default/pcand
    var running: ChannelSetting? = nil     // from the bridge file: pcand is up (service or by hand)
    var serial = ""
    var configured: ChannelSetting {
        let t = args.split(separator: " ").map(String.init)
        var c = ChannelSetting(bitrate: 500_000)
        if let i = t.firstIndex(of: "-b"), i + 1 < t.count, let b = Int(t[i + 1]) { c.bitrate = b }
        c.listenOnly = t.contains("-l")
        return c
    }
    static func args(_ c: ChannelSetting) -> String { "-b \(c.bitrate)" + (c.listenOnly ? " -l" : "") }

    /// All channels of a bridge file, keyed by vcan index (only channels whose state is "active").
    static func parseChannels(_ json: String) -> [Int: ChannelSetting] {
        struct File: Decodable { struct Ch: Decodable { var vcan: String; var bitrate: Int; var listen_only: Bool; var state: String? }; var channels: [Ch] }
        guard let f = try? JSONDecoder().decode(File.self, from: Data(json.utf8)) else { return [:] }
        var m: [Int: ChannelSetting] = [:]
        for c in f.channels where c.vcan.hasPrefix("vcan") && (c.state ?? "active") == "active" {
            if let i = Int(c.vcan.dropFirst(4)) { m[i] = ChannelSetting(bitrate: c.bitrate, listenOnly: c.listen_only) }
        }
        return m
    }

    static func parseBridge(_ json: String) -> (ChannelSetting, String)? {
        struct File: Decodable { struct Ch: Decodable { var bitrate: Int; var listen_only: Bool }; var serial: String?; var channels: [Ch] }
        guard let f = try? JSONDecoder().decode(File.self, from: Data(json.utf8)), let c = f.channels.first else { return nil }
        return (ChannelSetting(bitrate: c.bitrate, listenOnly: c.listen_only), f.serial ?? "")
    }
}

/// A Vector USB device seen in the VM (sysfs).
struct VectorDevice: Equatable {
    var port: String       // USB bus-path, e.g. "1-1"
    var pid: String        // USB product id, e.g. "1071"
    var product: String    // e.g. "Vector VN1640A"
    var serial: String     // USB serial descriptor (empty on VN1640A)
    var address = ""       // libusb "bus-address" as vn1640d logs it, e.g. "1-15"

    var model: String { product.hasPrefix("Vector ") ? String(product.dropFirst(7)) : (product.isEmpty ? "PID \(pid)" : product) }
    var title: String { model + (serial.isEmpty ? "" : " S/N \(serial)") }
}

/// Reads and changes vn1640d settings over ssh (OrbStack's `ubuntu@orb`).
/// vn1640d cannot change bitrates at runtime, so applying means rewriting
/// /etc/default/vn1640d and restarting the service (all channels drop for a few seconds).
enum DaemonControl {
    static let bitrates = [10_000, 20_000, 50_000, 100_000, 125_000, 250_000, 500_000, 800_000, 1_000_000]
    static let channelCount = 4

    static func label(_ bps: Int) -> String {
        bps >= 1_000_000 && bps % 1_000_000 == 0 ? "\(bps / 1_000_000)M" : (bps % 1000 == 0 ? "\(bps / 1000)k" : "\(bps)")
    }

    // MARK: parsing (pure, unit-tested)

    static func parseArgs(_ s: String) -> [Int: ChannelSetting] {
        let t = s.split(separator: " ").map(String.init)
        var def = 500_000
        var per: [Int: Int] = [:]
        var listen: Set<Int> = []
        var i = 0
        while i < t.count {
            let a = t[i], v = i + 1 < t.count ? t[i + 1] : ""
            switch a {
            case "-b": def = Int(v) ?? def; i += 1
            case "-c":
                let p = v.split(separator: ":")
                if p.count == 2, let ch = Int(p[0]), let b = Int(p[1]) { per[ch] = b }
                i += 1
            case "-l": if let ch = Int(v) { listen.insert(ch) }; i += 1
            default: break
            }
            i += 1
        }
        var out: [Int: ChannelSetting] = [:]
        for ch in 0..<channelCount { out[ch] = ChannelSetting(bitrate: per[ch] ?? def, listenOnly: listen.contains(ch)) }
        return out
    }

    static func buildArgs(_ cfg: [Int: ChannelSetting]) -> String {
        let rates = (0..<channelCount).compactMap { cfg[$0]?.bitrate }
        let counts = Dictionary(rates.map { ($0, 1) }, uniquingKeysWith: +)
        let def = counts.max { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }?.key ?? 500_000
        var parts = ["-b \(def)"]
        for ch in 0..<channelCount {
            guard let c = cfg[ch] else { continue }
            if c.bitrate != def { parts.append("-c \(ch):\(c.bitrate)") }
            if c.listenOnly { parts.append("-l \(ch)") }
        }
        return parts.joined(separator: " ")
    }

    /// "vn1640d: Vector CH2 -> vcan1, 500000 bit/s, listen-only"
    static func parseRunning(_ log: String) -> [Int: ChannelSetting] {
        var out: [Int: ChannelSetting] = [:]
        for line in log.split(separator: "\n") {
            guard let r = line.range(of: "Vector CH") else { continue }
            let rest = line[r.upperBound...]
            let num = rest.prefix { $0.isNumber }
            guard let ch1 = Int(num), let comma = rest.firstIndex(of: ",") else { continue }
            let after = rest[rest.index(after: comma)...].trimmingCharacters(in: .whitespaces)
            guard let bps = Int(after.prefix { $0.isNumber }) else { continue }
            out[ch1 - 1] = ChannelSetting(bitrate: bps, listenOnly: after.contains("listen-only"))
        }
        return out
    }

    /// Channel states from the bridge status file written by vn1640d.
    static func parseBridge(_ json: String) -> [Int: String] {
        struct File: Decodable { struct Ch: Decodable { var vcan: String; var state: String }; var channels: [Ch] }
        guard let f = try? JSONDecoder().decode(File.self, from: Data(json.utf8)) else { return [:] }
        var m: [Int: String] = [:]
        for c in f.channels where c.vcan.hasPrefix("vcan") { if let i = Int(c.vcan.dropFirst(4)) { m[i] = c.state } }
        return m
    }

    static func parseState(_ out: String) -> DaemonState {
        var st = DaemonState()
        for line in out.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("active=") { st.active = line.dropFirst(7) == "active" }
            if line.hasPrefix("args=") { st.args = String(line.dropFirst(5)) }
            if line.hasPrefix("dev=") {
                let f = line.dropFirst(4).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                if f.count >= 4 {
                    st.devices.append(VectorDevice(port: f[0], pid: f[1], product: f[2], serial: f[3], address: f.count > 4 ? f[4] : ""))
                }
            }
            if line.hasPrefix("bridge=") { st.bridgeState = parseBridge(String(line.dropFirst(7))) }
            if line.hasPrefix("pactive=") { st.peak.serviceActive = line.dropFirst(8) == "active" }
            if line.hasPrefix("pargs=") { st.peak.args = String(line.dropFirst(6)) }
            if line == "pdev=1" { st.peak.present = true }
            if line.hasPrefix("pbridge="), let (c, s) = PeakState.parseBridge(String(line.dropFirst(8))) { st.peak.running = c; st.peak.serial = s }
            if line.hasPrefix("v7active=") { st.vn7610.serviceActive = line.dropFirst(9) == "active" }
            if line.hasPrefix("v7args=") { st.vn7610.args = String(line.dropFirst(7)) }
            if line == "v7dev=1" { st.vn7610.present = true }
            if line.hasPrefix("v7bridge="), let (c, s) = PeakState.parseBridge(String(line.dropFirst(9))) { st.vn7610.running = c; st.vn7610.serial = s }
            if line.hasPrefix("v5active=") { st.vn5620.serviceActive = line.dropFirst(9) == "active" }
            if line.hasPrefix("v5args=") { st.vn5620.args = String(line.dropFirst(7)) }
            if line == "v5dev=1" { st.vn5620.present = true }
            if line.hasPrefix("v76active=") { for i in 0..<3 { st.vn7600[i].serviceActive = line.dropFirst(10) == "active" } }
            if line.hasPrefix("v76args=") { for i in 0..<3 { st.vn7600[i].args = String(line.dropFirst(8)) } }
            if line == "v76dev=1" { for i in 0..<3 { st.vn7600[i].present = true } }
            if line.hasPrefix("v76bridge=") {
                let m = PeakState.parseChannels(String(line.dropFirst(10)))
                for i in 0..<3 { st.vn7600[i].running = m[7 + i] }
            }
            if line.hasPrefix("v5bridge="), let (c, s) = PeakState.parseBridge(String(line.dropFirst(9))) { st.vn5620.running = c; st.vn5620.serial = s }
            if let r = line.range(of: "vn1640d: opening ") {
                let port = line[r.upperBound...].prefix { !$0.isWhitespace }
                st.openedPort = port.split(separator: ":").first.map(String.init)
            }
        }
        st.configured = parseArgs(st.args)
        st.running = st.active ? parseRunning(out) : [:]
        return st
    }

    // MARK: ssh

    static let readScript = """
    echo "active=$(systemctl is-active vn1640d)"
    . /etc/default/vn1640d 2>/dev/null; echo "args=$VN1640D_ARGS"
    for d in /sys/bus/usb/devices/*; do
      [ -f "$d/idVendor" ] && [ "$(cat $d/idVendor)" = 1248 ] || continue
      echo "dev=$(basename $d)|$(cat $d/idProduct)|$(cat $d/product 2>/dev/null)|$(cat $d/serial 2>/dev/null)|$(cat $d/busnum)-$(cat $d/devnum)"
    done
    P=$(systemctl show -p MainPID --value vn1640d)
    [ "$P" != 0 ] && journalctl _PID=$P -o cat --no-pager 2>/dev/null | grep -E 'Vector CH|vn1640d: opening'
    J=/run/vector/vn1640a-vcan.json; [ -f $J ] && echo "bridge=$(tr -d '\\n' < $J)"
    echo "pactive=$(systemctl is-active pcand 2>/dev/null)"
    ( . /etc/default/pcand 2>/dev/null; echo "pargs=$PCAND_ARGS" )
    grep -qs 0c72 /sys/bus/usb/devices/*/idVendor && echo "pdev=1"
    J=/run/vector/pcan-vcan4.json; [ -f $J ] && echo "pbridge=$(tr -d '\\n' < $J)"
    echo "v7active=$(systemctl is-active vn7610d 2>/dev/null)"
    ( . /etc/default/vn7610d 2>/dev/null; echo "v7args=$VN7610D_ARGS" )
    grep -qsx 1300 $(grep -lsx 1248 /sys/bus/usb/devices/*/idVendor | sed 's/idVendor$/idProduct/') && echo "v7dev=1"
    J=/run/vector/vn7610-vcan5.json; [ -f $J ] && echo "v7bridge=$(tr -d '\\n' < $J)"
    echo "v5active=$(systemctl is-active vn5620d 2>/dev/null)"
    ( . /etc/default/vn5620d 2>/dev/null; echo "v5args=$VN5620D_ARGS" )
    grep -qsx 1212 $(grep -lsx 1248 /sys/bus/usb/devices/*/idVendor | sed 's/idVendor$/idProduct/') && echo "v5dev=1"
    J=/run/vector/vn5620-vcan6.json; [ -f $J ] && echo "v5bridge=$(tr -d '\\n' < $J)"
    echo "v76active=$(systemctl is-active vn7600d 2>/dev/null)"
    ( . /etc/default/vn7600d 2>/dev/null; echo "v76args=$VN7600D_ARGS" )
    grep -qsx 1030 $(grep -lsx 1248 /sys/bus/usb/devices/*/idVendor | sed 's/idVendor$/idProduct/') && echo "v76dev=1"
    J=/run/vector/vn7600-vcan7.json; [ -f $J ] && echo "v76bridge=$(tr -d '\\n' < $J)"
    true
    """

    static func applyScript(args: String) -> String {
        // args contains only digits, spaces, '-', ':' and the letters b/c/l (built by buildArgs)
        """
        set -e
        F=/etc/default/vn1640d
        if sudo -n grep -q '^VN1640D_ARGS=' $F 2>/dev/null; then
          sudo -n sed -i 's/^VN1640D_ARGS=.*/VN1640D_ARGS="\(args)"/' $F
        else
          echo 'VN1640D_ARGS="\(args)"' | sudo -n tee -a $F >/dev/null
        fi
        sudo -n systemctl restart vn1640d
        sleep 4
        """ + "\n" + readScript
    }

    /// Rewrites PCAND_ARGS and restarts pcand (only the PEAK channel drops).
    static func peakApplyScript(args: String) -> String {
        """
        set -e
        echo 'PCAND_ARGS="\(args)"' | sudo -n tee /etc/default/pcand >/dev/null
        sudo -n systemctl restart pcand
        sleep 2
        """ + "\n" + readScript
    }

    static func run(target: String, script: String, timeout: TimeInterval = 20,
                    completion: @escaping (_ output: String?, _ error: String?) -> Void) {
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=4", target, "bash -s"]
            let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
            p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe
            do { try p.run() } catch {
                DispatchQueue.main.async { completion(nil, "ssh: \(error.localizedDescription)") }
                return
            }
            inPipe.fileHandleForWriting.write(script.data(using: .utf8)!)
            try? inPipe.fileHandleForWriting.close()
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            killer.cancel()
            let ok = p.terminationStatus == 0
            let msg = "ssh \(target) failed (\(p.terminationStatus)): \(err.trimmingCharacters(in: .whitespacesAndNewlines))"
            DispatchQueue.main.async { ok ? completion(out, nil) : completion(nil, msg) }
        }
    }
}

