import AppKit
import Foundation

/// Gives app icons a consistent Dock canvas so full-bleed source images do not
/// render larger than neighboring icons. The imported image remains untouched.
public enum AppIconImageRenderer {
    public static let canvasSize: CGFloat = 512
    public static let contentScale: CGFloat = 0.85

    public static func image(at url: URL) -> NSImage? {
        guard let source = NSImage(contentsOf: url) else { return nil }
        return render(source)
    }

    public static func render(_ source: NSImage) -> NSImage {
        let canvas = NSImage(size: NSSize(width: canvasSize, height: canvasSize))
        canvas.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        let side = canvasSize * contentScale
        source.draw(in: NSRect(x: (canvasSize - side) / 2, y: (canvasSize - side) / 2,
                               width: side, height: side),
                    from: .zero, operation: .copy, fraction: 1)
        canvas.unlockFocus()
        return canvas
    }
}
