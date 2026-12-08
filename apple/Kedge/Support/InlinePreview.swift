// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Attachments Kedge shows itself, from memory, so no copy is written to
/// disk. Anything else is previewed by Quick Look from a temporary copy.
enum InlinePreview {
    case text(String)
    case image(NSImage)
    case pdf(PDFDocument)

    /// By the name's extension, if the content can be read as that type.
    static func make(name: String, data: Data) -> InlinePreview? {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return nil }
        if type.conforms(to: .pdf) { return PDFDocument(data: data).map(InlinePreview.pdf) }
        if type.conforms(to: .image) { return NSImage(data: data).map(InlinePreview.image) }
        // Formatted text (HTML, RTF) is better in Quick Look; very long text is slow here.
        if type.conforms(to: .text), !type.conforms(to: .html), !type.conforms(to: .rtf), data.count <= 1_000_000 {
            return String(data: data, encoding: .utf8).map(InlinePreview.text)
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
            Image(nsImage: image).resizable().scaledToFit().padding()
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
