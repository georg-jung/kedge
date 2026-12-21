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

/// Fixtures/duplicate-uuids.kdbx: one entry stored twice under the same
/// UUID, which the engine repairs on open (as KeePass does) and reports as
/// modified. Written with KeePassLib; password "correct horse", Argon2id
/// with 1 MiB.
private func duplicateUuidsDatabase() throws -> Data {
    let url = try #require(Bundle(for: MemorySource.self).url(forResource: "duplicate-uuids", withExtension: "kdbx"))
    return try Data(contentsOf: url)
}

/// Fixtures/protected-username.kdbx: KeePass's "protect user name" setting on,
/// one entry (GitHub, octocat, s3cret, https://github.com). Written with
/// KeePassLib, which decides on save from that setting whether UserName is
/// protected; Kedge can't set it. Password "correct horse", Argon2id with 1 MiB.
private func protectedUserNameDatabase() throws -> Data {
    let url = try #require(Bundle(for: MemorySource.self).url(forResource: "protected-username", withExtension: "kdbx"))
    return try Data(contentsOf: url)
}

/// Holds copies at the gate, to lock the document while one is in flight.
actor GatedAutoFillStore: AutoFillStore {
    let gate = WriteGate()
    private(set) var stored: [Data] = []

    func store(_ data: Data, name: String) async throws {
        await gate.pass()
        stored.append(data)
    }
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

    /// The group in the entitlements is "$(TeamIdentifierPrefix)suffix";
    /// without a team (unsigned builds) there is none to use.
    @Test func groupIdentifierNeedsATeam() {
        #expect(AutoFillCache.groupIdentifier(team: "ABCDE12345", suffix: "app.kedge") == "ABCDE12345.app.kedge")
        #expect(AutoFillCache.groupIdentifier(team: "", suffix: "app.kedge") == nil)
        #expect(AutoFillCache.groupIdentifier(team: " ", suffix: "app.kedge") == nil)
        #expect(AutoFillCache.groupIdentifier(team: nil, suffix: "app.kedge") == nil)
        #expect(AutoFillCache.groupIdentifier(team: "ABCDE12345", suffix: "") == nil)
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

        model.close()
        #expect(await model.credential(for: github) == nil)
        #expect(model.candidates.isEmpty)
        #expect(model.phase == .locked)
    }

    /// A protected user name (KeePass's "protect user name") isn't in the
    /// snapshot: fill fetches it from the engine, like the password.
    @Test func protectedUserNameIsFetchedForFill() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await cache.store(try protectedUserNameDatabase(), name: "Vault")
        let model = AutoFillModel(cache: cache, sites: ["https://github.com/login"])
        await model.load()
        await model.unlock(password: password)
        let github = try #require(model.candidates.first)
        #expect(github.userName.isEmpty)
        let credential = try #require(await model.credential(for: github))
        #expect(credential.user == "octocat")
    }

    /// Fill acts on the selected entry, and only a visible one: a search
    /// that hides it moves the selection to the first visible entry.
    @Test func selectionFollowsTheSearch() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await cache.store(try await database([
            ("GitHub", "octocat", "pw", "https://github.com"),
            ("Mail", "me", "pw", "https://mail.example.org"),
            ("Mastodon", "toot", "pw", "https://example.social"),
        ]), name: "Vault")
        let model = AutoFillModel(cache: cache, sites: ["github.com"])
        await model.load()
        await model.unlock(password: password)
        #expect(model.selectedCandidate?.title == "GitHub") // the site match comes first

        model.search = "ma"
        #expect(model.selectedCandidate?.title == "Mail")
        model.selection = try #require(model.visibleCandidates.first { $0.title == "Mastodon" }?.id)
        model.search = "mast" // still visible: kept
        #expect(model.selectedCandidate?.title == "Mastodon")

        model.search = "nothing matches"
        #expect(model.selectedCandidate == nil)
        let github = try #require(model.candidates.first { $0.title == "GitHub" })
        model.selection = github.id // e.g. a stale selection in the list
        #expect(model.selectedCandidate == nil)
        #expect(model.visibleCandidate(github.id) == nil)

        model.search = ""
        #expect(model.selectedCandidate?.title == "GitHub")
    }

    /// Return unlocks and Return fills: with no entry for the site, nothing
    /// is selected until the user picks or searches, so a second Return
    /// can't send another site's password.
    @Test func nothingIsPreselectedWithoutAnEntryForTheSite() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await cache.store(try await database([
            ("Bank", "me", "pw", "https://bank.example"),
            ("Mail", "me", "pw", "https://mail.example.org"),
        ]), name: "Vault")
        let model = AutoFillModel(cache: cache, sites: ["phishing.example"])
        await model.load()
        await model.unlock(password: password)
        #expect(model.visibleCandidates.map(\.title) == ["Bank", "Mail"])
        #expect(model.selectedCandidate == nil)
        model.search = " "
        #expect(model.selectedCandidate == nil)
        model.search = "mail"
        #expect(model.selectedCandidate?.title == "Mail")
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

    /// The engine repairs duplicate UUIDs on open; the repair is saved and
    /// AutoFill gets the repaired version.
    @Test func repairOnOpenIsSavedAndCopied() async throws {
        let (cache, dir) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try duplicateUuidsDatabase()
        #expect(try await snapshot(original).database.modified)
        let source = MemorySource(original)
        let document = DatabaseDocument(source: source, name: "Vault")
        document.autoFillCache = cache

        await document.unlock(password: password, keyFileURL: nil)
        #expect(document.phase == .unlocked)
        #expect(!document.hasUnsavedChanges)
        #expect(source.data != original)
        #expect(await cache.database() == source.data)
        let repaired = try await snapshot(try #require(source.data))
        #expect(!repaired.database.modified)
        #expect(Set(repaired.entries.map(\.uuid)).count == 2)
    }

    /// The same when a version with duplicate UUIDs is loaded (live reload).
    @Test func repairOnReloadIsSaved() async throws {
        let original = try duplicateUuidsDatabase()
        let source = MemorySource(original)
        let document = DatabaseDocument(source: source, name: "Vault")
        await document.unlock(password: password, keyFileURL: nil)
        #expect(source.data != original) // repaired on unlock

        source.data = original // saved elsewhere, with the duplicates
        await document.reloadIfChanged()
        #expect(!document.hasUnsavedChanges)
        #expect(source.data != original)
        let repaired = try await snapshot(try #require(source.data))
        #expect(!repaired.database.modified)
        #expect(Set(repaired.entries.map(\.uuid)).count == 2)
    }

    /// Locking while the copy on unlock is in flight wins: the unlock must
    /// not go on to count the repair as a change of the locked document
    /// (which then couldn't be closed) or save it.
    @Test func lockWhileCopyingOnUnlock() async throws {
        let original = try duplicateUuidsDatabase()
        let source = MemorySource(original)
        let document = DatabaseDocument(source: source, name: "Vault")
        let store = GatedAutoFillStore()
        document.autoFillCache = store
        await store.gate.close()

        let unlocking = Task { await document.unlock(password: password, keyFileURL: nil) }
        await store.gate.waitForHeldWrite()
        document.lock()
        await store.gate.open()
        await unlocking.value

        #expect(document.phase == .locked)
        #expect(!document.hasSession)
        #expect(!document.hasUnsavedChanges)
        #expect(source.data == original)
    }
}

struct AutoFillMeasurementsTests {
    @Test func firstRequestShowsTheColdStart() {
        #expect(AutoFillMeasurements.start(request: 1, sinceStart: .milliseconds(237), firstEngineCall: .milliseconds(1))
            == "Process start to first request 237 ms · first engine call 1 ms")
        #expect(AutoFillMeasurements.start(request: 1, sinceStart: nil, firstEngineCall: .milliseconds(1))
            == "first engine call 1 ms")
    }

    /// The system reuses the process: its age isn't a start-up time, and the
    /// engine is already running.
    @Test func reusedProcessShowsNoStartTimes() {
        #expect(AutoFillMeasurements.start(request: 2, sinceStart: .seconds(54), firstEngineCall: .zero)
            == "Process reused, request 2")
    }
}
