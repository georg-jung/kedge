// SPDX-License-Identifier: GPL-2.0-or-later
//
// Which attachments Kedge shows itself, from memory, and which go to Quick
// Look through a temporary copy.
import AppKit
@testable import Kedge
import KedgeCore
import PDFKit
import Testing

private func kind(_ preview: InlinePreview?) -> String {
    switch preview {
    case .text?: "text"
    case .image?: "image"
    case .pdf?: "pdf"
    case nil: "quickLook"
    }
}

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
    @Test(arguments: [("notes.txt", "text"), ("README.md", "text"), ("codes.csv", "text"), ("data.json", "text"),
                      ("page.html", "quickLook"), ("letter.rtf", "quickLook"), ("key", "quickLook"),
                      ("archive.zip", "quickLook")])
    func textByExtension(name: String, expected: String) {
        #expect(kind(InlinePreview.make(name: name, bytes: SecureBytes("hello"))) == expected)
    }

    @Test func textMustBeUTF8AndNotLong() {
        #expect(kind(preview("a.txt", Data([0xff, 0xfe, 0x00]))) == "quickLook")
        #expect(kind(preview("a.txt", Data(repeating: 0x61, count: 100_000))) == "text")
        #expect(kind(preview("a.txt", Data(repeating: 0x61, count: 100_001))) == "quickLook")
    }

    @Test @MainActor func imagesAndPDFsIfTheyLoad() throws {
        #expect(kind(preview("photo.png", png)) == "image")
        #expect(kind(preview("photo.png", Data("not an image".utf8))) == "quickLook")
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let pdf = view.dataWithPDF(inside: view.bounds)
        #expect(kind(preview("scan.pdf", pdf)) == "pdf")
        // Quick Look asks for the password; here it would show nothing.
        let locked = PDFDocument(data: pdf)?.dataRepresentation(options: [
            PDFDocumentWriteOption.userPasswordOption: "user", PDFDocumentWriteOption.ownerPasswordOption: "owner",
        ])
        #expect(kind(preview("scan.pdf", try #require(locked))) == "quickLook")
        #expect(kind(preview("scan.pdf", Data("not a pdf".utf8))) == "quickLook")
    }
}
