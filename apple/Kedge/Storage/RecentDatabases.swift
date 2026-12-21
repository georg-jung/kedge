// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Observation
import OSLog

/// A database the user opened before. The sandbox only lets us reopen files
/// through security-scoped bookmarks, so that's what we persist.
struct DatabaseLocation: Codable, Hashable, Identifiable, Sendable {
    var bookmark: Data
    var name: String
    /// Optional key file to preselect, also as a bookmark (KeePass remembers key file paths too).
    var keyFileBookmark: Data?

    var id: Data { bookmark }

    init(bookmark: Data, name: String) {
        self.bookmark = bookmark
        self.name = name
    }

    init(url: URL, keyFileBookmark: Data? = nil) throws {
        bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        name = url.deletingPathExtension().lastPathComponent
        self.keyFileBookmark = keyFileBookmark
    }

    /// Resolves the bookmark. Returns a refreshed location if the bookmark was
    /// stale (file moved, or replaced by an atomic save) and could be renewed.
    func resolve() throws -> (url: URL, refreshed: DatabaseLocation?) {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard stale else { return (url, nil) }
        // Creating a security-scoped bookmark needs access to the resource.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (url, try? DatabaseLocation(url: url, keyFileBookmark: keyFileBookmark))
    }

    /// Same file: same bookmark, or both resolve to the same path. Two
    /// unresolvable bookmarks are not "the same" (nil == nil).
    func isSameFile(as other: DatabaseLocation) -> Bool {
        if bookmark == other.bookmark { return true }
        guard let url = try? other.resolve().url.standardizedFileURL else { return false }
        return (try? resolve().url.standardizedFileURL) == url
    }

    func resolveKeyFile() -> URL? {
        guard let keyFileBookmark else { return nil }
        var stale = false
        return try? URL(resolvingBookmarkData: keyFileBookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
    }
}

@MainActor @Observable
final class RecentDatabases {
    static let shared = RecentDatabases()

    private static let defaultsKey = "RecentDatabases"
    private static let maxCount = 10

    private(set) var items: [DatabaseLocation] = []
    private let defaults: UserDefaults
    private let ephemeral: Bool

    /// UI tests (`-KedgeUITesting YES`) start from an empty list and don't
    /// touch the one stored for the developer's own use.
    private static var isEphemeral: Bool {
        #if DEBUG
        UITestHooks.isActive
        #else
        false
        #endif
    }

    /// Tests pass their own defaults; the app uses `shared`.
    init(defaults: UserDefaults = .standard, ephemeral: Bool = RecentDatabases.isEphemeral) {
        self.defaults = defaults
        self.ephemeral = ephemeral
        if !ephemeral, let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? PropertyListDecoder().decode([DatabaseLocation].self, from: data) {
            items = decoded
        }
    }

    func note(_ location: DatabaseLocation) {
        var location = location
        if location.keyFileBookmark == nil, let existing = items.first(where: { $0.isSameFile(as: location) }) {
            location.keyFileBookmark = existing.keyFileBookmark // Open… shouldn't forget the key file
        }
        items.removeAll { $0.isSameFile(as: location) }
        items.insert(location, at: 0)
        if items.count > Self.maxCount { items.removeLast(items.count - Self.maxCount) }
        persist()
    }

    func remove(_ location: DatabaseLocation) {
        items.removeAll { $0.id == location.id }
        persist()
    }

    /// Also deletes the copy AutoFill has of it: the user is done with this
    /// database here. Another database's copy stays, but only if it's known
    /// to be another's; the next unlock makes a new one anyway.
    func remove(_ location: DatabaseLocation, copiedTo cache: AutoFillCache?) async {
        remove(location)
        guard let cache, await cache.info().map({ !Self.isOfAnotherFile($0, than: location) }) ?? true else { return }
        do {
            try await cache.remove()
        } catch {
            let error = error as NSError
            Self.log.error("Couldn't delete the copy for AutoFill: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
        }
    }

    private static func isOfAnotherFile(_ copy: AutoFillCache.Info, than location: DatabaseLocation) -> Bool {
        guard let bookmark = copy.bookmark else { return false } // stored by an earlier version
        let source = DatabaseLocation(bookmark: bookmark, name: copy.name)
        // Not found (deleted meanwhile): can't tell.
        return (try? source.resolve()) != nil && !source.isSameFile(as: location)
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kedge", category: "recents")

    private func persist() {
        if !ephemeral, let data = try? PropertyListEncoder().encode(items) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
