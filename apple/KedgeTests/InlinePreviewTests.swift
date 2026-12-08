// SPDX-License-Identifier: GPL-2.0-or-later
//
// Which attachments Kedge shows itself, from memory, and which go to Quick
// Look through a temporary copy.
import AppKit
@testable import Kedge
import Testing

private func kind(_ preview: InlinePreview?) -> String {
    switch preview {
    case .text?: "text"
    case .image?: "image"
    case .pdf?: "pdf"
    case nil: "quickLook"
    }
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
        #expect(kind(InlinePreview.make(name: name, data: Data("hello".utf8))) == expected)
    }

    @Test func textMustBeUTF8AndNotHuge() {
        #expect(kind(InlinePreview.make(name: "a.txt", data: Data([0xff, 0xfe, 0x00]))) == "quickLook")
        #expect(kind(InlinePreview.make(name: "a.txt", data: Data(repeating: 0x61, count: 1_000_001))) == "quickLook")
    }

    @Test @MainActor func imagesAndPDFsIfTheyLoad() {
        #expect(kind(InlinePreview.make(name: "photo.png", data: png)) == "image")
        #expect(kind(InlinePreview.make(name: "photo.png", data: Data("not an image".utf8))) == "quickLook")
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        #expect(kind(InlinePreview.make(name: "scan.pdf", data: view.dataWithPDF(inside: view.bounds))) == "pdf")
        #expect(kind(InlinePreview.make(name: "scan.pdf", data: Data("not a pdf".utf8))) == "quickLook")
    }
}
