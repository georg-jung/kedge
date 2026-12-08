// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore

/// Attachments as files outside the database: saved where the user chooses,
/// and copied for Quick Look.
enum AttachmentFiles {
    /// All Quick Look copies, so that what a quit or crash left is found.
    /// Named for Kedge: without the sandbox (development, UI tests) the
    /// temporary directory is shared with other apps.
    private static var copies: URL {
        FileManager.default.temporaryDirectory
            .appending(path: (Bundle.main.bundleIdentifier ?? "Kedge") + ".QuickLook", directoryHint: .isDirectory)
    }

    /// A copy in a folder of its own, for Quick Look. Remove it with
    /// `removeTemporaryCopy` when the preview closes.
    static func temporaryCopy(_ bytes: SecureBytes, named name: String) throws -> URL {
        let folder = copies.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: fileName(name))
        do { try write(bytes, to: url) } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return url
    }

    /// An attachment name is any text: no slashes (folders here), and not
    /// a name that means a folder.
    static func fileName(_ name: String) -> String {
        let name = name.replacingOccurrences(of: "/", with: "-")
        return ["", ".", ".."].contains(name) ? "Attachment" : name
    }

    static func removeTemporaryCopy(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// At launch and quit.
    static func removeTemporaryCopies() {
        try? FileManager.default.removeItem(at: copies)
    }

    /// Writes without another copy of the bytes in memory.
    static func write(_ bytes: SecureBytes, to url: URL) throws {
        try bytes.withUnsafeBytes { buffer in
            // SecureBytes always has storage, even when empty.
            try Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: buffer.baseAddress!), count: buffer.count,
                     deallocator: .none).write(to: url, options: .atomic)
        }
    }
}
