import AppKit
import Foundation

@main
enum Main {
    static func main() {
        if let i = CommandLine.arguments.firstIndex(of: "--print-apply-script"), i + 1 < CommandLine.arguments.count {
            // for testing the remote script without touching the service
            print(DaemonControl.applyScript(args: DaemonControl.buildArgs(DaemonControl.parseArgs(CommandLine.arguments[i + 1]))))
        } else if let i = CommandLine.arguments.firstIndex(of: "--dbc-tool") {
            DBCTool.run(Array(CommandLine.arguments[(i + 1)...]))
        } else if let i = CommandLine.arguments.firstIndex(of: "--trace-tool") {
            TraceTool.run(Array(CommandLine.arguments[(i + 1)...]))
        } else if CommandLine.arguments.contains("--caltest") {
            MainActor.assumeIsolated { CalTest.run() }
        } else if CommandLine.arguments.contains("--selftest") {
            MainActor.assumeIsolated { SelfTest.run() }
        } else {
            BusTapApp.main()
        }
    }
}

/// Headless check of the network logic against a live socketcand (no UI). It TRANSMITS on both channels,
/// so point it at vcans that are not bridged to a real bus:
///   BusTap --selftest host port chA chB
/// Expects a foreign traffic generator on chA sending ID 0x555 (e.g. `cangen vcanA -g 10 -I 555 -L 4`).
@MainActor
enum SelfTest {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        print((ok ? "OK    " : "FAIL  ") + what)
        fflush(stdout)
        if !ok { failures += 1 }
    }

    static func wait(_ s: Double, until cond: (() -> Bool)? = nil) {
        let end = Date().addingTimeInterval(s)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if let cond, cond() { return }
        }
    }

    static func run() {
        let a = CommandLine.arguments.filter { !$0.hasPrefix("-") }
        guard a.count >= 5, let port = Int(a[2]), let chA = Int(a[3]), let chB = Int(a[4]) else {
            print("usage: BusTap --selftest host port chA chB"); exit(2)
        }
        let m = AppModel()
        let saved = (m.txRows, m.host, m.port, m.channels)
        func restore() { m.txRows = saved.0; m.host = saved.1; m.port = saved.2; m.channels = saved.3 }
        m.host = a[1]; m.port = port; m.channels = [chA, chB]
        let A = UInt8(chA), B = UInt8(chB)
        print("Selftest: \(m.host):\(m.port) vcan\(chA) + vcan\(chB)")

        m.connect()
        wait(6) { m.connected }
        check(m.connected && m.connectedChannels == [chA, chB].sorted(), "two channels connected (\(m.status))")
        guard m.connected else { restore(); exit(1) }

        m.txRows = [
            TxRow(cyclic: true, channel: chA, intervalMs: 20, canID: "123", ext: true, data: "AA BB", name: "a-ext"),
            TxRow(cyclic: true, channel: chB, intervalMs: 50, canID: "123", ext: true, data: "01", name: "b-same-id"),
            TxRow(cyclic: true, channel: chA, intervalMs: 10, canID: "0x123", ext: true, data: "02", name: "dup"),
            TxRow(cyclic: false, channel: chB, intervalMs: 100, canID: "321", ext: false, data: "11 22 33", name: "once"),
        ]
        for r in m.txRows { m.applyRow(r.id) }
        check(m.activeCount == 2 && !m.txRows[2].cyclic, "same ID on two channels allowed, duplicate on one channel refused")
        m.clear()
        wait(2.0)
        let aTx = m.frames.filter { $0.channel == A && $0.id == 0x123 }
        let bTx = m.frames.filter { $0.channel == B && $0.id == 0x123 }
        let aRx = m.frames.filter { $0.id == 0x555 }
        check(aTx.count > 30 && aTx.allSatisfy { $0.isTx && $0.data == [0xAA, 0xBB] },
              "CH\(chA + 1) 0x123/20 ms: \(aTx.count) frames, all Tx")
        check(bTx.count > 15 && bTx.allSatisfy { $0.isTx && $0.data == [0x01] },
              "CH\(chB + 1) 0x123/50 ms: \(bTx.count) frames, all Tx, own channel")
        check(aRx.count > 50 && aRx.allSatisfy { !$0.isTx && $0.channel == A },
              "foreign 0x555 during Tx: \(aRx.count) frames, all Rx on CH\(chA + 1)")
        let dts = aTx.dropFirst().map { $0.dtSameID * 1000 }
        if let lo = dts.min(), let hi = dts.max() {
            let avg = dts.reduce(0, +) / Double(dts.count)
            // Timer accuracy is a property of the VM (seen 20.03 ms and 23.3 ms avg on different runs), not of the app.
            print(String(format: "%@ period CH%d 0x123 (20 ms): min %.3f / avg %.3f / max %.3f ms",
                         abs(avg - 20) < 0.5 ? "INFO " : "WARN ", chA + 1, lo, avg, hi))
        }

        m.dirFilter = .tx
        check(!m.visible.isEmpty && m.visible.allSatisfy { m.frames[$0].isTx }, "Tx filter: \(m.visible.count) rows")
        m.dirFilter = .rx
        check(!m.visible.isEmpty && m.visible.allSatisfy { !m.frames[$0].isTx }, "Rx filter: \(m.visible.count) rows")
        m.dirFilter = .all

        m.txRows[0].data = "CC"
        m.applyRow(m.txRows[0].id)
        m.clear(); wait(0.5)
        check(m.frames.contains { $0.channel == A && $0.id == 0x123 && $0.data == [0xCC] && $0.isTx },
              "data change while running is applied and still marked Tx")

        m.stopAllCyclic()
        wait(0.3); m.clear(); wait(0.8)
        check(!m.frames.contains { $0.id == 0x123 }, "Stop All stops every cycle")

        m.sendOnce(m.txRows[3].id)
        wait(1.0) { m.frames.contains { $0.id == 0x321 } }
        let once = m.frames.filter { $0.id == 0x321 }
        check(once.count == 1 && once[0].isTx && once[0].channel == B, "one-shot 0x321 on CH\(chB + 1), marked Tx")

        // Fast cycle, then stop: frames still in flight must stay Tx; a foreign identical frame afterwards is Rx.
        m.txRows.append(TxRow(cyclic: true, channel: chA, intervalMs: 1, canID: "2000", ext: true,
                              data: "00 00 00 00 00 00 08 00", name: "fast"))
        m.applyRow(m.txRows[4].id)
        m.clear(); wait(1.5)
        m.txRows[4].cyclic = false
        m.applyRow(m.txRows[4].id)
        wait(1.0)
        let fast = m.frames.filter { $0.id == 0x2000 }
        check(fast.count > 100 && fast.allSatisfy { $0.isTx },
              "1 ms cycle then stop: \(fast.count) frames, Rx among them: \(fast.filter { !$0.isTx }.count)")
        if let target = ProcessInfo.processInfo.environment["BUSTAP_SSH"] {
            var done = false
            DaemonControl.run(target: target, script: "cansend vcan\(chA) 00002000#0000000000000800") { _, err in
                if let err { print(err) }; done = true
            }
            wait(5) { done }
            wait(0.5)
            let after = m.frames.filter { $0.id == 0x2000 }.dropFirst(fast.count)
            check(after.count == 1 && !after.first!.isTx, "identical foreign frame 1.5 s after stop is Rx (\(after.count))")
        }

        // E2E Profile 1 on CH A: the counter cycle is sent by the VM kernel via the sequence helper (ssh).
        var e2e = E2EConfig(); e2e.profile = .p01; e2e.dataID = "0123"
        let payload: [UInt8] = [0, 0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
        m.txRows.append(TxRow(cyclic: true, channel: chA, intervalMs: 10, canID: "2E2", data: "00 00 11 22 33 44 55 66", name: "e2e"))
        let ei = m.txRows.count - 1
        m.txRows[ei].e2e = e2e
        m.applyRow(m.txRows[ei].id)
        wait(1.0); m.clear(); wait(1.5)
        let ef = m.frames.filter { $0.id == 0x2E2 && $0.channel == A }
        let ctr = ef.map { Int($0.data[1] & 0x0F) }
        check(ef.count > 60 && ef.allSatisfy { $0.isTx }, "E2E P01 cycle: \(ef.count) frames, all Tx")
        check(ef.allSatisfy { $0.data == e2e.protect(payload, counter: Int($0.data[1] & 0x0F)) }, "E2E P01: every CRC matches its counter")
        check(zip(ctr, ctr.dropFirst()).allSatisfy { ($0 + 1) % 15 == $1 } && Set(ctr).count == 15,
              "E2E P01: counter runs 0…14 without gaps (\(ctr.prefix(17).map(String.init).joined(separator: ",")))")
        m.txRows[ei].cyclic = false
        m.applyRow(m.txRows[ei].id)
        wait(1.0); m.clear(); wait(0.8)
        check(!m.frames.contains { $0.id == 0x2E2 }, "E2E cycle stops")
        m.sendOnce(m.txRows[ei].id); m.sendOnce(m.txRows[ei].id)
        wait(1.0) { m.frames.filter { $0.id == 0x2E2 }.count >= 2 }
        let eo = m.frames.filter { $0.id == 0x2E2 }
        check(eo.count == 2 && eo.allSatisfy { $0.isTx } && eo.map { $0.data[1] & 0x0F } == [0, 1]
              && eo.allSatisfy { $0.data == e2e.protect(payload, counter: Int($0.data[1] & 0x0F)) },
              "E2E one-shot sends count 0, 1 with valid CRC, marked Tx")

        m.txRows[0].cyclic = true
        m.applyRow(m.txRows[0].id)
        m.txRows[ei].cyclic = true
        m.applyRow(m.txRows[ei].id)
        wait(0.8)
        m.disconnect()
        wait(0.3)
        let probe = AppModel()
        probe.host = m.host; probe.port = m.port; probe.channels = [chA]
        probe.connect(); wait(6) { probe.connected }
        probe.clear(); wait(0.8)
        check(probe.connected && !probe.frames.contains { $0.id == 0x123 }, "after disconnect the cycle in the VM is gone")
        check(!probe.frames.contains { $0.id == 0x2E2 }, "after disconnect the E2E cycle in the VM is gone")
        probe.disconnect()

        print(failures == 0 ? "RESULT: all OK" : "RESULT: \(failures) failure(s)")
        restore()
        probe.channels = saved.3
        exit(failures == 0 ? 0 : 1)
    }
}

/// Headless check of the XCP/CCP master against a simulated ECU (tools/ecu_sim.py) on an isolated vcan:
///   BusTap --caltest host port ch file.a2l Name=raw … [lockedmsg] [fallback]
@MainActor
enum CalTest {
    static func run() {
        let a = CommandLine.arguments.filter { !$0.hasPrefix("--") }
        guard a.count >= 5, let port = Int(a[2]), let ch = Int(a[3]) else {
            print("usage: BusTap --caltest host port ch file.a2l Name=raw …"); exit(2)
        }
        let d = UserDefaults.standard
        let saved = (d.object(forKey: "calA2L"), d.object(forKey: "calChannel"))
        let m = AppModel()
        let savedApp = (m.host, m.port, m.channels)
        func restore() {
            m.host = savedApp.0; m.port = savedApp.1; m.channels = savedApp.2
            if let v = saved.0 { d.set(v, forKey: "calA2L") } else { d.removeObject(forKey: "calA2L") }
            if let v = saved.1 { d.set(v, forKey: "calChannel") } else { d.removeObject(forKey: "calChannel") }
        }
        m.host = a[1]; m.port = port; m.channels = [ch]
        m.connect()
        SelfTest.wait(6) { m.connected }
        SelfTest.check(m.connected, "connected (\(m.status))")
        guard m.connected else { restore(); exit(1) }
        let cal = m.cal
        cal.load(URL(fileURLWithPath: a[4]))
        cal.channel = ch
        let expect = a.dropFirst(5).filter { $0.contains("=") }.map { $0.split(separator: "=").map(String.init) }
        let flags = Set(a.dropFirst(5).filter { !$0.contains("=") })
        cal.selected = Set(expect.map { $0[0] })
        cal.intervalMs = 50
        m.clear()
        cal.start()
        SelfTest.wait(4) { expect.allSatisfy { cal.values[$0[0]] != nil } && cal.values.values.allSatisfy { _ in true } && flags.isEmpty
            ? true : (cal.statusError) }
        SelfTest.wait(0.6)
        if flags.contains("lockedmsg") {
            SelfTest.check(cal.statusError && cal.status.contains("seed & key"), "locked ECU reported: \(cal.status)")
        } else {
            for e in expect {
                let v = cal.values[e[0]]
                SelfTest.check(v?.raw == Double(e[1]), "\(e[0]) raw \(v?.raw.map { String($0) } ?? "nil") = \(e[1]) → \(v?.text ?? "") \(v?.unit ?? "")")
            }
            SelfTest.check(!cal.statusError, "status: \(cal.status)")
            if flags.contains("fallback") { SelfTest.check(cal.status.contains("SET_MTA") || m.frames.contains { $0.data.first == 0xF6 || $0.data.first == 0x02 }, "fallback SET_MTA + UPLOAD used") }
        }
        let t = cal.target!
        let master = m.frames.filter { $0.id == t.masterID }
        let slave = m.frames.filter { $0.id == t.slaveID }
        SelfTest.check(!master.isEmpty && master.allSatisfy { $0.isTx }, "\(master.count) master frames, all Tx")
        SelfTest.check(!slave.isEmpty && slave.allSatisfy { !$0.isTx }, "\(slave.count) slave frames, all Rx")
        if let i = m.frames.lastIndex(where: { $0.id == t.slaveID && $0.data.first == 0xFF }) {
            print("note: " + (cal.note(m.frames[i], index: i) ?? "nil"))
        }
        if let i = m.frames.lastIndex(where: { $0.id == t.masterID }) { print("note: " + (cal.note(m.frames[i], index: i) ?? "nil")) }
        cal.stop()
        SelfTest.wait(0.5)
        SelfTest.check(m.frames.last { $0.id == t.masterID }.map { $0.data.first == 0xFE || $0.data.first == 0x07 } ?? false, "DISCONNECT sent on stop")
        m.disconnect()
        print(SelfTest.failures == 0 ? "RESULT: all OK" : "RESULT: \(SelfTest.failures) failure(s)")
        restore()
        exit(SelfTest.failures == 0 ? 0 : 1)
    }
}

/// Trace file checks without UI:
///   BusTap --trace-tool sample FMT out      writes the fixed test trace (all frame kinds) as FMT (asc blf mf4 pcapng pcap candump)
///   BusTap --trace-tool dump in             prints the frames BusTap reads from a file (any supported format)
///   BusTap --trace-tool convert in FMT out  reads any format, writes FMT
enum TraceTool {
    static func sampleFrames() -> [CANFrame] {
        let t = 1_766_000_000.123456
        return [
            CANFrame(channel: 0, isTx: false, time: t, id: 0x123, ext: false, data: [0x11, 0x22, 0x33, 0x44]),
            CANFrame(channel: 1, isTx: true, time: t + 0.0105, id: 0x1ABCDEF0, ext: true, data: [1, 2, 3, 4, 5, 6, 7, 8]),
            CANFrame(channel: 2, isTx: false, time: t + 0.02, id: 0x7FF, ext: false, data: []),
            CANFrame(channel: 3, isTx: true, time: t + 0.0300015, id: 0x2E2, ext: false, fd: true, brs: true, data: Array(0..<12)),
            CANFrame(channel: 1, isTx: false, time: t + 0.04, id: 0x18DAF110, ext: true, fd: true, brs: false, data: Array(0..<64)),
            CANFrame(channel: 0, isTx: false, time: t + 0.05, id: 0, ext: false, isError: true, data: []),
            CANFrame(channel: 0, isTx: true, time: t + 1.5, id: 0x000, ext: false, data: [0xFF]),
        ]
    }

    static func format(_ s: String) -> AppModel.TraceFormat? { AppModel.TraceFormat.allCases.first { $0.ext == s || "\($0)" == s } }

    static func line(_ f: CANFrame) -> String {
        let id = f.isError ? "ERR" : String(format: f.ext ? "%08X" : "%03X", f.id) + (f.ext ? "x" : "")
        return String(format: "%.6f", f.time) + " CH\(Int(f.channel) + 1) " + (f.isTx ? "Tx" : "Rx") + " " + id
            + (f.fd ? (f.brs ? " FD+BRS" : " FD") : "") + " [\(f.data.count)] " + f.data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    static func run(_ a: [String]) {
        do {
            switch a.first {
            case "sample" where a.count == 3:
                guard let f = format(a[1]) else { print("unknown format"); exit(2) }
                try f.render(sampleFrames()).write(to: URL(fileURLWithPath: a[2]))
            case "big" where a.count == 4:                    // N frames, for container / block size checks
                guard let f = format(a[1]), let n = Int(a[3]) else { exit(2) }
                let fr = (0..<n).map { i in CANFrame(channel: UInt8(i % 4), isTx: i % 3 == 0, time: 1_766_000_000 + Double(i) * 0.001,
                                                    id: UInt32(i % 0x7FF), ext: false, data: (0..<8).map { UInt8(truncatingIfNeeded: i >> $0) }) }
                try f.render(fr).write(to: URL(fileURLWithPath: a[2]))
            case "dump" where a.count == 2:
                let r = try TraceFile.load(URL(fileURLWithPath: a[1]))
                print("format \(r.format), \(r.frames.count) frames, skipped \(r.skipped)" + (r.notes.isEmpty ? "" : ", " + r.notes.joined(separator: "; ")))
                for f in r.frames { print(line(f)) }
            case "convert" where a.count == 4:
                guard let f = format(a[2]) else { print("unknown format"); exit(2) }
                let r = try TraceFile.load(URL(fileURLWithPath: a[1]))
                try f.render(r.frames).write(to: URL(fileURLWithPath: a[3]))
            default:
                print("usage: BusTap --trace-tool sample FMT out | dump in | convert in FMT out"); exit(2)
            }
        } catch {
            print("error: \(error.localizedDescription)"); exit(1)
        }
        exit(0)
    }
}

/// DBC checks without UI:  BusTap --dbc-tool file.dbc [ID[x] hexdata]
enum DBCTool {
    static func run(_ a: [String]) {
        guard let path = a.first, let f = try? DBCParser.load(url: URL(fileURLWithPath: path)) else { print("cannot read DBC"); exit(1) }
        let sigs = f.messages.values.reduce(0) { $0 + $1.signals.count }
        let vals = f.messages.values.reduce(0) { $0 + $1.signals.filter { !$0.values.isEmpty }.count }
        print("\(f.fileName): \(f.messages.count) messages, \(sigs) signals, \(vals) with value tables, \(f.nodes.count) nodes")
        if a.count >= 3 {
            let ext = a[1].lowercased().hasSuffix("x")
            guard let id = UInt32(ext ? String(a[1].dropLast()) : a[1], radix: 16) else { exit(2) }
            var data: [UInt8] = []
            var it = a[2].makeIterator()
            while let x = it.next(), let y = it.next(), let v = UInt8(String([x, y]), radix: 16) { data.append(v) }
            guard let m = f.message(id: id, ext: ext) else { print("no message"); exit(1) }
            print("\(m.name) (\(m.sender), dlc \(m.dlc))" + (m.comment.isEmpty ? "" : " – \(m.comment)"))
            for (s, r) in m.decode(data) { print("  \(s.name) = \(s.text(r))   raw \(r)") }
        }
        exit(0)
    }
}
