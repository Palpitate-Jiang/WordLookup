import AppKit

func makeIcon(size: CGFloat) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else { img.unlockFocus(); return img }
    ctx.setShouldAntialias(true)

    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.055
    let body = rect.insetBy(dx: inset, dy: inset)
    let radius = size * 0.235

    // 底色圆角方块
    let bg = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
    let grad = NSGradient(colors: [
        NSColor(srgbRed: 0.24, green: 0.49, blue: 0.99, alpha: 1.0),
        NSColor(srgbRed: 0.07, green: 0.24, blue: 0.78, alpha: 1.0)
    ])!
    grad.draw(in: bg, angle: -90)

    // 顶部高光
    let hi = NSBezierPath(roundedRect: NSRect(x: body.minX, y: body.midY,
                                              width: body.width, height: body.height / 2),
                          xRadius: radius, yRadius: radius)
    NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10).setFill()
    hi.fill()

    // 主字母 A
    let aFont = NSFont.systemFont(ofSize: size * 0.44, weight: .bold)
    let aAttr = NSAttributedString(string: "A", attributes: [
        .font: aFont,
        .foregroundColor: NSColor.white
    ])
    let aSize = aAttr.size()
    aAttr.draw(at: NSPoint(x: (size - aSize.width) / 2 - size * 0.13,
                           y: size * 0.36))

    // 中文「文」
    let wFont = NSFont(name: "PingFangSC-Semibold", size: size * 0.30)
        ?? NSFont.systemFont(ofSize: size * 0.30, weight: .semibold)
    let wAttr = NSAttributedString(string: "文", attributes: [
        .font: wFont,
        .foregroundColor: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
    ])
    let wSize = wAttr.size()
    wAttr.draw(at: NSPoint(x: (size - wSize.width) / 2 + size * 0.19,
                           y: size * 0.30))

    // 底部细线
    let line = NSBezierPath()
    line.move(to: NSPoint(x: size * 0.30, y: size * 0.27))
    line.line(to: NSPoint(x: size * 0.70, y: size * 0.27))
    line.lineWidth = max(1, size * 0.014)
    line.lineCapStyle = .round
    NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55).setStroke()
    line.stroke()

    img.unlockFocus()
    return img
}

func png(_ img: NSImage, _ px: Int) -> Data? {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let img2 = makeIcon(size: CGFloat(px))
    img2.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let iconset = (outDir as NSString).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)

let specs: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")
]
for (px, name) in specs {
    if let d = png(NSImage(), px) {
        try? d.write(to: URL(fileURLWithPath: (iconset as NSString).appendingPathComponent(name)))
    }
}
print("iconset written to \(iconset)")
