// Draws RamClean's app icon and writes the AppIcon asset catalog.
// Run: swift scripts/make-icon.swift   (from the repo root)
import AppKit

let size: CGFloat = 1024

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Four-pointed sparkle centred at `c` with radius `r`.
func sparkle(_ c: CGPoint, _ r: CGFloat) -> NSBezierPath {
    let p = NSBezierPath()
    let w = r * 0.26
    p.move(to: CGPoint(x: c.x, y: c.y + r))
    p.curve(to: CGPoint(x: c.x + r, y: c.y), controlPoint1: CGPoint(x: c.x + w * 0.35, y: c.y + w), controlPoint2: CGPoint(x: c.x + w, y: c.y + w * 0.35))
    p.curve(to: CGPoint(x: c.x, y: c.y - r), controlPoint1: CGPoint(x: c.x + w, y: c.y - w * 0.35), controlPoint2: CGPoint(x: c.x + w * 0.35, y: c.y - w))
    p.curve(to: CGPoint(x: c.x - r, y: c.y), controlPoint1: CGPoint(x: c.x - w * 0.35, y: c.y - w), controlPoint2: CGPoint(x: c.x - w, y: c.y - w * 0.35))
    p.curve(to: CGPoint(x: c.x, y: c.y + r), controlPoint1: CGPoint(x: c.x - w, y: c.y + w * 0.35), controlPoint2: CGPoint(x: c.x - w * 0.35, y: c.y + w))
    p.close()
    return p
}

func withShadow(_ alpha: CGFloat, blur: CGFloat = 22, dy: CGFloat = -12, tint: UInt32 = 0x000000, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow()
    s.shadowColor = color(tint, alpha)
    s.shadowOffset = NSSize(width: 0, height: dy)
    s.shadowBlurRadius = blur
    s.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

/// A curled ram's horn: a tapered spiral with rounded ends, filled in one piece, with ridges and a highlight.
func horn(center c: CGPoint, start: CGFloat, dir: CGFloat, s: CGFloat = 1, ridgeStep: Int = 11, turns: CGFloat = 1.3, roundBase: Bool = false) {
    let steps = 220
    var pts: [CGPoint] = [], widths: [CGFloat] = []
    for i in 0...steps {
        let k = CGFloat(i) / CGFloat(steps)
        let t = k * turns * 2 * .pi
        let r = 140 * s * (1 - k * 0.8)
        let a = start + dir * t
        pts.append(CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)))
        widths.append((86 - 56 * k) * s)
    }
    var outer: [CGPoint] = [], inner: [CGPoint] = []
    for i in pts.indices {
        let a = pts[max(0, i - 1)], b = pts[min(pts.count - 1, i + 1)]
        let len = max(0.001, hypot(b.x - a.x, b.y - a.y))
        let n = CGPoint(x: -(b.y - a.y) / len, y: (b.x - a.x) / len)
        let h = widths[i] / 2
        outer.append(CGPoint(x: pts[i].x + n.x * h, y: pts[i].y + n.y * h))
        inner.append(CGPoint(x: pts[i].x - n.x * h, y: pts[i].y - n.y * h))
    }
    let shape = NSBezierPath()
    // Half-circle cap from `from` round to the opposite side of `p`, bulging along `toward`.
    func cap(_ p: CGPoint, from: CGPoint, toward: CGPoint) -> [CGPoint] {
        let a0 = atan2(from.y - p.y, from.x - p.x), h = hypot(from.x - p.x, from.y - p.y)
        var sign: CGFloat = 1
        let mid = CGPoint(x: cos(a0 + .pi / 2), y: sin(a0 + .pi / 2))
        if mid.x * toward.x + mid.y * toward.y < 0 { sign = -1 }
        return (1..<16).map { j in
            let a = a0 + sign * .pi * CGFloat(j) / 16
            return CGPoint(x: p.x + h * cos(a), y: p.y + h * sin(a))
        }
    }
    let n = pts.count - 1
    shape.move(to: outer[0])
    outer.dropFirst().forEach { shape.line(to: $0) }
    cap(pts[n], from: outer[n], toward: CGPoint(x: pts[n].x - pts[n - 1].x, y: pts[n].y - pts[n - 1].y)).forEach { shape.line(to: $0) }
    inner.reversed().forEach { shape.line(to: $0) }
    if roundBase {
        cap(pts[0], from: inner[0], toward: CGPoint(x: pts[0].x - pts[1].x, y: pts[0].y - pts[1].y)).forEach { shape.line(to: $0) }
    }
    shape.close()
    withShadow(0.28, blur: 20 * s, dy: -10 * s) { color(0xE7B65A).setFill(); shape.fill() }
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    NSGradient(colors: [color(0xFFE29A), color(0xF2BC5C), color(0xC98632)], atLocations: [0, 0.5, 1], colorSpace: .sRGB)!
        .draw(in: shape.bounds.insetBy(dx: -20, dy: -20), angle: -70)
    color(0x9A6224, 0.32).setStroke()
    for i in stride(from: ridgeStep, to: steps - 6, by: ridgeStep) {
        let ridge = NSBezierPath()
        ridge.move(to: inner[i]); ridge.line(to: outer[i])
        ridge.lineWidth = 5 * s * CGFloat(ridgeStep) / 11; ridge.lineCapStyle = .round
        ridge.stroke()
    }
    let shine = NSBezierPath()
    for i in pts.indices {
        let q = CGPoint(x: outer[i].x * 0.72 + pts[i].x * 0.28, y: outer[i].y * 0.72 + pts[i].y * 0.28)
        i == 0 ? shine.move(to: q) : shine.line(to: q)
    }
    shine.lineWidth = 10 * s; shine.lineCapStyle = .round; shine.lineJoinStyle = .round
    color(0xFFFFFF, 0.35).setStroke()
    shine.stroke()
    NSGraphicsContext.restoreGraphicsState()
}

func drawIcon() {
    // Squircle body on the standard macOS 824 pt grid, with a soft drop shadow.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    withShadow(0.35, blur: 24) { color(0x1E1B4B).setFill(); bodyPath.fill() }
    NSGraphicsContext.saveGraphicsState()
    bodyPath.addClip()
    NSGradient(colors: [color(0x312E81), color(0x1E1B4B), color(0x0F172A)], atLocations: [0, 0.5, 1],
               colorSpace: .sRGB)!.draw(in: body, angle: -60)
    NSGradient(starting: color(0xFFFFFF, 0.2), ending: color(0xFFFFFF, 0))!
        .draw(in: NSRect(x: 100, y: 600, width: 824, height: 324), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // One bold golden horn.
    horn(center: CGPoint(x: 500, y: 490), start: 0.9, dir: 1, s: 1.95, ridgeStep: 14, turns: 1.45, roundBase: true)

    // Sparkles: "clean".
    withShadow(0.25, blur: 14, dy: -4, tint: 0x7DD3FC) {
        color(0xFFFFFF).setFill()
        sparkle(CGPoint(x: 792, y: 800), 84).fill()
        sparkle(CGPoint(x: 236, y: 250), 40).fill()
    }
}

func png(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    ctx.imageInterpolation = .high
    NSGraphicsContext.current = ctx
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let set = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
var images: [[String: String]] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        try png(pt * scale).write(to: set.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["version": 1, "author": "xcode"]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: set.appendingPathComponent("Contents.json"))
try JSONSerialization.data(withJSONObject: ["info": ["version": 1, "author": "xcode"]], options: [.prettyPrinted])
    .write(to: URL(fileURLWithPath: "App/Assets.xcassets/Contents.json"))
try png(1024).write(to: URL(fileURLWithPath: "docs/images/icon.png"))
print("Wrote App/Assets.xcassets/AppIcon.appiconset and docs/images/icon.png")
