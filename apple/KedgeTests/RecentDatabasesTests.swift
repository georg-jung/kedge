// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Testing
@testable import Kedge

/// The recent-databases list: newest first, one entry per file, remembers the
/// key file, survives a restart. Uses its own defaults domain, never the user's.
@MainActor @Suite struct RecentDatabasesTests {
    private let suite = "app.kedge.tests.\(UUID().uuidString)"
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func defaults() -> UserDefaults { UserDefaults(suiteName: suite)! }

    private func file(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) { try Data("kdbx".utf8).write(to: url) }
        return url
    }

    private func cleanUp() {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func newestFirstAndOneEntryPerFile() throws {
        defer { cleanUp() }
        let recents = RecentDatabases(defaults: defaults(), ephemeral: false)
        let a = try DatabaseLocation(url: try file("A.kdbx"))
        let b = try DatabaseLocation(url: try file("B.kdbx"))
        recents.note(a)
        recents.note(b)
        recents.note(try DatabaseLocation(url: try file("A.kdbx"))) // reopened: fresh bookmark, same file
        #expect(recents.items.map(\.name) == ["A", "B"])
    }

    /// Opening the file again through Open… has no key file; the remembered
    /// one must not be forgotten.
    @Test func reopeningKeepsTheKeyFile() throws {
        defer { cleanUp() }
        let recents = RecentDatabases(defaults: defaults(), ephemeral: false)
        let keyFile = try file("key.keyx")
        let keyBookmark = try keyFile.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        recents.note(try DatabaseLocation(url: try file("A.kdbx"), keyFileBookmark: keyBookmark))
        recents.note(try DatabaseLocation(url: try file("A.kdbx")))
        #expect(recents.items.count == 1)
        #expect(recents.items.first?.resolveKeyFile()?.lastPathComponent == "key.keyx")
    }

    /// Ten entries, newest first; the oldest drops out.
    @Test func listIsCappedAtTen() throws {
        defer { cleanUp() }
        let recents = RecentDatabases(defaults: defaults(), ephemeral: false)
        for i in 0...10 { recents.note(try DatabaseLocation(url: try file("\(i).kdbx"))) }
        #expect(recents.items.map(\.name) == (1...10).reversed().map(String.init))
    }

    @Test func listSurvivesARestartAndRemovalSticks() throws {
        defer { cleanUp() }
        let first = RecentDatabases(defaults: defaults(), ephemeral: false)
        let a = try DatabaseLocation(url: try file("A.kdbx"))
        first.note(a)
        first.note(try DatabaseLocation(url: try file("B.kdbx")))
        first.remove(a)
        let second = RecentDatabases(defaults: defaults(), ephemeral: false)
        #expect(second.items.map(\.name) == ["B"])
    }

    /// Removing a database deletes the copy AutoFill has of it, not another
    /// database's.
    @Test func removingADatabaseDeletesItsAutoFillCopy() async throws {
        defer { cleanUp() }
        let recents = RecentDatabases(defaults: defaults(), ephemeral: false)
        let a = try DatabaseLocation(url: try file("A.kdbx"))
        let b = try DatabaseLocation(url: try file("B.kdbx"))
        recents.note(a)
        recents.note(b)
        let cache = AutoFillCache(directory: dir.appendingPathComponent("AutoFill"))
        // Stored under an earlier bookmark of the same file.
        try await cache.store(Data([1]), name: "A", bookmark: DatabaseLocation(url: try file("A.kdbx")).bookmark)

        await recents.remove(b, copiedTo: cache)
        #expect(recents.items.map(\.name) == ["A"])
        #expect(await cache.database() == Data([1]))
        #expect(await cache.info()?.name == "A")

        await recents.remove(a, copiedTo: cache)
        #expect(recents.items.isEmpty)
        #expect(await cache.database() == nil)
        #expect(await cache.info() == nil)
        await recents.remove(a, copiedTo: cache) // nothing left: no harm
    }

    /// A copy that can't be told to be another database's goes too: its file
    /// is gone, or an earlier version of Kedge stored it.
    @Test func aCopyOfUnknownOriginIsDeleted() async throws {
        defer { cleanUp() }
        let recents = RecentDatabases(defaults: defaults(), ephemeral: false)
        let cache = AutoFillCache(directory: dir.appendingPathComponent("AutoFill"))
        let a = try DatabaseLocation(url: try file("A.kdbx"))
        try await cache.store(Data([1]), name: "A", bookmark: nil)
        await recents.remove(a, copiedTo: cache)
        #expect(await cache.database() == nil)

        let gone = try file("Gone.kdbx")
        try await cache.store(Data([2]), name: "Gone", bookmark: DatabaseLocation(url: gone).bookmark)
        try FileManager.default.removeItem(at: gone)
        await recents.remove(a, copiedTo: cache)
        #expect(await cache.database() == nil)
    }

    /// UI test runs must neither read nor overwrite the developer's list.
    @Test func ephemeralListIsNeitherLoadedNorStored() throws {
        defer { cleanUp() }
        RecentDatabases(defaults: defaults(), ephemeral: false).note(try DatabaseLocation(url: try file("A.kdbx")))
        let ephemeral = RecentDatabases(defaults: defaults(), ephemeral: true)
        #expect(ephemeral.items.isEmpty)
        ephemeral.note(try DatabaseLocation(url: try file("B.kdbx")))
        #expect(RecentDatabases(defaults: defaults(), ephemeral: false).items.map(\.name) == ["A"])
    }
}
