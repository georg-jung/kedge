// SPDX-License-Identifier: GPL-2.0-or-later
//
// The save/merge/lock state machine of DatabaseDocument, against the real
// engine and an in-memory DatabaseSource.
import Foundation
import KedgeCore
import Testing
@testable import Kedge

/// Lets a test hold writes at the door, to interleave edits, saves and locks
/// deterministically.
actor WriteGate {
    private var isClosed = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func close() { isClosed = true }

    func open() {
        isClosed = false
        held.forEach { $0.resume() }
        held = []
    }

    /// Called by a write; waits while the gate is closed.
    func pass() async {
        guard isClosed else { return }
        await withCheckedContinuation { continuation in
            held.append(continuation)
            arrivalWaiters.forEach { $0.resume() }
            arrivalWaiters = []
        }
    }

    /// Returns once a write is being held.
    func waitForHeldWrite() async {
        guard held.isEmpty else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }
}

/// An in-memory database file with the same optimistic-write contract as
/// LocalFileSource.
final class MemorySource: DatabaseSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _data: Data?
    private var _failNextWrite: Error?
    let gate = WriteGate()
    /// Holds reads, e.g. to catch a document while it unlocks.
    let readGate = WriteGate()

    init(_ data: Data?) { _data = data }

    var data: Data? {
        get { lock.withLock { _data } }
        set { lock.withLock { _data = newValue } }
    }

    /// The next write throws this instead of writing.
    func failNextWrite(with error: Error) { lock.withLock { _failNextWrite = error } }

    private var _replaceAfterNextWrite: Data?
    /// Right after the next write succeeds, another app stores this.
    func replaceAfterNextWrite(with data: Data) { lock.withLock { _replaceAfterNextWrite = data } }

    func read() async throws -> SourceSnapshot {
        await readGate.pass()
        guard let data else { throw CocoaError(.fileReadNoSuchFile) }
        return SourceSnapshot(data: data, version: VersionToken(contentsOf: data))
    }

    func write(_ data: Data, ifMatch: VersionToken) async throws -> VersionToken {
        await gate.pass()
        return try lock.withLock {
            if let error = _failNextWrite { _failNextWrite = nil; throw error }
            guard let current = _data else { throw DatabaseSourceError.missing }
            let version = VersionToken(contentsOf: current)
            guard version == ifMatch else {
                throw DatabaseSourceError.conflict(SourceSnapshot(data: current, version: version))
            }
            _data = data
            if let other = _replaceAfterNextWrite {
                _data = other
                _replaceAfterNextWrite = nil
            }
            return VersionToken(contentsOf: data)
        }
    }
}

private let password = "correct horse"

/// For what happens in a task the document starts itself: waits up to 5 s.
@MainActor
private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
}
private let fastKdf = CreateOptions(name: "Test", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)

private func newDatabase(password: String = password) async throws -> Data {
    try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf).save()
}

/// Titles of the entries stored in `data`.
private func storedTitles(_ data: Data?, password: String = password) async throws -> Set<String> {
    let session = try await DatabaseSession.open(try #require(data), key: CompositeKey(password: password))
    return Set(try await session.snapshot().entries.map(\.title))
}

@MainActor @discardableResult
private func add(_ title: String, to document: DatabaseDocument) async -> CommandResult? {
    guard let root = document.snapshot?.rootGroup else { return nil }
    return await document.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue(title)])))
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct DatabaseDocumentTests {
    private func unlocked(_ source: MemorySource) async throws -> DatabaseDocument {
        let document = DatabaseDocument(source: source, name: "Test")
        await document.unlock(password: password, keyFileURL: nil)
        #expect(document.phase == .unlocked)
        return document
    }

    @Test func editIsSavedThroughTheSource() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        #expect(await add("One", to: document) != nil)
        #expect(!document.hasUnsavedChanges)
        #expect(document.statusLine == "")
        #expect(try await storedTitles(source.data) == ["One"])
    }

    @Test func concurrentChangeIsMergedNotOverwritten() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)

        // "KeePass on Windows" saves meanwhile.
        let other = try await DatabaseSession.open(try #require(source.data), key: CompositeKey(password: password))
        let root = try await other.snapshot().rootGroup
        try await other.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Theirs")])))
        source.data = try await other.save()

        await add("Mine", to: document)
        #expect(!document.hasUnsavedChanges)
        #expect(try await storedTitles(source.data) == ["Mine", "Theirs"])
        #expect(Set(document.snapshot?.entries.map(\.title) ?? []) == ["Mine", "Theirs"])
        #expect(document.lastMergeNote != nil)
        #expect(document.statusLine == document.lastMergeNote)
    }

    @Test func missingFileBlocksSavingAndKeepsChanges() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        source.data = nil
        await add("One", to: document)
        guard case .fileMissing = document.saveBlock else { Issue.record("expected fileMissing"); return }
        #expect(document.hasUnsavedChanges)
        #expect(document.mustNotClose)
        #expect(document.needsAttention)
        #expect(document.statusLine == "Not Saved")
        #expect(source.data == nil) // not recreated
    }

    /// A different master key (changed elsewhere, or another database with
    /// another key): never merged, saving stops, the edit stays in memory.
    @Test func differentKeyOnDiskBlocksSaving() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        let replacement = try await newDatabase(password: "other")
        source.data = replacement
        await add("One", to: document)
        guard case .keyChanged = document.saveBlock else { Issue.record("expected keyChanged"); return }
        #expect(document.hasUnsavedChanges)
        #expect(document.mustNotClose)
        #expect(source.data == replacement)
    }

    /// The way out of a blocked save: copy the changes to a new file (never
    /// over the database itself), discard, unlock with the file's key, go on.
    @Test func saveACopyThenDiscardAndContinue() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        source.data = try await newDatabase(password: "other")
        await add("One", to: document)
        guard case .keyChanged = document.saveBlock else { Issue.record("expected keyChanged"); return }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("Copy.kdbx")
        try await document.saveCopy(to: copy)
        #expect(try await storedTitles(try Data(contentsOf: copy)) == ["One"]) // old key, our change

        document.discardUnsavedChanges()
        #expect(document.phase == .locked)
        #expect(!document.mustNotClose)
        await document.unlock(password: "other", keyFileURL: nil)
        #expect(document.phase == .unlocked)
        await add("Two", to: document)
        #expect(!document.hasUnsavedChanges)
        #expect(try await storedTitles(source.data, password: "other") == ["Two"])
    }

    @Test func saveACopyRefusesTheDatabaseFileItself() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Passwords.kdbx")
        let original = try await newDatabase()
        try original.write(to: url)
        let document = DatabaseDocument(source: LocalFileSource(url: url), name: "Passwords")
        await document.unlock(password: password, keyFileURL: nil)
        await #expect(throws: CocoaError.self) { try await document.saveCopy(to: url) }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func replacedByAnotherDatabaseWithSameKeyIsNotMerged() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        let replacement = try await newDatabase()
        source.data = replacement
        await add("One", to: document)
        guard case .differentDatabase = document.saveBlock else { Issue.record("expected differentDatabase"); return }
        #expect(source.data == replacement)
    }

    @Test func failedWriteKeepsChangesUntilRetrySucceeds() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        source.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        await add("One", to: document)
        guard case .failed = document.saveStatus else { Issue.record("expected failed"); return }
        #expect(document.hasUnsavedChanges)

        await document.retrySave()
        #expect(!document.hasUnsavedChanges)
        #expect(try await storedTitles(source.data) == ["One"])
    }

    /// An edit made while a save is writing is saved by a follow-up write
    /// based on the new version (no lost edit, no stale ifMatch).
    @Test func editDuringAWriteIsSavedToo() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        await source.gate.close()
        let first = Task { await add("One", to: document) }
        await source.gate.waitForHeldWrite()
        let second = Task { await add("Two", to: document) }
        // Wait until the second edit is in the engine (it then waits for the running save).
        while !(document.snapshot?.entries.contains { $0.title == "Two" } ?? false) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(document.mustNotClose)
        #expect(document.statusLine == "Edited")
        await source.gate.open()
        _ = await first.value
        _ = await second.value
        #expect(!document.hasUnsavedChanges)
        #expect(try await storedTitles(source.data) == ["One", "Two"])
    }

    /// Locking while a save is writing must not leave the locked document
    /// claiming unsaved changes (which would keep its window from closing).
    @Test func lockDuringAWriteDoesNotWedgeTheDocument() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        await source.gate.close()
        let edit = Task { await add("One", to: document) }
        await source.gate.waitForHeldWrite()
        #expect(document.mustNotClose)
        document.lock()
        await source.gate.open()
        _ = await edit.value
        #expect(document.phase == .locked)
        #expect(!document.hasUnsavedChanges)
        #expect(!document.mustNotClose)
        #expect(document.isSaving == false)
    }

    /// Locking forgets everything decrypted: no snapshot, no field values.
    @Test func lockForgetsDecryptedState() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        let entry = try #require(await add("One", to: document)?.created)
        #expect(await document.secret(StandardField.title, of: entry) != nil)
        #expect(document.hasSession)
        document.error = "Couldn't save the attachment."
        document.lock()
        #expect(document.phase == .locked)
        #expect(document.error == nil) // the lock screen would show it as an unlock failure
        #expect(!document.hasSession) // the engine session, and with it the key, is released
        #expect(document.snapshot == nil)
        #expect(await document.secret(StandardField.title, of: entry) == nil)
        #expect(await document.apply(.deleteEntry(entry)) == nil)
    }

    /// Save and Lock in the menu: Lock is never offered while it would drop
    /// changes, Save never while saving is blocked.
    @Test func menuCommandsFollowTheSaveState() async throws {
        let source = MemorySource(try await newDatabase())
        let document = DatabaseDocument(source: source, name: "Test")
        #expect(!document.canAddEntry && !document.canSearch && !document.canSave && !document.canLock) // locked

        await document.unlock(password: password, keyFileURL: nil)
        #expect(document.canAddEntry && document.canSearch && document.canLock && !document.canSave)

        // Browser commands stay disabled while a sheet is presented.
        document.hasSheet = true
        #expect(!document.canAddEntry && !document.canSearch)
        document.hasSheet = false
        #expect(document.canAddEntry && document.canSearch)

        // While a write is in flight: savable, not lockable.
        await source.gate.close()
        let edit = Task { await add("One", to: document) }
        await source.gate.waitForHeldWrite()
        #expect(document.canSave && !document.canLock)
        await source.gate.open()
        _ = await edit.value
        #expect(document.canLock && !document.canSave)

        // A failed write can be retried with Save; still not lockable.
        source.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        await add("Two", to: document)
        #expect(document.canSave && !document.canLock)
        await document.save()
        #expect(document.canLock && !document.canSave)

        // Blocked (file gone): neither.
        source.data = nil
        await add("Three", to: document)
        #expect(!document.canSave && !document.canLock)
    }

    /// Quitting saves what it can first and reports only what stays unsaved.
    @Test func quitSavesFirstAndReportsWhatStaysUnsaved() async throws {
        let clean = try await unlocked(MemorySource(try await newDatabase()))

        let retrySource = MemorySource(try await newDatabase())
        let retried = try await unlocked(retrySource)
        retrySource.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        await add("One", to: retried)
        #expect(retried.mustNotClose)

        let goneSource = MemorySource(try await newDatabase())
        let gone = try await unlocked(goneSource)
        goneSource.data = nil
        await add("One", to: gone)
        #expect(gone.mustNotClose)

        // Fails again on the retry when quitting: not blocked, but unsaved.
        let failingSource = MemorySource(try await newDatabase())
        let failing = try await unlocked(failingSource)
        failingSource.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        await add("One", to: failing)
        failingSource.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))

        let stillUnsaved = await DatabaseDocument.saveBeforeQuit([clean, retried, gone, failing])
        #expect(stillUnsaved.map(ObjectIdentifier.init) == [ObjectIdentifier(gone), ObjectIdentifier(failing)])
        #expect(!retried.mustNotClose)
        #expect(try await storedTitles(retrySource.data) == ["One"])
    }

    /// Quitting while an edit's own save is still writing: the edit no
    /// longer counts as in flight once its change is counted, so the quit
    /// guard, waiting on the same save, finds the document saved.
    @Test func quitRightAfterAnEditReportsNothing() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        await source.gate.close()
        let edit = Task { await add("One", to: document) }
        await source.gate.waitForHeldWrite()
        #expect(document.editsInFlight == 0) // counted; unsaved until the write lands
        #expect(document.mustNotClose)
        let quit = Task { await DatabaseDocument.saveBeforeQuit([document]) }
        await source.gate.open()
        #expect(await quit.value.isEmpty)
        _ = await edit.value
        #expect(try await storedTitles(source.data) == ["One"])
    }

    /// Documents that become unsaved while quitting: one the quit guard has
    /// already passed is still reported (the final check); one it reaches
    /// later is saved if possible.
    @Test func quitRechecksDocumentsThatChangedWhileSaving() async throws {
        let goneSource = MemorySource(try await newDatabase())
        let gone = try await unlocked(goneSource)
        let heldSource = MemorySource(try await newDatabase())
        let held = try await unlocked(heldSource)
        let recoverableSource = MemorySource(try await newDatabase())
        let recoverable = try await unlocked(recoverableSource)

        // held has a failed save, so quitting retries it; hold that retry.
        heldSource.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        await add("Held", to: held)
        #expect(held.mustNotClose)
        await heldSource.gate.close()
        let quit = Task { await DatabaseDocument.saveBeforeQuit([gone, held, recoverable]) }
        await heldSource.gate.waitForHeldWrite() // quit has passed gone (clean) and waits on held

        // Meanwhile: gone loses its file (can't be saved), recoverable gets
        // an edit whose save fails once (a retry works).
        goneSource.data = nil
        await add("Gone", to: gone)
        recoverableSource.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        await add("Recoverable", to: recoverable)
        #expect(gone.mustNotClose && recoverable.mustNotClose)

        await heldSource.gate.open()
        let stillUnsaved = await quit.value
        #expect(stillUnsaved.map(ObjectIdentifier.init) == [ObjectIdentifier(gone)])
        #expect(try await storedTitles(heldSource.data) == ["Held"])
        #expect(try await storedTitles(recoverableSource.data) == ["Recoverable"])
    }

    /// Lock All (and sleep, screen lock): locks what loses nothing at once,
    /// before any save; one being saved once its save is done; leaves changes
    /// that couldn't be saved unlocked.
    @Test func lockAllLocksAtOnceAndTheRestOnceSaved() async throws {
        let clean = try await unlocked(MemorySource(try await newDatabase()))

        let failedSource = MemorySource(try await newDatabase())
        let failed = try await unlocked(failedSource)
        failedSource.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        await add("One", to: failed)
        #expect(failed.needsAttention)

        let heldSource = MemorySource(try await newDatabase())
        let held = try await unlocked(heldSource)
        await heldSource.gate.close()
        let edit = Task { await add("Held", to: held) }
        await heldSource.gate.waitForHeldWrite()

        let locked = DatabaseDocument(source: MemorySource(try await newDatabase()), name: "Locked")

        DatabaseDocument.lockAll([clean, failed, held, locked])
        #expect(clean.phase == .locked && !clean.hasSession) // not waiting for held's write
        #expect(held.phase == .unlocked && failed.phase == .unlocked)
        await heldSource.gate.open()
        _ = await edit.value
        #expect(held.phase == .locked && locked.phase == .locked)
        #expect(try await storedTitles(heldSource.data) == ["Held"])

        // Not locked later either: a successful retry much later doesn't
        // lock out of the blue.
        await failed.retrySave()
        #expect(!failed.hasUnsavedChanges && failed.phase == .unlocked)
        #expect(try await storedTitles(failedSource.data) == ["One"])
    }

    /// A save that fails after Lock All drops the lock: the database stays
    /// unlocked with its changes, also after a later successful retry.
    @Test func lockAllAfterAFailedSaveStaysUnlocked() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        await source.gate.close()
        source.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        let edit = Task { await add("One", to: document) }
        await source.gate.waitForHeldWrite()
        DatabaseDocument.lockAll([document])
        await source.gate.open()
        _ = await edit.value
        #expect(document.phase == .unlocked && document.needsAttention)
        await document.retrySave()
        #expect(document.phase == .unlocked && !document.hasUnsavedChanges)
    }

    /// An unlock still running is stopped: it must not finish after the lock.
    @Test func lockAllStopsAnUnlockInProgress() async throws {
        let source = MemorySource(try await newDatabase())
        let document = DatabaseDocument(source: source, name: "Test")
        await source.readGate.close()
        let unlocking = Task { await document.unlock(password: password, keyFileURL: nil) }
        await source.readGate.waitForHeldWrite()
        #expect(document.phase == .unlocking)
        DatabaseDocument.lockAll([document])
        await source.readGate.open()
        await unlocking.value
        #expect(document.phase == .locked && !document.hasSession)
    }

    /// What's typed in an open editor isn't thrown away: the lock waits until
    /// the editor closes, also when the editor opens while a save is running.
    @Test func lockAllWaitsForOpenEditors() async throws {
        let document = try await unlocked(MemorySource(try await newDatabase()))
        document.editorOpened()
        DatabaseDocument.lockAll([document])
        #expect(document.phase == .unlocked)
        document.editorClosed()
        #expect(document.phase == .locked)

        let source = MemorySource(try await newDatabase())
        let saving = try await unlocked(source)
        await source.gate.close()
        let edit = Task { await add("One", to: saving) }
        await source.gate.waitForHeldWrite()
        DatabaseDocument.lockAll([saving])
        saving.editorOpened() // while the save is still running
        await source.gate.open()
        _ = await edit.value
        #expect(saving.phase == .unlocked)
        saving.editorClosed()
        #expect(saving.phase == .locked)

        // Without a lock waiting, closing the editor changes nothing.
        let other = try await unlocked(MemorySource(try await newDatabase()))
        other.editorOpened()
        other.editorClosed()
        #expect(other.phase == .unlocked)
    }

    // MARK: Changes made elsewhere (the file presenter, or the app becoming active)

    /// "KeePass on Windows" adds an entry and saves.
    private func addElsewhere(_ title: String, to source: MemorySource) async throws {
        let other = try await DatabaseSession.open(try #require(source.data), key: CompositeKey(password: password))
        let root = try await other.snapshot().rootGroup
        try await other.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue(title)])))
        source.data = try await other.save()
    }

    @Test func aChangeElsewhereIsShownWithoutWriting() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        try await addElsewhere("Theirs", to: source)
        let theirs = source.data

        await document.reloadIfChanged()
        #expect(document.snapshot?.entries.map(\.title) == ["Theirs"])
        #expect(!document.hasUnsavedChanges)
        #expect(source.data == theirs) // nothing written
        #expect(document.lastMergeNote != nil)

        // It's the new base: the next edit saves without a merge.
        await add("Mine", to: document)
        #expect(document.lastMergeNote == nil)
        #expect(try await storedTitles(source.data) == ["Mine", "Theirs"])
    }

    @Test func ourOwnWriteIsNotLoadedBack() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        await add("Mine", to: document)
        let saved = source.data
        await document.reloadIfChanged()
        #expect(document.lastMergeNote == nil)
        #expect(source.data == saved)
    }

    /// Another key (or another database) can't be merged. With nothing
    /// unsaved, the lock screen says so, to unlock with the new key.
    @Test func aChangeWithAnotherKeyLocks() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        source.data = try await newDatabase(password: "other")
        await document.reloadIfChanged()
        #expect(document.phase == .locked)
        #expect(!document.hasSession)
        #expect(document.error != nil)
        await document.unlock(password: "other", keyFileURL: nil)
        #expect(document.phase == .unlocked)
    }

    /// Same database, same key, but a new one: not merged either.
    @Test func anotherDatabaseLocks() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        source.data = try await newDatabase()
        await document.reloadIfChanged()
        #expect(document.phase == .locked)
        #expect(document.error != nil)
    }

    /// An edit while the check reads the file: locking would drop it, so the
    /// document stays as it is, and saving stops with the usual way out.
    @Test func aChangeWithAnotherKeyDoesNotLockOverAnEditMeanwhile() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        source.data = try await newDatabase(password: "other")
        await source.readGate.close()
        let reload = Task { await document.reloadIfChanged() }
        await source.readGate.waitForHeldWrite()
        let edit = Task { await add("Mine", to: document) }
        while document.editsInFlight == 0 { await Task.yield() } // waiting for the check
        await source.readGate.open()
        await reload.value
        _ = await edit.value
        #expect(document.phase == .unlocked)
        #expect(document.hasUnsavedChanges)
        guard case .keyChanged = document.saveBlock else { Issue.record("expected keyChanged"); return }
    }

    /// The same with an edit that saves nothing (here: it fails): the change
    /// is checked once the edit is done.
    @Test func aChangeReportedDuringAnEditThatSavesNothingIsCheckedAfterIt() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        source.data = try await newDatabase(password: "other")
        await source.readGate.close()
        let reload = Task { await document.reloadIfChanged() }
        await source.readGate.waitForHeldWrite()
        let edit = Task {
            await document.apply(.updateEntry("no such entry", changes: EntryChanges(fields: [StandardField.title: FieldValue("x")])))
        }
        while document.editsInFlight == 0 { await Task.yield() }
        await source.readGate.open()
        await reload.value
        #expect(await edit.value == nil)
        try await waitUntil { document.phase == .locked }
        #expect(document.phase == .locked)
    }

    /// An edit while a version saved elsewhere is loaded waits for it, and
    /// goes into the new version.
    @Test func anEditDuringAReloadGoesIntoTheNewVersion() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        try await addElsewhere("Theirs", to: source)
        await source.readGate.close()
        let reload = Task { await document.reloadIfChanged() }
        await source.readGate.waitForHeldWrite()
        let edit = Task { await add("Mine", to: document) }
        while document.editsInFlight == 0 { await Task.yield() }
        #expect(document.snapshot?.entries.isEmpty == true) // not applied yet
        await source.readGate.open()
        await reload.value
        _ = await edit.value
        #expect(!document.hasUnsavedChanges)
        #expect(try await storedTitles(source.data) == ["Mine", "Theirs"])
        #expect(Set(document.snapshot?.entries.map(\.title) ?? []) == ["Mine", "Theirs"])
    }

    /// The entry being edited could change under the editor: the check waits
    /// until it closes.
    @Test func aChangeWaitsForTheEditorToClose() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        document.editorOpened()
        try await addElsewhere("Theirs", to: source)
        await document.reloadIfChanged()
        #expect(document.snapshot?.entries.isEmpty == true)
        document.editorClosed()
        try await waitUntil { document.snapshot?.entries.map(\.title) == ["Theirs"] }
        #expect(document.snapshot?.entries.map(\.title) == ["Theirs"])
    }

    /// A change reported while a save is running is checked after it, on its
    /// own. The other app overwrote our save without merging: the file is the
    /// truth, as when Kedge isn't running.
    @Test func aChangeReportedDuringASaveIsCheckedAfterIt() async throws {
        let source = MemorySource(try await newDatabase())
        let document = try await unlocked(source)
        let copy = MemorySource(source.data)
        try await addElsewhere("Theirs", to: copy)
        let theirs = try #require(copy.data)
        await source.gate.close()
        let edit = Task { await add("Mine", to: document) }
        await source.gate.waitForHeldWrite()
        await document.reloadIfChanged() // reported mid-save: deferred
        source.replaceAfterNextWrite(with: theirs) // the other app saves right after us
        await source.gate.open()
        _ = await edit.value

        try await waitUntil { document.snapshot?.entries.map(\.title) == ["Theirs"] }
        #expect(document.snapshot?.entries.map(\.title) == ["Theirs"])
        #expect(try await storedTitles(source.data) == ["Theirs"])
        #expect(!document.hasUnsavedChanges)
    }

    @Test func noOpSaveDoesNotRewriteTheFile() async throws {
        let original = try await newDatabase()
        let source = MemorySource(original)
        let document = try await unlocked(source)
        await document.save()
        #expect(source.data == original)
    }
}

/// Documents of real files, with a bookmark and a recents list of their own.
@MainActor @Suite(.timeLimit(.minutes(1))) struct DatabaseDocumentFileTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let recents = RecentDatabases(ephemeral: true)

    /// A new database (or other contents) in the test's directory.
    private func file(_ name: String, _ data: Data? = nil) async throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        if let data { try data.write(to: url) } else { try await newDatabase().write(to: url) }
        return url
    }

    /// Moved or renamed while its window is locked: unlocking follows the
    /// bookmark, as saving does, and edits go to the new place.
    @Test func unlockingFollowsAMovedFile() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try await file("Old.kdbx")
        let document = try DatabaseDocument(location: DatabaseLocation(url: old), recents: recents, autoFillCache: nil)
        defer { document.close() }
        let new = dir.appendingPathComponent("New.kdbx")
        try FileManager.default.moveItem(at: old, to: new)

        await document.unlock(password: password, keyFileURL: nil)
        #expect(document.phase == .unlocked)
        #expect(document.error == nil)
        await add("One", to: document)
        #expect(!document.hasUnsavedChanges)
        #expect(try await storedTitles(try Data(contentsOf: new)) == ["One"])
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    @Test func unlockingADeletedFileFails() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await file("Gone.kdbx")
        let document = try DatabaseDocument(location: DatabaseLocation(url: url), recents: recents, autoFillCache: nil)
        defer { document.close() }
        try FileManager.default.removeItem(at: url)
        await document.unlock(password: password, keyFileURL: nil)
        #expect(document.phase == .locked)
        #expect(document.error != nil)
    }

    /// Unlocked after Clear removed the preselected key file (the master key
    /// has none any more): it isn't preselected next time.
    @Test func unlockingWithoutAKeyFileForgetsTheOldOne() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let keyFile = try await file("old.keyx", Data("key".utf8))
        let bookmark = try keyFile.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        let location = try DatabaseLocation(url: try await file("Vault.kdbx"), keyFileBookmark: bookmark)
        recents.note(location)
        let document = try DatabaseDocument(location: location, recents: recents, autoFillCache: nil)
        defer { document.close() }
        await document.unlock(password: password, keyFileURL: nil)
        #expect(document.phase == .unlocked)
        #expect(recents.items.count == 1)
        #expect(recents.items.first?.keyFileBookmark == nil)
        #expect(document.location?.keyFileBookmark == nil)
    }

    /// A database created in Kedge is there for AutoFill right away, not
    /// only after its first save or next unlock.
    @Test func aNewDatabaseIsCopiedForAutoFill() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf)
        let bytes = try await session.save()
        let url = try await file("New.kdbx", bytes)
        let store = GatedAutoFillStore()
        let document = try await DatabaseDocument(
            location: DatabaseLocation(url: url), session: session,
            stored: SourceSnapshot(data: bytes, version: VersionToken(contentsOf: bytes)),
            recents: recents, autoFillCache: store)
        defer { document.close() }
        #expect(document.phase == .unlocked)
        #expect(await store.stored == [bytes])
    }
}

@Suite struct TrashTests {
    @Test func trashedLocationsCountAsDeleted() {
        #expect(DatabaseDocument.isInTrash(URL(fileURLWithPath: "/Users/me/.Trash/Passwords.kdbx")))
        #expect(DatabaseDocument.isInTrash(URL(fileURLWithPath: "/Volumes/USB/.Trashes/501/Passwords.kdbx")))
        #expect(!DatabaseDocument.isInTrash(URL(fileURLWithPath: "/Users/me/Documents/Passwords.kdbx")))
        #expect(!DatabaseDocument.isInTrash(URL(fileURLWithPath: "/Users/me/Trash notes/Passwords.kdbx")))
    }
}

/// The real file source, on a temporary directory.
@Suite struct LocalFileSourceTests {
    @Test func optimisticWriteContract() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("db.kdbx")
        let source = LocalFileSource(url: url)

        let v1 = try await source.create(Data("one".utf8))
        #expect(v1 == VersionToken(contentsOf: Data("one".utf8)))
        #expect(try await source.read().version == v1)
        let v2 = try await source.write(Data("two".utf8), ifMatch: v1)
        #expect(v2 == VersionToken(contentsOf: Data("two".utf8)))

        // Changed by someone else: conflict, carrying the current contents.
        try Data("three".utf8).write(to: url)
        do {
            _ = try await source.write(Data("four".utf8), ifMatch: v2)
            Issue.record("expected a conflict")
        } catch DatabaseSourceError.conflict(let current) {
            #expect(current.data == Data("three".utf8))
            #expect(current.version == VersionToken(contentsOf: Data("three".utf8)))
        }
        #expect(try Data(contentsOf: url) == Data("three".utf8))

        // Deleted: missing, and not recreated.
        try FileManager.default.removeItem(at: url)
        do {
            _ = try await source.write(Data("five".utf8), ifMatch: v2)
            Issue.record("expected missing")
        } catch DatabaseSourceError.missing {}
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
