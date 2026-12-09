// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit

/// Turns a chosen or pasted image into a custom icon.
enum CustomIconImage {
    /// Icons are drawn at 16 pt, and larger in the entry's details: 64
    /// pixels is sharp at every size Kedge shows them, and small in the file.
    static let side = 64

    /// The image fitted into a square of `side` pixels, its aspect ratio
    /// kept and transparent around it, as PNG. The same image gives the same
    /// bytes, so the engine stores it only once. nil for an image that can't
    /// be drawn.
    static func png(from image: NSImage) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return nil }
        let square = CGFloat(side)
        let scale = min(square / size.width, square / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        let rect = CGRect(x: (square - fitted.width) / 2, y: (square - fitted.height) / 2,
                          width: fitted.width, height: fitted.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }
}
