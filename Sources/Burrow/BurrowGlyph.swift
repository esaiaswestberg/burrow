import AppKit

/// The menu bar glyph: a hare's head and ears peeking out over the ground,
/// matching the app icon. Outlined when nothing is active, filled when
/// something is. Drawn as a template image so it follows the menu bar's colour.
enum BurrowGlyph {
    static let size = NSSize(width: 18, height: 18)
    private static let lineWidth: CGFloat = 1.2
    /// The ground the hare peeks over.
    private static let groundY: CGFloat = 3

    static func image(active: Bool, accessibilityDescription: String? = nil) -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            draw(active: active)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    /// Draws in black; template rendering recolours it.
    static func draw(active: Bool) {
        NSColor.black.setFill()

        let ground = NSBezierPath(roundedRect: NSRect(x: 1, y: groundY - lineWidth / 2 - 0.4, width: 16, height: lineWidth + 0.4),
                                  xRadius: 0.8, yRadius: 0.8)
        ground.fill()

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: 0, y: groundY + lineWidth, width: size.width, height: size.height)).addClip()
        hare(inset: 0).fill()
        if !active {
            // Hollow it out, leaving an outline of the whole silhouette.
            NSGraphicsContext.current?.compositingOperation = .clear
            hare(inset: lineWidth).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Head and ears as one path (non-zero winding gives their union).
    /// `inset` shrinks every part, for hollowing out.
    private static func hare(inset: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.windingRule = .nonZero
        path.append(ellipse(center: NSPoint(x: 9, y: 6.6), width: 9, height: 7.2, degrees: 0, inset: inset))
        for ear in ears {
            path.append(ellipse(center: ear.center, width: ear.width, height: ear.height, degrees: ear.degrees, inset: inset))
            if inset > 0 {
                // Shrunk ears stop short of the shrunk head; join them along
                // each ear's axis so the hollow is one piece.
                let radians = ear.degrees * .pi / 180
                let down = ear.height / 2 - 0.5
                let joint = NSPoint(x: ear.center.x + sin(radians) * down, y: ear.center.y - cos(radians) * down)
                path.append(ellipse(center: joint, width: ear.width, height: 4, degrees: ear.degrees, inset: inset))
            }
        }
        return path
    }

    private static let ears: [(center: NSPoint, width: CGFloat, height: CGFloat, degrees: CGFloat)] = [
        (NSPoint(x: 6.8, y: 12.1), 3.8, 8.2, 12),
        (NSPoint(x: 11.4, y: 11.8), 3.8, 7.8, -16),
    ]

    private static func ellipse(center: NSPoint, width: CGFloat, height: CGFloat, degrees: CGFloat,
                                inset: CGFloat) -> NSBezierPath {
        let w = width - inset * 2
        let h = height - inset * 2
        let path = NSBezierPath(ovalIn: NSRect(x: -w / 2, y: -h / 2, width: w, height: h))
        var transform = AffineTransform(translationByX: center.x, byY: center.y)
        transform.rotate(byDegrees: degrees)
        path.transform(using: transform)
        return path
    }
}
