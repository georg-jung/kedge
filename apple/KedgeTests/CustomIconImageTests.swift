// SPDX-License-Identifier: GPL-2.0-or-later
//
// A chosen or pasted image becomes a small PNG, the same bytes each time.
import AppKit
import Testing
@testable import Kedge

/// A red image of this size, drawn when asked.
func redImage(width: CGFloat, height: CGFloat) -> NSImage {
    NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
        NSColor.red.setFill()
        rect.fill()
        return true
    }
}

@Suite struct CustomIconImageTests {
    @Test func anImageIsFittedIntoASquareKeepingItsShape() throws {
        let icon = try #require(CustomIconImage.icon(from: redImage(width: 200, height: 100)))
        let png = icon.png
        // The image the editor shows is the stored size too.
        #expect(icon.image.size == CGSize(width: CustomIconImage.side, height: CustomIconImage.side))
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        let bitmap = try #require(NSBitmapImageRep(data: png))
        #expect(bitmap.pixelsWide == CustomIconImage.side && bitmap.pixelsHigh == CustomIconImage.side)
        // 64×32 in the middle, transparent above and below.
        #expect(bitmap.colorAt(x: 32, y: 2)?.alphaComponent == 0)
        #expect(bitmap.colorAt(x: 32, y: 32)?.alphaComponent == 1)
        #expect(bitmap.colorAt(x: 32, y: 61)?.alphaComponent == 0)
    }

    /// So that the engine finds an icon it has already and doesn't store it again.
    @Test func theSameImageGivesTheSameBytes() {
        let first = CustomIconImage.icon(from: redImage(width: 16, height: 16))?.png
        #expect(first != nil)
        #expect(first == CustomIconImage.icon(from: redImage(width: 16, height: 16))?.png)
    }

    /// A file copied in the Finder comes with the Finder's icon for it as
    /// image data: the file's own image is pasted, not that icon.
    @Test @MainActor func aPastedFileIsUsedRatherThanItsFinderIcon() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try #require(CustomIconImage.icon(from: redImage(width: 20, height: 20))).png.write(to: url) // 64×64
        let finderIcon = try #require(redImage(width: 10, height: 30).tiffRepresentation)
        func withFinderIcon(_ provider: NSItemProvider) -> NSItemProvider {
            provider.registerDataRepresentation(for: .tiff) { @Sendable load in load(finderIcon, nil); return nil }
            return provider
        }

        let file = await CustomIconImage.image(from: [withFinderIcon(NSItemProvider(object: url as NSURL))])
        #expect(file?.size == CGSize(width: 64, height: 64))
        let imageOnly = await CustomIconImage.image(from: [withFinderIcon(NSItemProvider())])
        #expect(imageOnly?.size == CGSize(width: 10, height: 30))
    }

    @Test func anEmptyImageIsRefused() {
        #expect(CustomIconImage.icon(from: NSImage()) == nil)
    }
}
