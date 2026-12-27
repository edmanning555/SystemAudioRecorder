import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: make_icon <output.iconset>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let inset = s * 0.08
    let bgRect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: s * 0.22, yRadius: s * 0.22)
    let gradient = NSGradient(
        colors: [
            NSColor(calibratedRed: 0.14, green: 0.15, blue: 0.19, alpha: 1.0),
            NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.11, alpha: 1.0),
        ]
    )!
    gradient.draw(in: bgPath, angle: -90)

    NSColor.white.withAlphaComponent(0.14).setStroke()
    bgPath.lineWidth = max(1, s * 0.015)
    bgPath.stroke()

    // Subtle red record ring
    let circleSize = s * 0.54
    let circleRect = NSRect(
        x: (s - circleSize) / 2,
        y: (s - circleSize) / 2,
        width: circleSize,
        height: circleSize
    )
    let ring = NSBezierPath(ovalIn: circleRect)
    NSColor(calibratedRed: 0.95, green: 0.24, blue: 0.24, alpha: 0.95).setFill()
    ring.fill()

    // Crisp white waveform bars inside
    let heights: [CGFloat] = [0.16, 0.28, 0.20, 0.32, 0.18]
    let barWidth = s * 0.045
    let gap = s * 0.032
    let totalWidth = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
    let startX = (s - totalWidth) / 2
    NSColor.white.setFill()
    for (idx, hFrac) in heights.enumerated() {
        let h = s * hFrac
        let x = startX + CGFloat(idx) * (barWidth + gap)
        let y = (s - h) / 2
        let bar = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barWidth, height: h), xRadius: barWidth / 2, yRadius: barWidth / 2)
        bar.fill()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for (name, px) in entries {
    guard let data = renderIcon(size: px) else { continue }
    try data.write(to: iconsetURL.appendingPathComponent(name))
}
