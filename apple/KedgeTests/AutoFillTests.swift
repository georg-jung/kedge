// SPDX-License-Identifier: GPL-2.0-or-later
//
// The AutoFill extension's logic (Shared/): the cached copy of the database,
// which entries it offers, and unlock-then-fill against the real engine.
import Foundation
import KedgeCore
import Testing
@testable import Kedge

private let password = "correct horse"
private let fastKdf = CreateOptions(name: "Vault", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)

private func temporaryCache() throws -> (AutoFillCache, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return (AutoFillCache(directory: dir.appendingPathComponent("AutoFill")), dir)
}

/// A database with these entries (title, user, password, URL), saved.
private func database(_ entries: [(String, String, String, String)], deleting deleted: [String] = []) async throws -> Data {
    let session = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf)
    let root = try await session.snapshot().rootGroup
    for (title, user, pass, url) in entries {
        try await session.apply(.addEntry(group: root, changes: EntryChanges(fields: [
            StandardField.title: FieldValue(title),
            StandardField.userName: FieldValue(user),
            StandardField.password: FieldValue(pass, protected: true),
            StandardField.url: FieldValue(url),
        ])))
    }
    for title in deleted {
        let id = try #require(try await session.snapshot().entries.first { $0.title == title }?.uuid)
        try await session.apply(.deleteEntry(id)) // into the recycle bin
    }
    return try await session.save()
}

private func snapshot(_ data: Data) async throws -> Snapshot {
    try await DatabaseSession.open(data, key: CompositeKey(password: password)).snapshot()
}

@Suite struct AutoFillCacheTests {
    @Test func storesAndReplacesTheDatabase() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(await cache.info() == nil)
        #expect(await cache.database() == nil)

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await cache.store(Data([1, 2, 3]), name: "Vault", now: date)
        try await cache.store(Data([4, 5]), name: "Vault 2", now: date)
        #expect(await cache.database() == Data([4, 5]))
        #expect(await cache.info() == AutoFillCache.Info(name: "Vault 2", updated: date))
    }
}

@Suite struct AutoFillCandidatesTests {
    @Test func siteMatchesFirstThenByTitleWithoutRecycledOrPasswordless() async throws {
        let data = try await database([
            ("Zeta Mail", "z", "pw", "https://mail.example.org"),
            ("GitHub", "octocat", "pw", "https://github.com/login"),
            ("Alpha", "a", "pw", ""),
            ("Gist", "g", "pw", "gist.github.com"),  // no scheme, subdomain of the site
            ("No Password", "n", "", "https://github.com"),
            ("Old GitHub", "old", "pw", "https://github.com"),
        ], deleting: ["Old GitHub"])
        let candidates = AutoFillCandidates.make(from: try await snapshot(data), siteHosts: ["www.github.com"])
        #expect(candidates.map(\.title) == ["Gist", "GitHub", "Alpha", "Zeta Mail"])
        #expect(candidates.map(\.matchesSite) == [true, true, false, false])
    }

    @Test func hostOfURLsAndDomains() {
        #expect(AutoFillCandidates.host(of: "https://WWW.GitHub.com/login?x=1") == "github.com")
        #expect(AutoFillCandidates.host(of: "github.com") == "github.com")
        #expect(AutoFillCandidates.host(of: "  ") == nil)
        #expect(AutoFillCandidates.host(of: "") == nil)
    }

    /// A lookalike domain is not a subdomain.
    @Test func lookalikeDomainDoesNotMatch() async throws {
        let data = try await database([("Evil", "e", "pw", "https://evil-github.com")])
        let candidates = AutoFillCandidates.make(from: try await snapshot(data), siteHosts: ["github.com"])
        #expect(candidates.map(\.matchesSite) == [false])
    }

    @Test func searchMatchesTitleUserAndURL() {
        let all = [
            AutoFillCandidate(id: "1", title: "GitHub", userName: "octocat", url: "https://github.com", matchesSite: false),
            AutoFillCandidate(id: "2", title: "Mail", userName: "me@example.org", url: "", matchesSite: false),
        ]
        #expect(AutoFillCandidates.filter(all, search: "").map(\.id) == ["1", "2"])
        #expect(AutoFillCandidates.filter(all, search: "git").map(\.id) == ["1"])
        #expect(AutoFillCandidates.filter(all, search: "EXAMPLE").map(\.id) == ["2"])
        #expect(AutoFillCandidates.filter(all, search: "octo").map(\.id) == ["1"])
    }
}

@MainActor @Suite struct AutoFillModelTests {
    @Test func withoutACachedDatabaseItAsksToOpenOneInTheApp() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AutoFillModel(cache: cache, sites: ["github.com"])
        await model.load()
        #expect(model.phase == .noDatabase)
    }

    @Test func wrongPasswordThenUnlockAndFill() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await cache.store(try await database([("GitHub", "octocat", "s3cret", "https://github.com")]), name: "Vault")

        let model = AutoFillModel(cache: cache, sites: ["https://github.com/login"])
        await model.load()
        #expect(model.phase == .locked)
        #expect(model.info?.name == "Vault")

        await model.unlock(password: "wrong")
        #expect(model.phase == .locked)
        #expect(model.error != nil)

        await model.unlock(password: password)
        #expect(model.phase == .unlocked)
        #expect(model.error == nil)
        #expect(model.unlockDuration != nil)
        #expect(model.kdf?.kind == "argon2id")
        let github = try #require(model.candidates.first)
        #expect(github.matchesSite)

        let credential = try #require(await model.credential(for: github))
        #expect(credential.user == "octocat")
        #expect(credential.password.utf8String() == "s3cret")
    }
}

/// The app keeps the AutoFill copy current: what it read on unlock, then
/// every version it writes, merged ones included.
@MainActor @Suite struct AutoFillCopyTests {
    @Test func unlockAndEverySaveUpdateTheCopy() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = MemorySource(try await database([]))
        let document = DatabaseDocument(source: source, name: "Vault")
        document.autoFillCache = cache

        await document.unlock(password: password, keyFileURL: nil)
        #expect(await cache.database() == source.data)

        let root = try #require(document.snapshot?.rootGroup)
        _ = await document.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Mine")])))
        #expect(!document.hasUnsavedChanges)
        #expect(await cache.database() == source.data)
        #expect(Set(try await snapshot(try #require(await cache.database())).entries.map(\.title)) == ["Mine"])
    }
}
