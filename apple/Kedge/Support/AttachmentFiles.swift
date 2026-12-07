// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore

/// Attachments as files outside the database: saved where the user chooses,
/// and copied for Quick Look.
@MainActor
enum AttachmentFiles {
    /// All Quick Look copies, so that what a quit or crash left is found.
    private static var copies: URL {
        FileManager.default.temporaryDirectory.appending(path: "Quick Look", directoryHint: .isDirectory)
    }

    /// A copy in a folder of its own, for Quick Look. Remove it with
    /// `removeTemporaryCopy` when the preview closes.
    static func temporaryCopy(_ bytes: SecureBytes, named name: String) throws -> URL {
        let folder = copies.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // An attachment name is any text; a slash would be a folder here.
        let url = folder.appending(path: name.replacingOccurrences(of: "/", with: "-").nonEmpty ?? "Attachment")
        try write(bytes, to: url)
        return url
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
            let data = buffer.baseAddress.map {
                Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: $0), count: buffer.count, deallocator: .none)
            } ?? Data()
            try data.write(to: url, options: .atomic)
        }
    }
}
