// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Attachments Kedge shows itself, from memory, so no copy is written to
/// disk. Anything else is previewed by Quick Look from a temporary copy.
/// What is shown (text, image, document) isn't wiped, like a revealed field.
enum InlinePreview {
    case text(String)
    case image(NSImage)
    case pdf(PDFDocument)

    /// By the name's extension, if the content can be read as that type.
    /// Other types (zip, office files…) aren't copied here.
    static func make(name: String, bytes: SecureBytes) -> InlinePreview? {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return nil }
        let data = { bytes.withUnsafeBytes { Data($0) } }
        // A locked PDF would show nothing here; Quick Look asks for the password.
        if type.conforms(to: .pdf) { return PDFDocument(data: data()).flatMap { $0.isLocked ? nil : InlinePreview.pdf($0) } }
        if type.conforms(to: .image) { return NSImage(data: data()).map(InlinePreview.image) }
        // Formatted text (HTML, RTF) is better in Quick Look; long text is slow here.
        if type.conforms(to: .text), !type.conforms(to: .html), !type.conforms(to: .rtf), bytes.count <= 100_000 {
            return bytes.withUnsafeBytes { String(bytes: $0, encoding: .utf8) }.map(InlinePreview.text)
        }
        return nil
    }
}

struct InlinePreviewView: View {
    let preview: InlinePreview

    var body: some View {
        switch preview {
        case .text(let text):
            ScrollView {
                Text(text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        case .image(let image):
            // Small images at their size, not scaled up.
            Image(nsImage: image).resizable().scaledToFit()
                .frame(maxWidth: image.size.width, maxHeight: image.size.height)
                .padding()
        case .pdf(let document):
            PDFPreview(document: document)
        }
    }
}

private struct PDFPreview: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}
