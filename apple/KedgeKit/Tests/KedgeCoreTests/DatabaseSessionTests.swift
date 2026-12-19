// SPDX-License-Identifier: GPL-2.0-or-later
//
// Exercises the real Native AOT engine library through the C ABI.
import Foundation
import Testing
@testable import KedgeCore

private let fastKdf = CreateOptions(name: "Test", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)
private let key = CompositeKey(password: "pässwörd 🔑")

@Suite struct DatabaseSessionTests {
    @Test func abiVersionMatches() {
        #expect(DatabaseSession.engineABIVersion == KEDGE_ABI_VERSION_FOR_TESTS)
    }

    @Test func createEditSaveReopen() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup

        let expiry = Date(timeIntervalSince1970: 1_950_000_000)
        let result = try await db.apply(.addEntry(group: root, changes: EntryChanges(fields: [
            StandardField.title: FieldValue("Example"),
            StandardField.userName: FieldValue("alice"),
            StandardField.password: FieldValue("s3cr3t"),
            "PIN": FieldValue("1234", protected: true),
        ], tags: ["web"], expires: true, expiry: expiry)))
        let entry = try #require(result.created)
        try await db.apply(.updateEntry(entry, changes: EntryChanges(fields: [StandardField.url: FieldValue("https://example.com")])))

        let data = try await db.save()
        #expect(data.count > 100)

        let reopened = try await DatabaseSession.open(data, key: key)
        let snap = try await reopened.snapshot()
        #expect(snap.database.name == "Test")
        #expect(snap.database.kdf.kind == "argon2id")
        let e = try #require(snap.entries.first { $0.uuid == entry })
        #expect(e.group == snap.rootGroup)
        #expect(e.url == "https://example.com")
        #expect(e.historyCount == 1)
        #expect(e.times.expires)
        #expect(e.times.expiry == expiry)
        #expect(e.title == "Example")
        #expect(e.userName == "alice")
        #expect(e.tags == ["web"])
        #expect(e.field(StandardField.password)?.protected == true)
        #expect(e.field(StandardField.password)?.value == nil)
        #expect(e.field(StandardField.password)?.length == 6)
        #expect(try await reopened.field(StandardField.password, of: entry).utf8String() == "s3cr3t")
        #expect(try await reopened.field("PIN", of: entry).utf8String() == "1234")
        #expect(snap.groups.first?.uuid == snap.rootGroup)
    }

    @Test func wrongKeyAndGarbage() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let data = try await db.save()
        await #expect(throws: EngineError.self) {
            _ = try await DatabaseSession.open(data, key: CompositeKey(password: "wrong"))
        }
        do {
            _ = try await DatabaseSession.open(data, key: CompositeKey(password: "wrong"))
        } catch let error as EngineError {
            guard case .invalidKey = error else { Issue.record("expected invalidKey, got \(error)"); return }
        }
        do {
            _ = try await DatabaseSession.open(Data("not a database".utf8), key: key)
            Issue.record("expected an error")
        } catch let error as EngineError {
            guard case .format = error else { Issue.record("expected format, got \(error)"); return }
        }
    }

    @Test func keyFileOnly() async throws {
        let keyFile = Data((0..<64).map { UInt8($0) })
        let k = CompositeKey(password: nil, keyFile: keyFile)
        let db = try await DatabaseSession.create(key: k, options: fastKdf)
        let data = try await db.save()
        _ = try await DatabaseSession.open(data, key: k)
        await #expect(throws: EngineError.self) {
            _ = try await DatabaseSession.open(data, key: CompositeKey(password: ""))
        }
    }

    @Test func concurrentEditsMerge() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let base = try await db.save()

        let mine = try await DatabaseSession.open(base, key: key)
        try await mine.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Mine")])))
        let theirs = try await DatabaseSession.open(base, key: key)
        try await theirs.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Theirs")])))

        try await mine.merge(try await theirs.save())
        let titles = Set(try await mine.snapshot().entries.map(\.title))
        #expect(titles == ["Mine", "Theirs"])
    }

    @Test func reloadTakesAnotherVersion() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let base = try await db.save()

        let mine = try await DatabaseSession.open(base, key: key)
        let theirs = try await DatabaseSession.open(base, key: key)
        try await theirs.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Theirs")])))
        try await mine.reload(try await theirs.save())
        #expect(try await mine.snapshot().entries.map(\.title) == ["Theirs"])

        let otherKey = try await DatabaseSession.create(key: CompositeKey(password: "other"), options: fastKdf).save()
        await #expect(throws: EngineError.self) { try await mine.reload(otherKey) }
        #expect(try await mine.snapshot().entries.map(\.title) == ["Theirs"])
    }

    @Test func failedCommandChangesNothing() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let entry = try #require(try await db.apply(.addEntry(group: root)).created)
        let before = try await db.snapshot()
        do {
            try await db.apply(.updateEntry(entry, changes: EntryChanges(
                fields: [StandardField.title: FieldValue("changed")], removeFields: [StandardField.password])))
            Issue.record("expected an error")
        } catch let error as EngineError {
            guard case .command = error else { Issue.record("expected command, got \(error)"); return }
        }
        do {
            try await db.apply(.deleteEntry("00000000000000000000000000000001"))
            Issue.record("expected an error")
        } catch let error as EngineError {
            guard case .notFound = error else { Issue.record("expected notFound, got \(error)"); return }
        }
        #expect(try await db.snapshot() == before)
    }

    /// A delete that can't go to the recycle bin needs `permanently`: a
    /// repeated delete of an item now in the bin changes nothing.
    @Test func permanentDeleteNeedsConfirmation() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let entry = try #require(try await db.apply(.addEntry(group: root)).created)
        #expect(try await db.apply(.deleteEntry(entry)).changed) // into the recycle bin
        #expect(try await db.apply(.deleteEntry(entry)).changed == false)
        #expect(try await db.snapshot().entries.contains { $0.uuid == entry })
        #expect(try await db.apply(.deleteEntry(entry, permanently: true)).changed)
        #expect(try await db.snapshot().entries.contains { $0.uuid == entry } == false)

        let group = try #require(try await db.apply(.addGroup(parent: root, name: "G")).created)
        #expect(try await db.apply(.deleteGroup(group)).changed)
        #expect(try await db.apply(.deleteGroup(group)).changed == false)
        #expect(try await db.snapshot().groups.contains { $0.uuid == group })
        #expect(try await db.apply(.deleteGroup(group, permanently: true)).changed)
        #expect(try await db.snapshot().groups.contains { $0.uuid == group } == false)
    }

    /// History versions and their secrets, and restoring one.
    @Test func historyAndRestore() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let entry = try #require(try await db.apply(.addEntry(group: root, changes: EntryChanges(fields: [
            StandardField.title: FieldValue("Old"), StandardField.password: FieldValue("one"),
        ]))).created)
        try await db.apply(.updateEntry(entry, changes: EntryChanges(fields: [
            StandardField.title: FieldValue("New"), StandardField.password: FieldValue("two"),
        ])))

        let history = try await db.history(of: entry)
        #expect(history.map(\.title) == ["Old"])
        #expect(history[0].field(StandardField.password)?.value == nil)
        #expect(try await db.field(StandardField.password, of: entry, version: 0).utf8String() == "one")
        // -1 is the ABI's "the entry itself"; here it is a version that doesn't exist.
        await #expect(throws: EngineError.self) { _ = try await db.field(StandardField.password, of: entry, version: -1) }

        try await db.apply(.restoreEntry(entry, version: 0))
        #expect(try await db.history(of: entry).map(\.title) == ["Old", "New"])
        #expect(try await db.field(StandardField.password, of: entry).utf8String() == "one")
        #expect(try await db.snapshot().entries.first { $0.uuid == entry }?.title == "Old")
    }

    /// Attachments in and out, through a save, and from the history.
    @Test func attachments() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let bytes = Data([0, 1, 2, 255])
        let entry = try #require(try await db.apply(.addEntry(group: root, changes: EntryChanges(
            attachments: ["a.bin": bytes, "b.txt": Data("text".utf8)]))).created)
        try await db.apply(.updateEntry(entry, changes: EntryChanges(removeAttachments: ["b.txt"])))

        let reopened = try await DatabaseSession.open(try await db.save(), key: key)
        let e = try #require(try await reopened.snapshot().entries.first { $0.uuid == entry })
        #expect(e.attachments.map(\.name) == ["a.bin"])
        #expect(e.attachments.first?.size == 4)
        #expect(try await reopened.attachment("a.bin", of: entry).withUnsafeBytes { Data($0) } == bytes)
        #expect(try await reopened.attachment("b.txt", of: entry, version: 0).utf8String() == "text")
    }

    /// A new custom icon, reused by its bytes, and removed again.
    @Test func customIcons() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        let first = try #require(try await db.apply(.addEntry(group: root, changes: EntryChanges(customIconPng: png))).created)
        let second = try #require(try await db.apply(.addEntry(group: root)).created)
        #expect(try await db.apply(.updateEntry(second, changes: EntryChanges(customIconPng: png))).changed)

        var snap = try await DatabaseSession.open(try await db.save(), key: key).snapshot()
        let icon = try #require(snap.customIcons.first)
        #expect(snap.customIcons.count == 1)
        #expect(icon.png == png)
        #expect(snap.entries.filter { $0.customIcon == icon.uuid }.map(\.uuid).sorted() == [first, second].sorted())

        #expect(try await db.apply(.updateEntry(first, changes: EntryChanges(customIcon: ""))).changed)
        #expect(try await db.apply(.updateEntry(second, changes: EntryChanges(customIcon: icon.uuid))).changed == false)
        snap = try await db.snapshot()
        #expect(snap.entries.first { $0.uuid == first }?.customIcon == nil)

        // A standard icon, and its removal of the custom one.
        #expect(try await db.apply(.updateEntry(second, changes: EntryChanges(customIcon: "", icon: 66))).changed)
        let entry = try await db.snapshot().entries.first { $0.uuid == second }
        #expect(entry?.icon == 66 && entry?.customIcon == nil)
    }

    /// Every group command and a move, across the ABI and through a save.
    @Test func groupsAndMoves() async throws {
        let db = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await db.snapshot().rootGroup
        let work = try #require(try await db.apply(.addGroup(parent: root, name: "Work")).created)
        let mail = try #require(try await db.apply(.addGroup(parent: root, name: "Mail")).created)
        let entry = try #require(try await db.apply(.addEntry(group: root)).created)

        #expect(try await db.apply(.renameGroup(work, name: "Wörk 🗂")).changed)
        #expect(try await db.apply(.moveGroup(mail, to: work)).changed)
        #expect(try await db.apply(.moveEntry(entry, to: mail)).changed)

        let snap = try await DatabaseSession.open(try await db.save(), key: key).snapshot()
        let groups = Dictionary(uniqueKeysWithValues: snap.groups.map { ($0.uuid, $0) })
        #expect(groups[work]?.name == "Wörk 🗂")
        #expect(groups[work]?.parent == root)
        #expect(groups[mail]?.parent == work)
        #expect(groups[work]?.groups == [mail])
        #expect(snap.entries.first { $0.uuid == entry }?.group == mail)
    }

    @Test func mergingADifferentDatabaseIsRejected() async throws {
        let mine = try await DatabaseSession.create(key: key, options: fastKdf)
        let other = try await DatabaseSession.create(key: key, options: fastKdf)
        do {
            _ = try await mine.merge(try await other.save())
            Issue.record("expected an error")
        } catch let error as EngineError {
            guard case .differentDatabase = error else { Issue.record("expected differentDatabase, got \(error)"); return }
        }
    }
}
