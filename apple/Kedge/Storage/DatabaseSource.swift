// SPDX-License-Identifier: GPL-2.0-or-later
import CryptoKit
import Foundation

/// Identifies one version of a database file. For local files it's the
/// SHA-256 of the bytes; for OneDrive it'll be the item's eTag.
struct VersionToken: Hashable, Sendable {
    let value: String

    init(_ value: String) { self.value = value }

    init(contentsOf data: Data) {
        value = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct SourceSnapshot: Sendable {
    let data: Data
    let version: VersionToken
}

enum DatabaseSourceError: LocalizedError {
    /// The stored version is not the one our edits are based on. Carries the
    /// current contents so the caller can merge.
    case conflict(SourceSnapshot)
    /// The stored file is gone (deleted, or moved by the user or a sync
    /// client). We don't recreate it: that could resurrect a deleted vault or
    /// fork a moved one.
    case missing

    var errorDescription: String? {
        switch self {
        case .conflict: "The database was changed by another app."
        case .missing: "The database file was moved or deleted."
        }
    }
}

/// Where a database's bytes live. The engine never touches files; every
/// backend goes through the same optimistic write: write only if the stored
/// version is still `ifMatch`, otherwise report a conflict with the current
/// contents, so the caller can merge and retry. See docs/architecture.md §5.
protocol DatabaseSource: Sendable {
    func read() async throws -> SourceSnapshot
    func write(_ data: Data, ifMatch: VersionToken) async throws -> VersionToken
    /// Calls `onChange` (on any thread) whenever the stored version may have
    /// changed, also through our own writes, until the observation is
    /// stopped. nil if the source can't tell.
    func observeChanges(_ onChange: @escaping @Sendable () -> Void) -> (any SourceObservation)?
}

extension DatabaseSource {
    func observeChanges(_ onChange: @escaping @Sendable () -> Void) -> (any SourceObservation)? { nil }
}

/// A running `observeChanges`.
protocol SourceObservation: AnyObject, Sendable {
    func stop()
}
