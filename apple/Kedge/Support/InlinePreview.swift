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
        return bytes.withUnsafeBytes { raw -> String? in
            // Control characters other than tab and line breaks: not plain text.
            let binary = raw.contains { ($0 < 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D) || $0 == 0x7F }
            return binary ? nil : String(bytes: raw, encoding: .utf8)
        }.map(InlinePreview.text)
    }
}

struct InlinePreviewView: View {
    let preview: InlinePreview

    var body: some View {
        switch preview {
        case .text(let text):
            VStack(spacing: 0) {
                TextPreview(text: text)
                Divider()
                HStack {
                    Spacer()
                    // Copied as a secret: such text is often a private key or recovery codes.
                    Button { Pasteboard.copy(text, secret: true) } label: { Label("Copy", systemImage: "doc.on.doc") }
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

/// Read-only text whose selection is copied (⌘C) as a secret, like the Copy
/// button: marked, kept on this Mac and cleared. SwiftUI's text selection
/// copies it as plain text.
final class SecretTextView: NSTextView {
    /// Tests use their own.
    var copyPasteboard = NSPasteboard.general

    override func copy(_ sender: Any?) {
        let selection = selectedRanges.map { (string as NSString).substring(with: $0.rangeValue) }.joined(separator: "\n")
        if !selection.isEmpty { Pasteboard.copy(selection, secret: true, to: copyPasteboard) }
    }

    /// In a scroll view, wrapped to its width.
    static func scrollable(_ text: String) -> NSScrollView {
        let view = SecretTextView(frame: .zero)
        view.isEditable = false
        view.isRichText = false
        view.string = text
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textColor = .labelColor
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = .width
        view.textContainer?.widthTracksTextView = true
        view.setAccessibilityLabel(String(localized: "Contents"))
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = view
        return scrollView
    }
}

private struct TextPreview: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView { SecretTextView.scrollable(text) }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        if let view = scrollView.documentView as? NSTextView, view.string != text { view.string = text }
    }
}

/// Copies the selection as a secret too: emergency sheets and recovery codes
/// come as PDFs.
private final class SecretPDFView: PDFView {
    override func copy(_ sender: Any?) {
        if let selection = currentSelection?.string, !selection.isEmpty { Pasteboard.copy(selection, secret: true) }
    }
}

private struct PDFPreview: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = SecretPDFView()
        view.autoScales = true
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}
