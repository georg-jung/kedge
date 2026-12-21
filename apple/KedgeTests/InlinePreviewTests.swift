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
    /// ⌘C in the text preview copies the selection as the Copy button does
    /// the whole text: marked, so that clipboard managers skip it.
    @MainActor @Test func selectedTextIsCopiedAsASecret() throws {
        let pb = NSPasteboard(name: .init("app.kedge.tests.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let scrollView = SecretTextView.scrollable("code one\ncode two\n")
        let view = try #require(scrollView.documentView as? SecretTextView)
        view.copyPasteboard = pb
        #expect(!view.isEditable)
        view.setSelectedRange(NSRange(location: 9, length: 8))
        view.copy(nil)
        #expect(pb.pasteboardItems?.count == 1)
        #expect(pb.string(forType: .string) == "code two")
        #expect(pb.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)

        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.copy(nil) // nothing selected: the pasteboard stays
        #expect(pb.string(forType: .string) == "code two")
        Pasteboard.clearSecret(from: pb)
    }

    /// Plain text is shown by Kedge whatever its name, key files without a
    /// text type too; formatted text goes to Quick Look.
    @Test(arguments: [("notes.txt", true), ("key", true), ("id_ed25519.pub", true), ("server.key", true),
                      ("page.html", false), ("letter.rtf", false)])
    func plainTextWhateverTheName(name: String, inKedge: Bool) {
        let text = "-----BEGIN OPENSSH PRIVATE KEY-----\r\nb3Blbn\tNzaC1r\n-----END OPENSSH PRIVATE KEY-----\n"
        let shown: String?
        if case .text(let shownText)? = preview(name, Data(text.utf8)) { shown = shownText } else { shown = nil }
        #expect(shown == (inKedge ? text : nil))
    }

    /// Binary content goes to Quick Look, whatever the name.
    @Test(arguments: ["id_ed25519", "notes.txt"])
    func binaryGoesToQuickLook(name: String) {
        let zip = Data([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00]) + Data("mimetype".utf8)
        #expect(preview(name, zip) == nil)
        for control: UInt8 in [0x00, 0x08, 0x0b, 0x0c, 0x0e, 0x1f, 0x7f] {
            #expect(preview(name, Data([0x61, control, 0x62])) == nil, "byte \(control)")
        }
    }

    @Test func textMustBeUTF8AndNotLong() {
        #expect(preview("a.txt", Data([0xff, 0xfe, 0x41])) == nil)
        #expect(preview("id_rsa", Data([0x41, 0xc3, 0x28])) == nil)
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
