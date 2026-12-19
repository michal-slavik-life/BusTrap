// Draws the BusTap app icon (company colours: black, white, red #e63946) and writes Resources/AppIcon.icns.
// Run: swift tools/make-icon.swift   (needs iconutil, part of macOS)
import AppKit

let red = NSColor(srgbRed: 0xE6 / 255.0, green: 0x39 / 255.0, blue: 0x46 / 255.0, alpha: 1)
let grey = NSColor(srgbRed: 0xD9 / 255.0, green: 0xD9 / 255.0, blue: 0xD9 / 255.0, alpha: 1)

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: s, y: s)
    // macOS icon grid: 824 pt body inside 1024, corner radius ~185
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    NSColor.black.setFill(); shape.fill()
    shape.addClip()
    // red line like the web header
    red.setFill(); NSRect(x: 100, y: 268, width: 824, height: 18).fill()
    // CAN bus: CAN_H (white) and CAN_L (grey) as a differential bit pattern; recessive 1 keeps the lines close,
    // dominant 0 pulls them apart
    let bits = [1, 0, 1, 1, 0, 0, 1, 0, 1]
    let x0: CGFloat = 190, w: CGFloat = 644 / CGFloat(bits.count)
    let mid: CGFloat = 590, rec: CGFloat = 26, dom: CGFloat = 120
    func wave(_ sign: CGFloat, _ c: NSColor) {
        let p = NSBezierPath()
        p.lineWidth = 26; p.lineJoinStyle = .miter; p.lineCapStyle = .butt
        var y = mid + sign * (bits[0] == 0 ? dom : rec)
        p.move(to: NSPoint(x: x0, y: y))
        for (i, b) in bits.enumerated() {
            let ny = mid + sign * (b == 0 ? dom : rec)
            if ny != y { p.line(to: NSPoint(x: x0 + CGFloat(i) * w, y: ny)); y = ny }
            p.line(to: NSPoint(x: x0 + CGFloat(i + 1) * w, y: y))
        }
        c.setStroke(); p.stroke()
    }
    wave(1, .white)
    wave(-1, grey)
    // the "tap": a red probe from the red line up to the bus
    red.setFill()
    NSRect(x: 512 - 9, y: 286, width: 18, height: mid - 120 - 286 - 30).fill()
    NSBezierPath(ovalIn: NSRect(x: 512 - 34, y: mid - 120 - 30 - 34, width: 68, height: 68)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let set = FileManager.default.temporaryDirectory.appendingPathComponent("BusTap-\(UUID().uuidString).iconset")
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for (pt, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
    try! draw(pt * scale).write(to: set.appendingPathComponent(name))
}
try! draw(1024).write(to: root.appendingPathComponent("Resources/AppIcon-1024.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
print(p.terminationStatus == 0 ? "Resources/AppIcon.icns written" : "iconutil failed")
