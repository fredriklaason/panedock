import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
func draw(_ pixels: Int) throws -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
        bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    defer { NSGraphicsContext.restoreGraphicsState() }
    let scale = CGFloat(pixels) / 1024
    ctx.cgContext.scaleBy(x: scale, y: scale)
    func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: radius, yRadius: radius)
    }
    func rgb(_ code: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat(code >> 16) / 255, green: CGFloat((code >> 8) & 255) / 255,
            blue: CGFloat(code & 255) / 255, alpha: 1)
    }
    func fill(_ shape: NSBezierPath, _ a: Int, _ b: Int) {
        NSGradient(starting: rgb(a), ending: rgb(b))!.draw(in: shape, angle: -78)
    }
    let base = rounded(100, 100, 824, 824, 189)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 20 * scale
    shadow.shadowOffset = NSSize(width: 0, height: -12 * scale)
    shadow.set()
    rgb(0x10243B).setFill()
    base.fill()
    NSGraphicsContext.restoreGraphicsState()
    fill(base, 0x29466C, 0x0B152B)
    fill(rounded(211, 340, 438, 386, 58), 0x86A3FF, 0x4365EE)
    fill(rounded(375, 268, 438, 362, 58), 0xACFFF6, 0x36C8BE)
    rgb(0x11364B).setFill()
    rounded(409, 305, 370, 242, 28).fill()
    for x in [430, 468, 506] {
        NSBezierPath(ovalIn: NSRect(x: x, y: 578, width: 20, height: 20)).fill()
    }
    rgb(0x98FCF4).setFill()
    rounded(518, 196, 152, 26, 13).fill()
    ctx.flushGraphics()
    return bitmap.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    for multiplier in [1, 2] {
        let suffix = multiplier == 2 ? "@2x" : ""
        try draw(size * multiplier).write(
            to: directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
