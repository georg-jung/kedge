// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import UniformTypeIdentifiers

/// A new custom icon: the PNG for the database, and the image to show it,
/// made once.
struct NewCustomIcon: Equatable {
    let png: Data
    let image: NSImage

    static func == (a: Self, b: Self) -> Bool { a.png == b.png }
}

/// Turns a chosen or pasted image into a custom icon.
enum CustomIconImage {
    /// Icons are drawn at 16 pt, and larger in the entry's details: 64
    /// pixels is sharp at every size Kedge shows them, and small in the file.
    static let side = 64

    /// The image pasted or dropped: an image file, or image data. A file
    /// copied in the Finder also brings the Finder's icon for it as image
    /// data, so a file comes first, and one that isn't an image gives nil.
    @MainActor static func image(from providers: [NSItemProvider]) async -> NSImage? {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                let url: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { @Sendable url, _ in continuation.resume(returning: url) }
                }
                return url.flatMap { NSImage(contentsOf: $0) }
            }
            if let type = provider.registeredContentTypes.first(where: { $0.conforms(to: .image) }) {
                let data: Data? = await withCheckedContinuation { continuation in
                    _ = provider.loadDataRepresentation(for: type) { @Sendable data, _ in continuation.resume(returning: data) }
                }
                return data.flatMap { NSImage(data: $0) }
            }
        }
        return nil
    }

    /// The image fitted into a square of `side` pixels, its aspect ratio
    /// kept and transparent around it, as PNG. The same image gives the same
    /// bytes, so the engine stores it only once. nil for an image that can't
    /// be drawn.
    static func icon(from image: NSImage) -> NewCustomIcon? {
        let size = image.size
        guard size.width > 0, size.height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0),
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
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let shown = NSImage(size: CGSize(width: side, height: side))
        shown.addRepresentation(bitmap)
        return NewCustomIcon(png: png, image: shown)
    }
}
