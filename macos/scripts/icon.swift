import AppKit
// Draws the app icon (two linked rounded squares) at every size macOS needs.
let out = CommandLine.arguments[1]
for px in [16, 32, 64, 128, 256, 512, 1024] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let box = NSBezierPath(roundedRect: NSRect(x: s * 0.09, y: s * 0.09, width: s * 0.82, height: s * 0.82), xRadius: s * 0.185, yRadius: s * 0.185)
    NSGradient(starting: NSColor(red: 0.10, green: 0.42, blue: 0.46, alpha: 1), ending: NSColor(red: 0.05, green: 0.24, blue: 0.31, alpha: 1))!.draw(in: box, angle: -90)
    NSColor.white.setStroke()
    for x in [0.25, 0.43] {
        let p = NSBezierPath(roundedRect: NSRect(x: s * x, y: s * 0.37, width: s * 0.32, height: s * 0.26), xRadius: s * 0.13, yRadius: s * 0.13)
        p.lineWidth = s * 0.055; p.stroke()
    }
    let png = rep.representation(using: .png, properties: [:])!
    let names = [16: ["16x16"], 32: ["16x16@2x", "32x32"], 64: ["32x32@2x"], 128: ["128x128"], 256: ["128x128@2x", "256x256"], 512: ["256x256@2x", "512x512"], 1024: ["512x512@2x"]][px]!
    for n in names { try! png.write(to: URL(fileURLWithPath: "\(out)/icon_\(n).png")) }
}
