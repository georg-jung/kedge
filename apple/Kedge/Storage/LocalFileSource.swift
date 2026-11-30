// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// A KDBX file on a local (or locally synced) volume, accessed through a
/// security-scoped URL. Reads and the check-then-write go through
/// NSFileCoordinator, so cooperating apps (and file providers) can't slip a
/// write in between our check and our write.
struct LocalFileSource: DatabaseSource {
    let url: URL

    func read() async throws -> SourceSnapshot {
        try await Task.detached(priority: .userInitiated) { [url] in
            try Self.withAccess(url) {
                var coordinationError: NSError?
                var result: Result<SourceSnapshot, Error> = .failure(CocoaError(.fileReadUnknown))
                NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                    result = Result {
                        let data = try Data(contentsOf: readURL)
                        return SourceSnapshot(data: data, version: VersionToken(contentsOf: data))
                    }
                }
                if let coordinationError { throw coordinationError }
                return try result.get()
            }
        }.value
    }

    func write(_ data: Data, ifMatch: VersionToken) async throws -> VersionToken {
        try await coordinatedWrite(data) { url in
            let current: Data
            do {
                current = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                throw DatabaseSourceError.missing
            }
            let currentVersion = VersionToken(contentsOf: current)
            if currentVersion != ifMatch {
                throw DatabaseSourceError.conflict(SourceSnapshot(data: current, version: currentVersion))
            }
        }
    }

    /// Writes a new database file. Only for New Database, where the user
    /// chose the location (and confirmed replacing a file) in a save panel.
    func create(_ data: Data) async throws -> VersionToken {
        try await coordinatedWrite(data) { _ in }
    }

    /// Check-then-write inside one coordinated write, so no cooperating writer
    /// can slip in between; the write is an atomic replace.
    private func coordinatedWrite(_ data: Data, check: @escaping @Sendable (URL) throws -> Void) async throws -> VersionToken {
        try await Task.detached(priority: .userInitiated) { [url] in
            try Self.withAccess(url) {
                var coordinationError: NSError?
                var result: Result<VersionToken, Error> = .failure(CocoaError(.fileWriteUnknown))
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forMerging, error: &coordinationError) { writeURL in
                    result = Result {
                        try check(writeURL)
                        try data.write(to: writeURL, options: [.atomic])
                        return VersionToken(contentsOf: data)
                    }
                }
                if let coordinationError { throw coordinationError }
                return try result.get()
            }
        }.value
    }

    private static func withAccess<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }
}
