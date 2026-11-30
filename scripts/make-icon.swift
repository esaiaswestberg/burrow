// Draws Burrow's app icon (a hare peeking out of its burrow) and writes
// Support/AppIcon.icns. Run with `make icon` after changing the drawing.
//
// Usage: swift scripts/make-icon.swift <output.icns> [preview.png]

import AppKit

func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// An ellipse centred on `center`, rotated by `degrees` around its centre.
func ellipse(_ center: NSPoint, width: CGFloat, height: CGFloat, degrees: CGFloat = 0) -> NSBezierPath {
    let path = NSBezierPath(ovalIn: NSRect(x: -width / 2, y: -height / 2, width: width, height: height))
    var transform = AffineTransform(translationByX: center.x, byY: center.y)
    transform.rotate(byDegrees: degrees)
    path.transform(using: transform)
    return path
}

/// Draws the icon on a 1024 × 1024 canvas (y grows upwards).
func drawIcon() {
    // Squircle-ish tile with the standard macOS margins and a soft shadow.
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.shadowBlurRadius = 28
    shadow.set()
    color(0xF2A65A).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    tile.addClip()

    // Evening sky.
    NSGradient(starting: color(0xFFE2A8), ending: color(0xF39A5B))!.draw(in: tile, angle: -90)

    // The hill, with a band of grass along its top.
    let hill = NSBezierPath()
    hill.move(to: NSPoint(x: 60, y: 60))
    hill.line(to: NSPoint(x: 60, y: 450))
    hill.curve(to: NSPoint(x: 964, y: 430),
               controlPoint1: NSPoint(x: 330, y: 560), controlPoint2: NSPoint(x: 700, y: 560))
    hill.line(to: NSPoint(x: 964, y: 60))
    hill.close()
    NSGradient(starting: color(0x9B6A43), ending: color(0x6A4129))!.draw(in: hill, angle: -90)
    color(0x7FA65A).setStroke()
    let grass = NSBezierPath()
    grass.move(to: NSPoint(x: 60, y: 450))
    grass.curve(to: NSPoint(x: 964, y: 430),
                controlPoint1: NSPoint(x: 330, y: 560), controlPoint2: NSPoint(x: 700, y: 560))
    grass.lineWidth = 34
    grass.stroke()

    // A few pebbles in the soil.
    color(0x5A3622).setFill()
    for (x, y, r) in [(250.0, 230.0, 16.0), (300.0, 190.0, 10.0), (760.0, 250.0, 18.0), (720.0, 200.0, 9.0), (610.0, 170.0, 12.0)] {
        NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: r * 2, height: r * 2)).fill()
    }

    // The burrow's entrance.
    let hole = ellipse(NSPoint(x: 512, y: 360), width: 400, height: 210)
    NSGradient(starting: color(0x140B07), ending: color(0x3A2417))!.draw(in: hole, angle: -90)

    // The hare: visible above the entrance's middle, or inside the entrance.
    // One clip for both (drawing twice leaves a seam): rectangles and ovals
    // wind the same way, so the non-zero rule gives their union.
    let visible = NSBezierPath(rect: NSRect(x: 0, y: 360, width: 1024, height: 664))
    visible.append(hole)
    visible.windingRule = .nonZero
    NSGraphicsContext.saveGraphicsState()
    visible.addClip()
    drawHare()
    NSGraphicsContext.restoreGraphicsState()

    // A thin rim of light around the tile's top edge.
    NSGraphicsContext.restoreGraphicsState()
    color(0xFFFFFF, alpha: 0.18).setStroke()
    tile.lineWidth = 4
    tile.stroke()
}

func drawHare() {
    let fur = color(0xF1E8DC)
    let shade = color(0xD9CBB8)
    let inner = color(0xF3B3AE)

    // Ears, tilted apart, with pink insides.
    let leftEar = ellipse(NSPoint(x: 440, y: 655), width: 96, height: 330, degrees: 11)
    let rightEar = ellipse(NSPoint(x: 590, y: 640), width: 96, height: 310, degrees: -15)
    for ear in [leftEar, rightEar] {
        fur.setFill()
        ear.fill()
    }
    inner.setFill()
    ellipse(NSPoint(x: 442, y: 665), width: 46, height: 250, degrees: 11).fill()
    ellipse(NSPoint(x: 588, y: 650), width: 46, height: 230, degrees: -15).fill()

    // Head, with a slightly darker cheek shadow towards the hole.
    let head = ellipse(NSPoint(x: 512, y: 440), width: 270, height: 225)
    NSGradient(starting: fur, ending: shade)!.draw(in: head, angle: -90)

    // Eyes with highlights.
    color(0x2A1C14).setFill()
    for x in [462.0, 562.0] {
        ellipse(NSPoint(x: x, y: 462), width: 34, height: 40).fill()
    }
    NSColor.white.setFill()
    for x in [469.0, 569.0] {
        ellipse(NSPoint(x: x, y: 472), width: 11, height: 12).fill()
    }

    // Nose and whisker pads.
    inner.setFill()
    ellipse(NSPoint(x: 512, y: 418), width: 34, height: 24).fill()
    color(0xB59C86).setStroke()
    let mouth = NSBezierPath()
    mouth.move(to: NSPoint(x: 512, y: 406))
    mouth.line(to: NSPoint(x: 512, y: 392))
    mouth.move(to: NSPoint(x: 512, y: 392))
    mouth.curve(to: NSPoint(x: 486, y: 384), controlPoint1: NSPoint(x: 506, y: 382), controlPoint2: NSPoint(x: 494, y: 380))
    mouth.move(to: NSPoint(x: 512, y: 392))
    mouth.curve(to: NSPoint(x: 538, y: 384), controlPoint1: NSPoint(x: 518, y: 382), controlPoint2: NSPoint(x: 530, y: 380))
    mouth.lineWidth = 5
    mouth.lineCapStyle = .round
    mouth.stroke()
}

func png(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    context.imageInterpolation = .high
    NSGraphicsContext.current = context
    let scale = CGFloat(size) / 1024
    context.cgContext.scaleBy(x: scale, y: scale)
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let arguments = CommandLine.arguments.dropFirst()
guard let output = arguments.first else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.icns> [preview.png]\n".utf8))
    exit(2)
}

let iconset = FileManager.default.temporaryDirectory.appending(path: "Burrow-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }
for points in [16, 32, 128, 256, 512] {
    try png(size: points).write(to: iconset.appending(path: "icon_\(points)x\(points).png"))
    try png(size: points * 2).write(to: iconset.appending(path: "icon_\(points)x\(points)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { exit(1) }

if arguments.count > 1 {
    try png(size: 1024).write(to: URL(fileURLWithPath: arguments[arguments.index(after: arguments.startIndex)]))
}
print(output)
