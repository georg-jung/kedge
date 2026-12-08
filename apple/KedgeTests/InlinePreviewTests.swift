// SPDX-License-Identifier: GPL-2.0-or-later
//
// Which attachments Kedge shows itself, from memory, and which go to Quick
// Look through a temporary copy.
import AppKit
@testable import Kedge
import KedgeCore
import PDFKit
import Testing

private func preview(_ name: String, _ data: Data) -> InlinePreview? {
    InlinePreview.make(name: name, bytes: SecureBytes(bytes: data))
}

private let png: Data = {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    return rep.representation(using: .png, properties: [:])!
}()

struct InlinePreviewTests {
    /// The type is decided by the extension: text, image or PDF, or nil for Quick Look.
    @Test(arguments: [("notes.txt", true), ("README.md", true), ("codes.csv", true), ("data.json", true),
                      ("page.html", false), ("letter.rtf", false), ("key", false), ("archive.zip", false)])
    func decidedByExtension(name: String, inKedge: Bool) {
        #expect((preview(name, Data("hello".utf8)) != nil) == inKedge)
    }

    @Test func textMustBeUTF8AndNotLong() {
        #expect(preview("a.txt", Data([0xff, 0xfe, 0x00])) == nil)
        #expect(preview("a.txt", Data(repeating: 0x61, count: 100_000)) != nil)
        #expect(preview("a.txt", Data(repeating: 0x61, count: 100_001)) == nil)
    }

    @Test @MainActor func imagesAndPDFsIfTheyLoad() throws {
        #expect(preview("photo.png", png) != nil)
        #expect(preview("photo.png", Data("not an image".utf8)) == nil)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let pdf = view.dataWithPDF(inside: view.bounds)
        #expect(preview("scan.pdf", pdf) != nil)
        // Quick Look asks for the password; here it would show nothing.
        let locked = PDFDocument(data: pdf)?.dataRepresentation(options: [
            PDFDocumentWriteOption.userPasswordOption: "user", PDFDocumentWriteOption.ownerPasswordOption: "owner",
        ])
        #expect(preview("scan.pdf", try #require(locked)) == nil)
        #expect(preview("scan.pdf", Data("not a pdf".utf8)) == nil)
    }
}
