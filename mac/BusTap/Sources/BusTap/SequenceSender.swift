import Foundation

/// Cyclic transmission of a frame *sequence* (E2E: counter + CRC change every frame), timed by the VM kernel.
///
/// socketcand's BCM `add` repeats one fixed frame, so E2E jobs use a small Python helper that runs in the VM
/// over ssh and registers each job with one CAN_BCM TX_SETUP holding the whole counter cycle (nframes = 15, 16
/// or 256); the kernel sends the next frame on every interval. Nothing is installed in the VM: the script goes
/// over the ssh command line and exits when its stdin closes (Disconnect, quit or crash of BusTap), which closes
/// the BCM sockets and so stops the jobs – the same lifetime as the socketcand BCM connection.
final class SequenceSender {
    var onMessage: ((String, Bool) -> Void)?      // (text, isError), main queue

    private let target: String
    private var proc: Process?
    private var stdin: FileHandle?

    init(target: String) { self.target = target }

    /// Registers or replaces the job (channel = vcan index).
    func setup(channel: Int, id: UInt32, ext: Bool, intervalMs: Int, frames: [[UInt8]]) {
        let cid = ext ? id | 0x8000_0000 : id
        let hex = frames.map { $0.map { String(format: "%02x", $0) }.joined() }.joined(separator: ",")
        write("setup \(channel) \(String(cid, radix: 16)) \(intervalMs * 1000) \(hex)\n")
    }

    func delete(channel: Int, id: UInt32, ext: Bool) {
        guard proc != nil else { return }
        write("delete \(channel) \(String(ext ? id | 0x8000_0000 : id, radix: 16))\n")
    }

    func stop() {
        try? stdin?.close()
        stdin = nil
        if let p = proc {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
        }
        proc = nil
    }

    private func write(_ line: String) {
        if proc == nil { start() }
        stdin?.write(Data(line.utf8))
    }

    private func start() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let b64 = Data(Self.script.utf8).base64EncodedString()
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=4", "-o", "ServerAliveInterval=5", target,
                       "exec python3 -u -c \"$(echo \(b64) | base64 -d)\""]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = outPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            for line in s.split(separator: "\n") where !line.hasPrefix("ok ") {
                let text = String(line)
                DispatchQueue.main.async { self?.onMessage?("E2E sender: " + text, true) }
            }
        }
        p.terminationHandler = { [weak self] pr in
            outPipe.fileHandleForReading.readabilityHandler = nil
            if pr.terminationStatus != 0 {
                DispatchQueue.main.async { self?.onMessage?("E2E sender ended (ssh status \(pr.terminationStatus))", true) }
            }
        }
        do {
            try p.run()
            proc = p
            stdin = inPipe.fileHandleForWriting
        } catch {
            onMessage?("E2E sender: cannot start ssh (\(error.localizedDescription))", true)
        }
    }

    /// Runs in the VM. Commands on stdin:
    ///   setup <vcan-index> <can_id hex, bit 31 = EXT> <interval µs> <frame hex>,<frame hex>,…
    ///   delete <vcan-index> <can_id hex>
    static let script = #"""
import socket, struct, sys
HDR = "@3I4l2I0q"
socks = {}
def sock(ch):
    if ch not in socks:
        s = socket.socket(socket.PF_CAN, socket.SOCK_DGRAM, socket.CAN_BCM)
        s.connect(("vcan%d" % ch,))
        socks[ch] = s
    return socks[ch]
for line in sys.stdin:
    p = line.split()
    if not p:
        continue
    try:
        ch, cid = int(p[1]), int(p[2], 16)
        if p[0] == "setup":
            us = int(p[3])
            frames = [bytes.fromhex(x) for x in p[4].split(",")]
            head = struct.pack(HDR, socket.CAN_BCM_TX_SETUP, socket.CAN_BCM_SETTIMER | socket.CAN_BCM_STARTTIMER,
                               0, 0, 0, us // 1000000, us % 1000000, cid, len(frames))
            body = b"".join(struct.pack("=IB3x8s", cid, len(f), f.ljust(8, b"\0")) for f in frames)
            sock(ch).send(head + body)
        elif p[0] == "delete":
            sock(ch).send(struct.pack(HDR, socket.CAN_BCM_TX_DELETE, 0, 0, 0, 0, 0, 0, cid, 0))
        print("ok", " ".join(p[:3]), flush=True)
    except Exception as e:
        print("error:", " ".join(p[:3]), e, flush=True)
"""#
}
