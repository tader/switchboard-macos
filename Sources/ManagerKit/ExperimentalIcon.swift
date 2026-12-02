import AppKit

@MainActor enum ExperimentalIcon {
    static var image: NSImage {
        let image = NSImage(systemSymbolName: "flask", accessibilityDescription: nil) ?? fallback()
        image.isTemplate = true
        return image
    }

    /// Older symbol catalogs still get the same monochrome flask cue.
    static func fallback() -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            NSColor.black.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1.25; path.lineJoinStyle = .round; path.lineCapStyle = .round
            path.move(to: NSPoint(x: 5.5, y: 14)); path.line(to: NSPoint(x: 10.5, y: 14))
            path.move(to: NSPoint(x: 6.5, y: 14)); path.line(to: NSPoint(x: 6.5, y: 9.5))
            path.line(to: NSPoint(x: 2, y: 2.5)); path.line(to: NSPoint(x: 2.5, y: 1.5))
            path.line(to: NSPoint(x: 13.5, y: 1.5)); path.line(to: NSPoint(x: 14, y: 2.5))
            path.line(to: NSPoint(x: 9.5, y: 9.5)); path.line(to: NSPoint(x: 9.5, y: 14))
            path.move(to: NSPoint(x: 4.5, y: 6)); path.line(to: NSPoint(x: 11.5, y: 6))
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
