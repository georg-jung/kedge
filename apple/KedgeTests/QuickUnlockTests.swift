// SPDX-License-Identifier: GPL-2.0-or-later
//
// Quick unlock with Touch ID (docs/architecture.md §4.2): what DatabaseDocument
// keeps, when Touch ID opens a database read-only, and the master key that an
// edit asks for. Against the real engine, an in-memory file and an in-memory
// keychain.
import Foundation
import KedgeCore
import Security
import Testing
@testable import Kedge

/// The keychain in memory. Touch ID succeeds unless `cancelTouchID`, and
/// waits while `touchIDGate` is closed.
actor MemoryQuickUnlockStore: QuickUnlockStore {
    struct Item {
        var key: [UInt8]
        var expiresAt: Date
    }

    private(set) var items: [Data: Item] = [:]
    private(set) var touchIDPrompts = 0
    var now = Date()
    var cancelTouchID = false
    let touchIDGate = WriteGate()

    func setNow(_ date: Date) { now = date }
    func setCancelTouchID(_ cancel: Bool) { cancelTouchID = cancel }
    func put(_ id: Data, key: [UInt8], expiresAt: Date) { items[id] = Item(key: key, expiresAt: expiresAt) }

    private func valid(_ id: Data) -> Item? {
        guard let item = items[id] else { return nil }
        guard now < item.expiresAt else {
            items[id] = nil
            return nil
        }
        return item
    }

    func hasKey(for kdfID: Data) -> Bool { valid(kdfID) != nil }

    func key(for kdfID: Data, reason: String) async -> SecureBytes? {
        guard let item = valid(kdfID) else { return nil }
        touchIDPrompts += 1
        await touchIDGate.pass()
        return cancelTouchID ? nil : SecureBytes(bytes: item.key)
    }

    func store(_ key: TransformedKey, expiresAt: Date) {
        items[key.kdfID] = Item(key: key.key.withUnsafeBytes { Array($0) }, expiresAt: expiresAt)
    }

    func remove(kdfID: Data) { items[kdfID] = nil }
    func removeAll() { items = [:] }
}

/// The setting and the clock, for QuickUnlock.
@MainActor
final class QuickUnlockSetting {
    var timeout = QuickUnlockTimeout.oneDay
    var now = Date(timeIntervalSince1970: 2_000_000_000)
}

private let password = "quick unlock"
private let fastKdf = CreateOptions(name: "Quick", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)

@MainActor
private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct QuickUnlockTests {
    let store = MemoryQuickUnlockStore()
    let setting = QuickUnlockSetting()
    let source: MemorySource
    let quickUnlock: QuickUnlock

    init() async throws {
        source = MemorySource(try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf).save())
        let setting = setting
        quickUnlock = QuickUnlock(store: store, timeout: { setting.timeout }, now: { setting.now })
        await store.setNow(setting.now)
    }

    private func document() -> DatabaseDocument {
        let document = DatabaseDocument(source: source, name: "Quick")
        document.idleLock = IdleLock(timeout: { nil }, documents: { [] })
        document.quickUnlock = quickUnlock
        return document
    }

    private func storedID() throws -> Data { try DatabaseSession.kdfID(of: try #require(source.data)) }

    private func titles() async throws -> Set<String> {
        let session = try await DatabaseSession.open(try #require(source.data), key: CompositeKey(password: password))
        return Set(try await session.snapshot().entries.map(\.title))
    }

    @discardableResult
    private func add(_ title: String, to document: DatabaseDocument) async -> CommandResult? {
        guard let root = document.snapshot?.rootGroup else { return nil }
        return await document.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue(title)])))
    }

    /// Unlocked with the master key, then locked as on sleep: Touch ID is offered.
    private func quickUnlocked() async throws -> DatabaseDocument {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        try #require(document.phase == .unlocked)
        document.lock()
        await document.checkQuickUnlock()
        try #require(document.canQuickUnlock)
        await document.unlockWithTouchID()
        try #require(document.phase == .unlocked)
        return document
    }

    // MARK: Keeping the key

    @Test func unlockingWithTheMasterKeyKeepsTheKey() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        let items = await store.items
        #expect(Array(items.keys) == [try storedID()])
        #expect(items.values.first?.expiresAt == setting.now.addingTimeInterval(24 * 60 * 60))
        #expect(!document.isReadOnly)
    }

    @Test func offKeepsNothing() async throws {
        setting.timeout = .off
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        await add("Entry", to: document)
        #expect(await store.items.isEmpty)
        document.lock()
        await document.checkQuickUnlock()
        #expect(!document.canQuickUnlock)
    }

    /// Each save has a new salt: the key for it replaces the one before, and
    /// keeps the expiry counted from the master key.
    @Test func savingReplacesTheKey() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        let before = try storedID()
        setting.now += 60
        await add("Entry", to: document)
        let after = try storedID()
        #expect(before != after)
        let items = await store.items
        #expect(Array(items.keys) == [after])
        #expect(items.values.first?.expiresAt == setting.now.addingTimeInterval(24 * 60 * 60 - 60))
    }

    @Test func nothingIsKeptOnceTheMasterKeyIsTooOld() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        await store.removeAll()
        setting.now += 24 * 60 * 60
        await add("Entry", to: document)
        #expect(await store.items.isEmpty)
    }

    /// A shorter setting applies to the next key kept.
    @Test func aShorterSettingAppliesToTheNextKey() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        setting.timeout = .oneHour
        await add("Entry", to: document)
        #expect(await store.items.values.first?.expiresAt == setting.now.addingTimeInterval(60 * 60))
    }

    /// A database created in Kedge: its master key was just chosen.
    @Test func aNewDatabaseKeepsTheKey() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("New.kdbx")
        let session = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf)
        let data = try await session.save()
        try data.write(to: url)
        let document = try await DatabaseDocument(location: try DatabaseLocation(url: url), session: session,
                                                  version: VersionToken(contentsOf: data), quickUnlock: quickUnlock)
        defer { document.close() }
        #expect(Array(await store.items.keys) == [try DatabaseSession.kdfID(of: data)])
    }

    /// ⌘L while a save is still running: the save's key isn't kept, though
    /// the database locks only once the save is done.
    @Test func lockAllDuringASaveKeepsNothing() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        await source.gate.close()
        let edit = Task { await add("Entry", to: document) }
        await source.gate.waitForHeldWrite()
        await DatabaseDocument.lockAllManually([document], quickUnlock: quickUnlock)
        #expect(document.phase == .unlocked, "waits for the save")
        await source.gate.open()
        _ = await edit.value
        try await waitUntil { document.phase == .locked }
        #expect(await store.items.isEmpty)
        await document.checkQuickUnlock()
        #expect(!document.canQuickUnlock)
    }

    /// Another choice in Settings ends quick unlock: a database already
    /// unlocked keeps no key until its master key is entered again.
    @Test func aChangedSettingKeepsNothingUntilTheMasterKey() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        await quickUnlock.forgetAll()
        await add("Entry", to: document)
        #expect(await store.items.isEmpty)
        document.lock()
        await document.unlock(password: password, keyFileURL: nil)
        #expect(Array(await store.items.keys) == [try storedID()])
    }

    // MARK: Unlocking with Touch ID

    @Test func touchIDOpensReadOnly() async throws {
        let document = try await quickUnlocked()
        #expect(document.isReadOnly)
        #expect(document.statusLine == "Read-Only")
        #expect(await store.touchIDPrompts == 1)
        // The key stays for the next time.
        #expect(await store.items.keys.contains(try storedID()))
    }

    @Test func cancellingTouchIDStaysLocked() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        document.lock()
        await document.checkQuickUnlock()
        await store.setCancelTouchID(true)
        await document.unlockWithTouchID()
        #expect(document.phase == .locked)
        #expect(document.error == nil)
        #expect(document.canQuickUnlock)
    }

    @Test func anExpiredKeyIsNotOffered() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        document.lock()
        await store.setNow(setting.now.addingTimeInterval(24 * 60 * 60))
        await document.checkQuickUnlock()
        #expect(!document.canQuickUnlock)
        #expect(await store.items.isEmpty)
    }

    /// Locked while Touch ID is asked (⌘L, sleep): the key that comes back
    /// opens nothing.
    @Test func lockingDuringTouchIDStaysLocked() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        document.lock()
        await document.checkQuickUnlock()
        await store.touchIDGate.close()
        let unlock = Task { await document.unlockWithTouchID() }
        await store.touchIDGate.waitForHeldWrite()
        DatabaseDocument.lockAll([document])
        await store.touchIDGate.open()
        await unlock.value
        #expect(document.phase == .locked)
        #expect(document.snapshot == nil)
    }

    /// A key that expired (or was removed) after the lock screen offered it:
    /// the button goes, and the lock screen says why.
    @Test func aKeyGoneSinceItWasOfferedSaysSo() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        document.lock()
        await document.checkQuickUnlock()
        #expect(document.canQuickUnlock)
        await store.removeAll()
        await document.unlockWithTouchID()
        #expect(document.phase == .locked)
        #expect(!document.canQuickUnlock)
        #expect(document.error != nil)
    }

    /// A change in Settings ends Touch ID: lock screens that offer it stop.
    @Test func aChangedSettingUpdatesTheLockScreens() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        document.lock()
        await document.checkQuickUnlock()
        #expect(document.canQuickUnlock)
        await DatabaseDocument.endQuickUnlock([document], quickUnlock: quickUnlock)
        #expect(await store.items.isEmpty)
        #expect(!document.canQuickUnlock)
    }

    /// A key that doesn't open the file isn't offered again.
    @Test func aWrongKeyIsRemoved() async throws {
        let document = document()
        await store.put(try storedID(), key: [UInt8](repeating: 1, count: 32), expiresAt: .distantFuture)
        await document.checkQuickUnlock()
        #expect(document.canQuickUnlock)
        await document.unlockWithTouchID()
        #expect(document.phase == .locked)
        #expect(document.error != nil)
        #expect(!document.canQuickUnlock)
        #expect(await store.items.isEmpty)
    }

    /// Lock All (⌘L) is the user's: each database needs its master key again.
    /// Locking on sleep or when unused keeps Touch ID.
    @Test func lockAllForgetsAutomaticLockingKeeps() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        DatabaseDocument.lockAll([document])
        #expect(document.phase == .locked)
        await document.checkQuickUnlock()
        #expect(document.canQuickUnlock)

        await document.unlock(password: password, keyFileURL: nil)
        await DatabaseDocument.lockAllManually([document], quickUnlock: quickUnlock)
        #expect(document.phase == .locked)
        #expect(await store.items.isEmpty)
        await document.checkQuickUnlock()
        #expect(!document.canQuickUnlock)
    }

    // MARK: Editing asks for the master key

    @Test func anEditWaitsForTheMasterKey() async throws {
        let document = try await quickUnlocked()
        let oldID = try storedID()
        let edit = Task { await add("After Touch ID", to: document) }
        try await waitUntil { document.needsMasterKey }
        #expect(try storedID() == oldID) // nothing written yet

        await document.enterMasterKey(password: "wrong", keyFileURL: nil)
        #expect(document.masterKeyError != nil)
        #expect(document.needsMasterKey)
        #expect(document.isReadOnly)

        await document.enterMasterKey(password: password, keyFileURL: nil)
        #expect(await edit.value?.changed == true)
        #expect(!document.needsMasterKey)
        #expect(!document.isReadOnly)
        #expect(try await titles().contains("After Touch ID"))
        // The key for the saved version replaces the one Touch ID used.
        #expect(Array(await store.items.keys) == [try storedID()])
    }

    @Test func cancellingTheMasterKeyChangesNothing() async throws {
        let document = try await quickUnlocked()
        let before = source.data
        let edit = Task { await add("Never", to: document) }
        try await waitUntil { document.needsMasterKey }
        document.cancelMasterKey()
        #expect(await edit.value == nil)
        #expect(document.isReadOnly)
        #expect(!document.hasUnsavedChanges)
        #expect(source.data == before)
    }

    /// Locked while the master key is checked: the edit is dropped and the
    /// check, once done, neither unlocks nor keeps a key.
    @Test func lockingDuringTheMasterKeyCheckCancelsTheEdit() async throws {
        let document = try await quickUnlocked()
        let keys = Array(await store.items.keys)
        let edit = Task { await add("Never", to: document) }
        try await waitUntil { document.needsMasterKey }
        await source.readGate.close()
        let enter = Task { await document.enterMasterKey(password: password, keyFileURL: nil) }
        try await waitUntil { document.isEnteringMasterKey }
        DatabaseDocument.lockAll([document])
        #expect(await edit.value == nil)
        await source.readGate.open()
        await enter.value
        #expect(document.phase == .locked)
        #expect(document.snapshot == nil)
        #expect(Array(await store.items.keys) == keys)
    }

    /// No Cancel while the master key is being checked (the sheet disables
    /// it): a check that finished after Cancel would act on a request that
    /// was cancelled, or on the next one.
    @Test func cancellingWaitsForTheMasterKeyCheck() async throws {
        let document = try await quickUnlocked()
        let edit = Task { await add("Mine", to: document) }
        try await waitUntil { document.needsMasterKey }
        await source.readGate.close()
        let enter = Task { await document.enterMasterKey(password: password, keyFileURL: nil) }
        try await waitUntil { document.isEnteringMasterKey }
        document.cancelMasterKey()
        #expect(document.needsMasterKey)
        await source.readGate.open()
        await enter.value
        #expect(await edit.value?.changed == true)
        #expect(!document.isReadOnly)
    }

    @Test func lockingWhileAskingForTheMasterKeyCancelsTheEdit() async throws {
        let document = try await quickUnlocked()
        let edit = Task { await add("Never", to: document) }
        try await waitUntil { document.needsMasterKey }
        DatabaseDocument.lockAll([document])
        #expect(await edit.value == nil)
        #expect(document.phase == .locked)
        #expect(!document.needsMasterKey)
    }

    /// A drop of several items asks once.
    @Test func severalEditsAskOnce() async throws {
        let document = try await quickUnlocked()
        let root = try #require(document.snapshot?.rootGroup)
        let commands = ["One", "Two"].map {
            DatabaseCommand.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue($0)]))
        }
        let drop = Task { await document.apply(commands) }
        try await waitUntil { document.needsMasterKey }
        await document.enterMasterKey(password: password, keyFileURL: nil)
        await drop.value
        #expect(!document.needsMasterKey)
        #expect(try await titles().isSuperset(of: ["One", "Two"]))
    }

    /// A wrong key whose check ends after Cancel doesn't show in the next sheet.
    @Test func noOldErrorInTheNextRequest() async throws {
        let document = try await quickUnlocked()
        let edit = Task { await add("Never", to: document) }
        try await waitUntil { document.needsMasterKey }
        await document.enterMasterKey(password: "wrong", keyFileURL: nil)
        #expect(document.masterKeyError != nil)
        document.cancelMasterKey()
        _ = await edit.value
        #expect(document.masterKeyError == nil)

        let next = Task { await add("Next", to: document) }
        try await waitUntil { document.needsMasterKey }
        #expect(document.masterKeyError == nil)
        document.cancelMasterKey()
        _ = await next.value
    }

    /// The file was replaced by another database: the master key doesn't
    /// swap it in, the window locks.
    @Test func theMasterKeyDoesntOpenAnotherDatabase() async throws {
        let document = try await quickUnlocked()
        let edit = Task { await add("Never", to: document) }
        try await waitUntil { document.needsMasterKey }
        source.data = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf).save()
        await document.enterMasterKey(password: password, keyFileURL: nil)
        #expect(await edit.value == nil)
        #expect(document.phase == .locked)
        #expect(document.error != nil)
    }

    /// Touch ID opens a file with duplicate UUIDs repaired in memory only;
    /// the master key saves the repair with the edit.
    @Test func theRepairIsSavedOnceTheMasterKeyIsEntered() async throws {
        let url = try #require(Bundle(for: MemorySource.self).url(forResource: "duplicate-uuids", withExtension: "kdbx"))
        let original = try Data(contentsOf: url)
        let fixturePassword = "correct horse"
        let full = try await DatabaseSession.open(original, key: CompositeKey(password: fixturePassword))
        let key = try await full.transformedKey()
        await store.put(key.kdfID, key: key.key.withUnsafeBytes { Array($0) }, expiresAt: .distantFuture)
        let source = MemorySource(original)
        let document = DatabaseDocument(source: source, name: "Vault")
        document.idleLock = IdleLock(timeout: { nil }, documents: { [] })
        document.quickUnlock = quickUnlock

        await document.unlockWithTouchID()
        #expect(document.isReadOnly)
        #expect(!document.hasUnsavedChanges)
        #expect(source.data == original)

        let edit = Task { await add("Edited", to: document) }
        try await waitUntil { document.needsMasterKey }
        await document.enterMasterKey(password: fixturePassword, keyFileURL: nil)
        #expect(await edit.value?.changed == true)
        try await waitUntil { !document.hasUnsavedChanges }
        let saved = try await DatabaseSession.open(try #require(source.data), key: CompositeKey(password: fixturePassword)).snapshot()
        #expect(!saved.database.modified)
        #expect(Set(saved.entries.map(\.uuid)).count == saved.entries.count)
        #expect(saved.entries.contains { $0.title == "Edited" })
    }

    /// A version saved elsewhere while the master key is checked: it isn't
    /// loaded into the read-only session being replaced (which would lock the
    /// window), but checked afterwards, by the session that can edit.
    @Test func aChangeElsewhereWhileEnteringTheMasterKeyDoesntLock() async throws {
        let document = try await quickUnlocked()
        let edit = Task { await add("Mine", to: document) }
        try await waitUntil { document.needsMasterKey }
        await source.readGate.close()
        let enter = Task { await document.enterMasterKey(password: password, keyFileURL: nil) }
        try await waitUntil { document.isEnteringMasterKey }
        let other = try await DatabaseSession.open(try #require(source.data), key: CompositeKey(password: password))
        let root = try await other.snapshot().rootGroup
        try await other.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Elsewhere")])))
        source.data = try await other.save()
        let reload = Task { await document.reloadIfChanged() }
        await source.readGate.open()
        await enter.value
        await reload.value
        #expect(await edit.value?.changed == true)
        #expect(document.phase == .unlocked)
        #expect(!document.isReadOnly)
        try await waitUntil { !document.hasUnsavedChanges }
        #expect(try await titles().isSuperset(of: ["Mine", "Elsewhere"]))
    }

    @Test func aFullSessionNeedsNoMasterKey() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        #expect(await document.requestWritable())
        #expect(!document.needsMasterKey)
    }

    // MARK: Changes made elsewhere

    /// Another app's save has a new salt, which Touch ID's key doesn't open:
    /// the window locks (nothing is unsaved) and the old key goes.
    @Test func aChangeElsewhereLocksAReadOnlySession() async throws {
        let document = try await quickUnlocked()
        let other = try await DatabaseSession.open(try #require(source.data), key: CompositeKey(password: password))
        let root = try await other.snapshot().rootGroup
        try await other.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Elsewhere")])))
        source.data = try await other.save()

        await document.reloadIfChanged()
        #expect(document.phase == .locked)
        #expect(document.error != nil)
        #expect(await store.items.isEmpty)
    }

    /// A full session loads another app's version and keeps the key for it.
    @Test func aChangeElsewhereRefreshesTheKey() async throws {
        let document = document()
        await document.unlock(password: password, keyFileURL: nil)
        let other = try await DatabaseSession.open(try #require(source.data), key: CompositeKey(password: password))
        source.data = try await other.save()

        await document.reloadIfChanged()
        #expect(document.phase == .unlocked)
        #expect(Array(await store.items.keys) == [try storedID()])
    }
}

/// What is stored with a key, read without Touch ID.
@Suite struct QuickUnlockLeaseTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func validFromKeepingUntilExpiryInTheSameBoot() {
        let lease = QuickUnlockLease(keptAt: now, expiresAt: now + 60, bootSession: "boot-a")
        #expect(lease.isValid(now: now, bootSession: "boot-a"))
        #expect(!lease.isValid(now: now + 60, bootSession: "boot-a"))
        #expect(!lease.isValid(now: now - 1, bootSession: "boot-a")) // the clock set back
        #expect(!lease.isValid(now: now, bootSession: "boot-b"))
        #expect(!lease.isValid(now: now, bootSession: nil))
        #expect(!lease.isValid(now: now, bootSession: ""))
    }

    @Test func encodingRoundTripsAndGarbageIsNoLease() {
        let lease = QuickUnlockLease(keptAt: now - 60, expiresAt: now, bootSession: "boot-a")
        #expect(QuickUnlockLease(encoded: lease.encoded) == lease)
        #expect(QuickUnlockLease(encoded: Data("garbage".utf8)) == nil)
        #expect(QuickUnlockLease(encoded: nil) == nil)
    }

    /// The boot is identified by kern.bootsessionuuid, which changes on a
    /// restart and not with the clock.
    @Test func bootSessionIsReadable() throws {
        let boot = try #require(QuickUnlockLease.currentBootSession())
        #expect(UUID(uuidString: boot) != nil)
        #expect(QuickUnlockLease.currentBootSession() == boot)
    }
}

@Suite struct QuickUnlockTimeoutTests {
    @Test func offUnlessAKnownChoiceIsStored() throws {
        let name = "KedgeQuickUnlockTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(QuickUnlockTimeout.stored(in: defaults) == .off)
        defaults.set("1d", forKey: QuickUnlockTimeout.defaultsKey)
        #expect(QuickUnlockTimeout.stored(in: defaults) == .oneDay)
        defaults.set("forever", forKey: QuickUnlockTimeout.defaultsKey)
        #expect(QuickUnlockTimeout.stored(in: defaults) == .off)
        defaults.set(86400, forKey: QuickUnlockTimeout.defaultsKey)
        #expect(QuickUnlockTimeout.stored(in: defaults) == .off)
        #expect(QuickUnlockTimeout.off.duration == nil)
        #expect(QuickUnlockTimeout.allCases.dropFirst().allSatisfy { ($0.duration ?? 0) > 0 })
    }

    @MainActor @Test func noExpiryWhenOffUnsupportedPastOrForgotten() async {
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        var timeout = QuickUnlockTimeout.oneHour
        let quickUnlock = QuickUnlock(store: MemoryQuickUnlockStore(), timeout: { timeout }, now: { now })
        let entry = quickUnlock.masterKeyEntered()
        #expect(quickUnlock.expiry(for: entry) == now + 3600)
        now += 3600
        #expect(quickUnlock.expiry(for: entry) == nil)
        now -= 3600
        timeout = .off
        #expect(quickUnlock.expiry(for: entry) == nil)
        timeout = .oneHour
        await quickUnlock.forgetAll()
        #expect(!quickUnlock.isCurrent(entry))
        #expect(quickUnlock.expiry(for: entry) == nil)
        #expect(quickUnlock.expiry(for: quickUnlock.masterKeyEntered()) == now + 3600)
        let unsupported = QuickUnlock(store: nil, timeout: { .oneWeek }, now: { now })
        #expect(!unsupported.isEnabled)
        #expect(unsupported.expiry(for: unsupported.masterKeyEntered()) == nil)
    }

    /// Touch ID is asked for each time (clamshell mode comes and goes);
    /// keys are kept meanwhile, for when it's back.
    @MainActor @Test func touchIDIsCheckedWhenNeeded() {
        var biometry = false
        let quickUnlock = QuickUnlock(store: MemoryQuickUnlockStore(), timeout: { .oneDay }, hasBiometry: { biometry })
        #expect(!quickUnlock.isSupported)
        #expect(!quickUnlock.isEnabled)
        // Keys are kept meanwhile, so the setting can still be turned off.
        #expect(quickUnlock.canBeChosen)
        #expect(quickUnlock.expiry(for: quickUnlock.masterKeyEntered()) != nil)
        biometry = true
        #expect(quickUnlock.isEnabled)
    }
}

/// The test host (the app) has the app group, i.e. it was signed with a
/// team, and the Mac has Touch ID: only then is there a keychain to try.
/// `make app-test` and CI build without signing, so this runs in Xcode with
/// a team (Config/Local.xcconfig).
private let keychainAvailable: Bool = {
    guard let task = SecTaskCreateFromSelf(nil),
          SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) != nil
    else { return false }
    return KeychainQuickUnlockStore.appGroup() != nil && KeychainQuickUnlockStore.hasBiometry()
}()

/// The real keychain, in the App Sandbox (docs/architecture.md §4.2): the
/// lease is read without Touch ID, and one that expired or is from another
/// boot is removed without asking. Never reads a key (that asks for Touch
/// ID) and removes only its own items.
@Suite(.enabled(if: keychainAvailable, "needs a build signed with a team, on a Mac with Touch ID"))
struct KeychainQuickUnlockStoreTests {
    private func randomID() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }
    private func key(_ id: Data) -> TransformedKey { TransformedKey(kdfID: id, key: SecureBytes(bytes: [UInt8](repeating: 7, count: 32))) }

    @Test func leaseIsReadWithoutTouchIDAndEndsWithItsBoot() async throws {
        let store = try #require(KeychainQuickUnlockStore.appGroup())
        let id = randomID()
        defer { Task { await store.remove(kdfID: id) } }
        try await store.store(key(id), expiresAt: Date() + 60)
        #expect(await store.hasKey(for: id))

        var afterRestart = store
        afterRestart.bootSession = { "another boot" }
        #expect(!(await afterRestart.hasKey(for: id)))
        #expect(!(await store.hasKey(for: id)), "removed when found invalid")
    }

    @Test func anExpiredLeaseIsRemoved() async throws {
        let store = try #require(KeychainQuickUnlockStore.appGroup())
        let id = randomID()
        defer { Task { await store.remove(kdfID: id) } }
        try await store.store(key(id), expiresAt: Date() + 60)
        var later = store
        later.now = { Date() + 120 }
        #expect(!(await later.hasKey(for: id)))
        #expect(!(await store.hasKey(for: id)))
    }

    /// The lease is a second item; without it, the key goes too.
    @Test func aKeyWithoutItsLeaseIsRemoved() async throws {
        let store = try #require(KeychainQuickUnlockStore.appGroup())
        let id = randomID()
        defer { Task { await store.remove(kdfID: id) } }
        try await store.store(key(id), expiresAt: Date() + 60)
        let account = id.map { String(format: "%02x", $0) }.joined()
        func item(_ service: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
             kSecAttrAccessGroup as String: store.accessGroup, kSecAttrAccount as String: account,
             kSecUseDataProtectionKeychain as String: true]
        }
        #expect(SecItemDelete(item(KeychainQuickUnlockStore.leaseService) as CFDictionary) == errSecSuccess)
        #expect(!(await store.hasKey(for: id)))
        #expect(SecItemDelete(item(KeychainQuickUnlockStore.service) as CFDictionary) == errSecItemNotFound)
    }

    @Test func storingReplacesAndRemovingRemoves() async throws {
        let store = try #require(KeychainQuickUnlockStore.appGroup())
        let id = randomID()
        defer { Task { await store.remove(kdfID: id) } }
        try await store.store(key(id), expiresAt: Date() - 1)
        try await store.store(key(id), expiresAt: Date() + 60)
        #expect(await store.hasKey(for: id))
        await store.remove(kdfID: id)
        #expect(!(await store.hasKey(for: id)))
    }
}
