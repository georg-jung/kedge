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

    /// PDFs and images by the name's extension, if they load. Anything else
    /// that is short plain UTF-8 is shown as text, whatever its name: key
    /// files (`id_ed25519`, `.pem`, `.key`) are text but have no text type.
    /// Formatted text (HTML, RTF) and binary files (zip, office files…) go
    /// to Quick Look, and aren't copied here.
    static func make(name: String, bytes: SecureBytes) -> InlinePreview? {
        if let type = UTType(filenameExtension: (name as NSString).pathExtension) {
            let data = { bytes.withUnsafeBytes { Data($0) } }
            // A locked PDF would show nothing here; Quick Look asks for the password.
            if type.conforms(to: .pdf) { return PDFDocument(data: data()).flatMap { $0.isLocked ? nil : InlinePreview.pdf($0) } }
            if type.conforms(to: .image) { return NSImage(data: data()).map(InlinePreview.image) }
            if type.conforms(to: .html) || type.conforms(to: .rtf) { return nil }
        }
        // Long text is slow here.
        guard bytes.count <= 100_000 else { return nil }
        return bytes.withUnsafeBytes { raw in
            raw.contains(where: isBinary) ? nil : String(bytes: raw, encoding: .utf8)
        }.map(InlinePreview.text)
    }

    /// Control characters other than tab and line breaks: not plain text.
    private static func isBinary(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x09, 0x0A, 0x0D: false
        case 0x00...0x1F, 0x7F: true
        default: false
        }
    }
}

struct InlinePreviewView: View {
    let preview: InlinePreview

    var body: some View {
        switch preview {
        case .text(let text):
            VStack(spacing: 0) {
                ScrollView {
                    Text(text)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                Divider()
                HStack {
                    Spacer()
                    // Copied as a secret: such text is often a private key or recovery codes.
                    Button { Pasteboard.copy(text, secret: true) } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .help("Copy")
                        .accessibilityIdentifier("preview.copy")
                        .layoutTag("preview.copy")
                }
                .padding(8)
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
