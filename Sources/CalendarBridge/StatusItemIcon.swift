import AppKit

/// A small flying dove, with two lifted wings, a short beak and a swept tail.
/// Only black and transparency are drawn; macOS supplies the menu-bar tint.
@MainActor enum StatusItemIcon {
    static func pigeon() -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let silhouette = NSBezierPath()
            silhouette.move(to: NSPoint(x: 18.7, y: 10.2))
            silhouette.line(to: NSPoint(x: 17.0, y: 10.7))
            silhouette.curve(to: NSPoint(x: 14.7, y: 10.9), controlPoint1: NSPoint(x: 16.9, y: 12.6), controlPoint2: NSPoint(x: 15.0, y: 12.7))
            silhouette.line(to: NSPoint(x: 13.5, y: 10.1))
            // Far wing rises vertically, the near wing opens to the upper left.
            silhouette.curve(to: NSPoint(x: 9.2, y: 16.2), controlPoint1: NSPoint(x: 12.7, y: 13.4), controlPoint2: NSPoint(x: 10.5, y: 15.4))
            silhouette.curve(to: NSPoint(x: 8.7, y: 10.4), controlPoint1: NSPoint(x: 8.8, y: 14.6), controlPoint2: NSPoint(x: 8.6, y: 12.3))
            silhouette.curve(to: NSPoint(x: 1.4, y: 13.9), controlPoint1: NSPoint(x: 6.6, y: 11.8), controlPoint2: NSPoint(x: 3.6, y: 13.5))
            silhouette.curve(to: NSPoint(x: 7.1, y: 6.6), controlPoint1: NSPoint(x: 2.6, y: 10.6), controlPoint2: NSPoint(x: 4.3, y: 8.0))
            silhouette.line(to: NSPoint(x: 3.2, y: 2.2))
            silhouette.line(to: NSPoint(x: 7.6, y: 3.3))
            silhouette.line(to: NSPoint(x: 9.1, y: 2.5))
            silhouette.curve(to: NSPoint(x: 14.3, y: 6.2), controlPoint1: NSPoint(x: 11.6, y: 2.9), controlPoint2: NSPoint(x: 13.4, y: 4.1))
            silhouette.curve(to: NSPoint(x: 16.8, y: 9.5), controlPoint1: NSPoint(x: 15.0, y: 8.0), controlPoint2: NSPoint(x: 16.0, y: 8.9))
            silhouette.close()
            silhouette.lineWidth = 1.15
            silhouette.lineJoinStyle = .round
            silhouette.lineCapStyle = .round
            silhouette.stroke()
            let wing = NSBezierPath()
            wing.move(to: NSPoint(x: 7.1, y: 6.6))
            wing.curve(to: NSPoint(x: 13.4, y: 9.2), controlPoint1: NSPoint(x: 9.7, y: 6.5), controlPoint2: NSPoint(x: 11.7, y: 7.7))
            wing.lineWidth = 1.05; wing.lineCapStyle = .round; wing.stroke()
            NSBezierPath(ovalIn: NSRect(x: 15.3, y: 10.65, width: 0.7, height: 0.7)).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "CalendarBridge 飞行信鸽"
        return image
    }
}
