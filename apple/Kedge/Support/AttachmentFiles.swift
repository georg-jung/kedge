// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore

/// Attachments as files outside the database: read from files the user
/// picked, saved where the user chooses, and copied for Quick Look.
@MainActor
enum AttachmentFiles {
    /// Reads files picked in an open panel (security-scoped in the sandbox).
    static func read(_ urls: [URL]) throws -> [(name: String, data: Data)] {
        try urls.map { url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return (url.lastPathComponent, try Data(contentsOf: url))
        }
    }

    /// Asks where to save, then writes. False if the user cancelled.
    static func save(_ bytes: SecureBytes, suggestedName: String) throws -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        try write(bytes, to: url)
        return true
    }

    /// A copy in a folder of its own in the app's temporary directory, for
    /// Quick Look. Remove it with `removeTemporaryCopy` when the preview closes.
    static func temporaryCopy(_ bytes: SecureBytes, named name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // An attachment name is any text; a slash would be a folder here.
        let url = folder.appending(path: name.replacingOccurrences(of: "/", with: "-").nonEmpty ?? "Attachment")
        try write(bytes, to: url)
        return url
    }

    static func removeTemporaryCopy(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Writes without another copy of the bytes in memory.
    private static func write(_ bytes: SecureBytes, to url: URL) throws {
        try bytes.withUnsafeBytes { buffer in
            let data = buffer.baseAddress.map {
                Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: $0), count: buffer.count, deallocator: .none)
            } ?? Data()
            try data.write(to: url, options: .atomic)
        }
    }
}
