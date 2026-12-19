// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore
import Observation
import OSLog

/// One database window: where the bytes live, the engine session while
/// unlocked, the latest snapshot for the UI, and the save state machine.
///
/// Every async operation captures `generation` when it starts and re-checks it
/// after each `await`: `lock()` bumps it, so work that started before a lock
/// can never touch the state of the locked (or re-unlocked) document.
@MainActor @Observable
final class DatabaseDocument {
    enum Phase: Equatable {
        case locked
        case unlocking
        case unlocked
    }

    /// Why saving stopped and needs the user. Edits stay in memory.
    enum SaveBlock {
        /// The stored file has a master key we don't know (changed elsewhere).
        /// Kedge doesn't merge across a key change: the user saves a copy or
        /// discards, then unlocks with the new key (docs/architecture.md §5.2).
        case keyChanged
        /// The file at our path is now a different database. Never merged.
        case differentDatabase
        /// The file was moved or deleted. Never recreated.
        case fileMissing
    }

    enum SaveStatus {
        case idle
        case saving
        case failed(String)
        case blocked(SaveBlock)
    }

    private(set) var location: DatabaseLocation?
    private(set) var phase: Phase = .locked
    private(set) var snapshot: Snapshot? {
        didSet { snapshotVersion &+= 1 }
    }
    /// Changes whenever `snapshot` is replaced; cheaper to observe than the snapshot itself.
    private(set) var snapshotVersion = 0
    private(set) var saveStatus: SaveStatus = .idle
    /// Bumped by the New Entry command; the browser opens the editor.
    var newEntryRequests = 0
    /// Bumped by the New Group command; the browser asks for a name.
    var newGroupRequests = 0
    /// Bumped by Find (⌘F); the browser focuses the search field.
    var searchRequests = 0
    /// Identifies this window's database in drags (BrowserLogic.DraggedItem).
    let dragID = UUID()
    /// The last error from an edit or reveal, for an alert; cleared by the UI.
    var error: String?
    /// Set while a sheet that shows `error` itself is up (the history): the
    /// window's alert would be under it. One alert at a time.
    var errorsShownInSheet = false
    /// Set while a browser sheet (editor, group name, history) is presented:
    /// browser menu commands (New Entry, New Group, Find) are disabled then.
    var hasSheet = false
    /// Status line after a save that had to merge.
    private(set) var lastMergeNote: String?

    /// Committed changes in memory (edits, merges) vs. how many are written.
    /// KeePassLib's Modified flag can't be used: the engine clears it when
    /// serializing, before the write succeeds.
    private var changeCount = 0
    private var savedCount = 0
    private var source: DatabaseSource
    private let fallbackName: String
    private var session: DatabaseSession?
    private var generation = 0
    /// Version of the stored file that our in-memory state is based on.
    private var baseVersion: VersionToken?
    /// The running save loop; callers await it instead of starting another.
    private var saveTask: Task<Bool, Never>?
    /// Edits applied in the engine whose result hasn't come back yet. They
    /// count as unsaved: closing or quitting now would drop them.
    private(set) var editsInFlight = 0
    /// Where the AutoFill extension finds this database: every version read
    /// or written is copied there (M2 spike: the last one wins). nil keeps
    /// no copy.
    var autoFillCache: (any AutoFillStore)?
    /// Told when this document unlocks and locks. Tests set their own.
    @ObservationIgnored var idleLock = IdleLock.shared
    /// Touch ID unlock; nil turns it off. Tests set their own.
    @ObservationIgnored var quickUnlock: QuickUnlock? = QuickUnlock.shared
    /// The lock screen offers Touch ID: a key for the stored version is kept
    /// (see `checkQuickUnlock`).
    private(set) var canQuickUnlock = false
    /// An edit in a read-only session waits for the master key: the window
    /// asks for it (`enterMasterKey`, `cancelMasterKey`).
    private(set) var needsMasterKey = false
    /// Checking a master key entered for an edit.
    private(set) var isEnteringMasterKey = false
    /// Why the last master key entered for an edit didn't work.
    var masterKeyError: String?

    /// Open documents, for the quit guard and Lock All.
    private(set) static var openDocuments: [ObjectIdentifier: DatabaseDocument] = [:]

    var hasUnsavedChanges: Bool { changeCount != savedCount }
    /// Unlocked with Touch ID: it reads, and asks for the master key before
    /// any edit (docs/architecture.md §4.2).
    var isReadOnly: Bool { session?.isReadOnly ?? false }
    /// Whether the engine session (and with it the key) is held. For tests.
    var hasSession: Bool { session != nil }
    var isSaving: Bool { if case .saving = saveStatus { true } else { false } }
    var saveBlock: SaveBlock? { if case .blocked(let block) = saveStatus { block } else { nil } }
    /// The window stays open until everything is saved (or explicitly discarded).
    var mustNotClose: Bool { hasUnsavedChanges || editsInFlight > 0 }
    /// A save failed or is blocked: the user has to act.
    var needsAttention: Bool {
        switch saveStatus {
        case .failed, .blocked: hasUnsavedChanges
        case .idle, .saving: false
        }
    }
    var displayName: String { snapshot?.database.name.nonEmpty ?? location?.name ?? fallbackName }
    // Menu commands (KedgeCommands).
    var canAddEntry: Bool { phase == .unlocked && !hasSheet }
    var canSearch: Bool { phase == .unlocked && !hasSheet }
    /// Save needs unsaved changes and a file it may write to.
    var canSave: Bool { hasUnsavedChanges && saveBlock == nil }
    /// Lock only when it loses nothing: locking drops unsaved changes. For
    /// Lock All, which waits until then.
    var canLock: Bool { phase == .unlocked && !mustNotClose }

    /// The quit guard: saves every document that must not close, and returns
    /// all documents still unsaved afterwards, for the app to ask about. All
    /// are checked again: one can become unsaved while another is saving.
    static func saveBeforeQuit(_ documents: [DatabaseDocument]) async -> [DatabaseDocument] {
        for document in documents where document.mustNotClose { await document.save() }
        return documents.filter(\.mustNotClose)
    }

    /// Lock (⌘L) and automatic locking (sleep, screen lock, `IdleLock`). Each document
    /// locks as soon as that loses nothing: what's saved right away (an
    /// unlock still running too; the Mac may be asleep before any save
    /// finishes), one being saved when its save is done, and one with an open
    /// entry editor when the editor closes. A document whose changes couldn't
    /// be saved stays unlocked rather than lose them.
    static func lockAll(_ documents: [DatabaseDocument] = Array(openDocuments.values)) {
        Pasteboard.clearSecret()
        for document in documents where document.phase != .locked && !document.needsAttention {
            document.lockRequested = true
            document.lockIfRequested()
        }
    }

    /// Lock All (⌘L), as the user's own choice: also ends quick unlock, so
    /// each database needs its master key again. Automatic locking keeps it.
    static func lockAllManually(_ documents: [DatabaseDocument] = Array(openDocuments.values),
                                quickUnlock: QuickUnlock? = .shared) async {
        // Locking first, not after the keychain.
        lockAll(documents)
        await endQuickUnlock(documents, quickUnlock: quickUnlock)
    }

    /// Ends quick unlock (Lock All, a change in Settings): removes the keys,
    /// and the lock screens check again once they are gone.
    static func endQuickUnlock(_ documents: [DatabaseDocument] = Array(openDocuments.values),
                               quickUnlock: QuickUnlock? = .shared) async {
        await quickUnlock?.forgetAll()
        for document in documents { await document.checkQuickUnlock() }
    }

    /// Stops the reports of changes to the file, which run while unlocked
    /// (see `reloadIfChanged`).
    @ObservationIgnored private var stopObserving: (@Sendable () -> Void)?
    /// The running check for changes made elsewhere; edits wait for it.
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// A change was reported while it couldn't be checked: check after that.
    @ObservationIgnored private var recheckPending = false

    /// Lock All is waiting for this document to lose nothing by locking.
    @ObservationIgnored private var lockRequested = false
    /// An entry editor is open: locking would drop what's typed there, so a
    /// lock waits for it (KeePass does the same with dialogs).
    @ObservationIgnored private var editorOpen = false

    /// Edits waiting for the master key (`requestWritable`).
    @ObservationIgnored private var masterKeyWaiters: [CheckedContinuation<Bool, Never>] = []
    /// The id of the transformed key this document last kept or used, to
    /// remove when another replaces it.
    @ObservationIgnored private var quickUnlockKDFID: Data?
    /// When the master key was entered for this session; nil after Touch
    /// ID. Keys kept for it expire counting from here.
    @ObservationIgnored private var masterKeyEntered: QuickUnlock.MasterKeyEntry?

    func editorOpened() { editorOpen = true }

    func editorClosed() {
        editorOpen = false
        lockIfRequested()
        if recheckPending { Task { await reloadIfChanged() } }
    }

    private func lockIfRequested() {
        guard lockRequested, !editorOpen, canLock || phase == .unlocking else { return }
        lock()
    }

    /// The window subtitle: a save problem first, then unsaved edits, then
    /// the last merge.
    var statusLine: String {
        if needsAttention { return String(localized: "Not Saved") }
        if hasUnsavedChanges { return String(localized: "Edited") }
        if isReadOnly { return String(localized: "Read-Only") }
        return lastMergeNote ?? ""
    }

    init(location: DatabaseLocation) throws {
        let (url, refreshed) = try location.resolve()
        self.location = refreshed ?? location
        self.source = LocalFileSource(url: url)
        self.fallbackName = location.name
        self.autoFillCache = Self.defaultAutoFillCache()
        if refreshed != nil { RecentDatabases.shared.note(refreshed!) }
        Self.openDocuments[ObjectIdentifier(self)] = self
    }

    /// For a database created in this window: already unlocked, with the
    /// master key just chosen, so Touch ID can open it as after an unlock.
    init(location: DatabaseLocation, session: DatabaseSession, version: VersionToken,
         quickUnlock: QuickUnlock? = .shared) async throws {
        let (url, _) = try location.resolve()
        self.location = location
        self.source = LocalFileSource(url: url)
        self.fallbackName = location.name
        self.autoFillCache = Self.defaultAutoFillCache()
        self.quickUnlock = quickUnlock
        self.session = session
        self.baseVersion = version
        self.snapshot = try await session.snapshot()
        Self.openDocuments[ObjectIdentifier(self)] = self
        masterKeyEntered = quickUnlock?.masterKeyEntered()
        didUnlock()
        await keepTransformedKey(of: session, generation: generation)
    }

    /// For tests: any source, no bookmarks or recents.
    init(source: DatabaseSource, name: String) {
        self.source = source
        self.fallbackName = name
    }

    /// Called when the window goes away. The window can only close once
    /// everything is saved (see `mustNotClose`), so nothing is lost here.
    func close() {
        lock()
        Self.openDocuments[ObjectIdentifier(self)] = nil
    }

    // MARK: - Lock state

    func unlock(password: String?, keyFileURL: URL?) async {
        guard phase == .locked else { return }
        let gen = generation
        phase = .unlocking
        error = nil
        do {
            let keyFile = try keyFileURL.map(Self.readKeyFile)
            let stored = try await source.read()
            let session = try await Self.open(stored.data, password: password, keyFile: keyFile?.data)
            let snapshot = try await session.snapshot()
            guard gen == generation else { return }
            self.session = session
            self.baseVersion = stored.version
            self.snapshot = snapshot
            masterKeyEntered = quickUnlock?.masterKeyEntered()
            didUnlock()
            remember(keyFileBookmark: keyFile?.bookmark)
            await copyForAutoFill(stored.data)
            await keepTransformedKey(of: session, generation: gen)
            guard gen == generation else { return } // locked meanwhile
            // The engine repairs some damage on open (e.g. duplicate UUIDs),
            // as KeePass does. Save the repair like any other change.
            if snapshot.database.modified {
                changeCount += 1
                await save()
            }
        } catch {
            guard gen == generation else { return }
            phase = .locked
            self.error = error.localizedDescription
        }
    }

    private func didUnlock() {
        phase = .unlocked
        observeSource()
        idleLock.databaseUnlocked()
    }

    /// Drops the session (and with it all key material in the engine) and
    /// invalidates every operation still in flight. Unsaved changes are
    /// lost: callers only lock when there are none, or to discard them.
    func lock() {
        generation &+= 1
        stopObserving?()
        stopObserving = nil
        reloadTask = nil
        recheckPending = false
        session = nil
        saveTask = nil
        editsInFlight = 0
        lockRequested = false
        editorOpen = false // the editor goes away with the unlocked window
        hasSheet = false
        error = nil // shown on the lock screen otherwise, as if unlocking had failed
        lastMergeNote = nil
        changeCount = 0
        savedCount = 0
        saveStatus = .idle
        snapshot = nil
        baseVersion = nil
        masterKeyEntered = nil
        canQuickUnlock = false // the lock screen checks again
        isEnteringMasterKey = false
        finishMasterKeyRequest(false)
        phase = .locked
        idleLock.databaseLocked()
    }

    /// Throws away changes that couldn't be saved by locking.
    func discardUnsavedChanges() {
        lock()
    }

    // MARK: - Reading

    /// A field of the entry, or of one of its history versions.
    func secret(_ field: String, of entry: ItemID, version: Int? = nil) async -> SecureBytes? {
        await read { try await $0.field(field, of: entry, version: version) }
    }

    /// An attachment of the entry, or of one of its history versions.
    func attachment(_ name: String, of entry: ItemID, version: Int? = nil) async -> SecureBytes? {
        await read { try await $0.attachment(name, of: entry, version: version) }
    }

    /// The entry's history versions, oldest first.
    func history(of entry: ItemID) async -> [EntryRecord] {
        await read { try await $0.history(of: entry) } ?? []
    }

    /// Nothing, not even a failure, if the document was locked meanwhile:
    /// a secret read before the lock must not be shown or copied after it.
    private func read<T: Sendable>(_ body: (DatabaseSession) async throws -> T) async -> T? {
        guard let session else { return nil }
        let gen = generation
        do {
            let value = try await body(session)
            return gen == generation ? value : nil
        } catch {
            if gen == generation { self.error = error.localizedDescription }
            return nil
        }
    }

    // MARK: - Editing

    /// Applies one edit and saves right away (macOS convention). This is
    /// safe because saving merges instead of overwriting.
    @discardableResult
    func apply(_ command: DatabaseCommand) async -> CommandResult? {
        guard session != nil else { return nil }
        // Unlocked with Touch ID: the master key first, before anything changes.
        if isReadOnly, !(await requestWritable()) { return nil }
        let gen = generation
        defer {
            if gen == generation {
                // A lock waiting for this edit: it may change nothing, fail, or be saved.
                lockIfRequested()
                // A change reported meanwhile, if no save picks it up.
                if recheckPending, !mayNotReload { Task { await reloadIfChanged() } }
            }
        }
        // In flight until the change is counted; from then on
        // hasUnsavedChanges covers it. Not until our own save returns:
        // another waiter on that save (the quit guard) would see a saved
        // document as still busy.
        editsInFlight += 1
        // A version saved elsewhere may be replacing the session's: the edit
        // goes to the new one.
        if let reloadTask { await reloadTask.value }
        guard gen == generation, let session else { return nil }
        let result: CommandResult
        do {
            result = try await session.apply(command)
        } catch {
            if gen == generation {
                editsInFlight -= 1
                self.error = error.localizedDescription
            }
            return nil
        }
        guard gen == generation else { return nil }
        if result.changed { changeCount += 1 }
        editsInFlight -= 1
        guard result.changed else { return result }
        lastMergeNote = nil
        // Save even if refreshing the view fails: the change is in the engine.
        if let snapshot = try? await session.snapshot(), gen == generation { self.snapshot = snapshot }
        await save()
        return result
    }

    /// Several edits, as one drop makes: in a session unlocked with Touch
    /// ID, the master key is asked for once, not for each.
    func apply(_ commands: [DatabaseCommand]) async {
        guard await requestWritable() else { return }
        for command in commands { await apply(command) }
    }

    // MARK: - Saving

    /// Saves with optimistic concurrency. If the file changed since we read
    /// it (KeePass on Windows, a sync client, ...), the other version is
    /// merged in with KeePassLib's Synchronize and we try again. We never
    /// overwrite blindly. Returns once everything committed so far is written,
    /// or saving failed or is blocked (see `saveStatus`).
    func save() async {
        guard session != nil else { return }
        if saveTask == nil {
            let gen = generation
            saveTask = Task { await self.saveLoop(generation: gen) }
        }
        _ = await saveTask?.value
    }

    /// The one running save: writes until nothing is unsaved, or a save
    /// fails or is blocked. Edits made meanwhile are picked up by the next
    /// iteration. It clears `saveTask` itself, as its last step on the main
    /// actor, so a waiter never sees a finished task and an edit after that
    /// point starts a new loop.
    private func saveLoop(generation gen: Int) async -> Bool {
        defer {
            if gen == generation {
                saveTask = nil
                // A lock waiting for this save: if it failed, the lock is
                // dropped, so a retry much later doesn't lock unexpectedly.
                if needsAttention { lockRequested = false } else { lockIfRequested() }
                if recheckPending { Task { await self.reloadIfChanged() } }
            }
        }
        while gen == generation, let session, hasUnsavedChanges, saveBlock == nil {
            saveStatus = .saving
            guard await saveOnce(session, generation: gen) else { return false } // .failed or .blocked
            guard gen == generation else { return false }
            saveStatus = .idle
        }
        return true
    }

    func retrySave() async {
        if !isSaving { saveStatus = .idle }
        await save()
    }

    /// One save attempt, with merge-and-retry on conflict.
    private func saveOnce(_ session: DatabaseSession, generation gen: Int) async -> Bool {
        guard var ifMatch = baseVersion else {
            saveStatus = .failed(String(localized: "The database has no stored version to save over."))
            return false
        }
        var relocated = false
        do {
            for _ in 0..<5 {
                let target = changeCount
                let bytes = try await session.save()
                guard gen == generation else { return false }
                do {
                    let written = try await source.write(bytes, ifMatch: ifMatch)
                    guard gen == generation else { return false }
                    baseVersion = written
                    savedCount = target
                    await copyForAutoFill(bytes)
                    // Each save has a new salt: keep the key that opens it.
                    await keepTransformedKey(of: session, generation: gen)
                    return true
                } catch DatabaseSourceError.missing {
                    guard gen == generation else { return false }
                    // Moved or renamed (Finder, a sync client)? The bookmark
                    // follows the file. Continue there; the root-group check
                    // on merge still rejects a different database.
                    if !relocated, relocate() {
                        relocated = true
                        continue
                    }
                    saveStatus = .blocked(.fileMissing)
                    return false
                } catch DatabaseSourceError.conflict(let current) {
                    guard gen == generation else { return false }
                    do {
                        try await session.merge(current.data)
                    } catch EngineError.invalidKey {
                        if gen == generation { saveStatus = .blocked(.keyChanged) }
                        return false
                    } catch EngineError.differentDatabase {
                        if gen == generation { saveStatus = .blocked(.differentDatabase) }
                        return false
                    }
                    guard gen == generation else { return false }
                    changeCount += 1
                    ifMatch = current.version
                    lastMergeNote = String(localized: "Merged changes from another app.")
                    // Show the merged state now, not after the next write
                    // (seconds of KDF): whether or not that write goes
                    // through, and so that views reading the engine by
                    // position (the history) read again right away.
                    if let snapshot = try? await session.snapshot(), gen == generation { self.snapshot = snapshot }
                }
            }
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey:
                String(localized: "The database keeps changing on disk. Try saving again.")])
        } catch {
            if gen == generation { saveStatus = .failed(error.localizedDescription) }
            return false
        }
    }

    // MARK: - Changes made elsewhere

    private func observeSource() {
        stopObserving?()
        stopObserving = source.observeChanges { [weak self] in
            Task { @MainActor [weak self] in await self?.reloadIfChanged() }
        }
    }

    /// The file may have changed outside Kedge: its file presenter reported a
    /// change, or the app became active. With no unsaved changes, a new
    /// version replaces the session's (KeePassXC reloads the same way): the
    /// file is the truth, and nothing is written. With unsaved changes, the
    /// save that is due merges it. Edits wait while a version is loaded.
    /// One check at a time. A change reported meanwhile, while saving, with
    /// unsaved changes or while an entry editor is open (whose entry could
    /// change under it), is checked after that.
    func reloadIfChanged() async {
        guard phase == .unlocked, session != nil else { return }
        guard reloadTask == nil, !mayNotReload else {
            recheckPending = true
            return
        }
        let gen = generation
        let task = Task {
            repeat {
                recheckPending = false
                await reloadOnce(generation: gen)
            } while recheckPending && gen == generation && !mayNotReload
            if gen == generation { reloadTask = nil }
        }
        reloadTask = task
        await task.value
    }

    /// Also while the master key is checked: the read-only session is about
    /// to be replaced, and loading into it would lock the window.
    private var mayNotReload: Bool { saveTask != nil || mustNotClose || editorOpen || isEnteringMasterKey }

    private func reloadOnce(generation gen: Int) async {
        guard let session, !mayNotReload, let base = baseVersion else { return }
        // Moved or deleted: saving deals with that, when there is something to
        // save. Nothing else changes the session meanwhile: edits wait for
        // this, and saves need edits.
        guard let current = try? await source.read(), gen == generation, current.version != base else { return }
        do {
            try await session.reload(current.data)
        } catch EngineError.readOnly {
            // Unlocked with Touch ID, whose key opens only the version it
            // was made for. Nothing is unsaved: lock, and the master key
            // opens the new one.
            if gen == generation {
                if let id = quickUnlockKDFID { await quickUnlock?.store?.remove(kdfID: id) }
                guard gen == generation else { return }
                lockForChange(String(localized: "The database was changed elsewhere. Unlock it with its master password to see the changes."))
            }
            return
        } catch EngineError.invalidKey {
            if gen == generation {
                lockForChange(String(localized: "The database was changed elsewhere with another password or key file. Unlock it with that one."))
            }
            return
        } catch EngineError.differentDatabase {
            if gen == generation {
                lockForChange(String(localized: "The file now holds a different database. Unlock to open it."))
            }
            return
        } catch {
            // Most likely caught mid-write (a sync client writing in place):
            // the change reported at the end of that write reads it whole.
            let error = error as NSError
            Self.log.notice("Couldn't load a changed file: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
            return
        }
        guard gen == generation else { return }
        baseVersion = current.version
        lastMergeNote = String(localized: "Loaded changes from another app.")
        let snapshot = try? await session.snapshot()
        guard gen == generation else { return }
        if let snapshot { self.snapshot = snapshot }
        await copyForAutoFill(current.data)
        // The other app's save has its own salt: keep the key that opens it.
        await keepTransformedKey(of: session, generation: gen)
        // Duplicate UUIDs are repaired on loading, as on unlocking: save that.
        guard snapshot?.database.modified == true, gen == generation else { return }
        changeCount += 1
        await save()
    }

    /// The file changed in a way Kedge doesn't merge (docs/architecture.md
    /// §5.2): show the lock screen, which says why, to unlock the new
    /// version. Only when that loses nothing: with an edit waiting or an
    /// editor open, checked again after it. Unsaved changes stay; their
    /// save stops and offers a copy, as for any save.
    private func lockForChange(_ message: String) {
        guard !mustNotClose, !editorOpen else {
            recheckPending = true
            return
        }
        lock()
        error = message
    }

    private func copyForAutoFill(_ data: Data) async {
        do {
            try await autoFillCache?.store(data, name: displayName)
        } catch {
            // AutoFill then offers an older version; saving itself succeeded.
            let error = error as NSError
            Self.log.error("Couldn't update the copy for AutoFill: \(error.domain, privacy: .public) \(error.code, privacy: .public), \(error.localizedDescription)")
        }
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kedge", category: "document")

    private static func defaultAutoFillCache() -> (any AutoFillStore)? {
        #if DEBUG
        // UI tests use throwaway databases; keep them out of the user's container.
        if UITestHooks.isActive { return nil }
        #endif
        return AutoFillCache.appGroup()
    }

    /// Re-resolves the bookmark after the file went missing. Returns true if
    /// it now points to an existing file elsewhere, which becomes the source.
    private func relocate() -> Bool {
        guard let location, let current = source as? LocalFileSource,
              let resolved = try? location.resolve(),
              resolved.url.standardizedFileURL != current.url.standardizedFileURL else { return false }
        let (url, refreshed) = resolved
        // Deleting in Finder moves the file to the Trash, and the bookmark
        // follows it there. A trashed file counts as deleted.
        guard !Self.isInTrash(url) else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        source = LocalFileSource(url: url)
        observeSource()
        if let refreshed {
            self.location = refreshed
            RecentDatabases.shared.note(refreshed)
        }
        return true
    }

    /// The user's Trash (~/.Trash) or a volume's (/Volumes/X/.Trashes/<uid>).
    /// Checked by path: in the sandbox, FileManager's trash directory is the
    /// container's, not the user's.
    nonisolated static func isInTrash(_ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        return components.contains(".Trash") || components.contains(".Trashes")
    }

    /// Writes the current state (including unsaved changes) to a new file
    /// the user picked. An escape hatch when saving is blocked.
    func saveCopy(to url: URL) async throws {
        guard let session else { return }
        // Never over the database's own file: that would be exactly the
        // blind overwrite the blocked save is preventing.
        if let current = source as? LocalFileSource,
           url.standardizedFileURL.resolvingSymlinksInPath() == current.url.standardizedFileURL.resolvingSymlinksInPath() {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey:
                String(localized: "That's the database file itself. Choose a different file for the copy.")])
        }
        _ = try await LocalFileSource(url: url).create(try await session.save())
    }

    // MARK: - Quick unlock

    /// Whether Touch ID can unlock the stored version, for the lock screen.
    /// Asks for no Touch ID: reads the file's header and the key's lease.
    func checkQuickUnlock() async {
        guard phase == .locked, let quickUnlock, quickUnlock.isEnabled, let store = quickUnlock.store else {
            canQuickUnlock = false
            return
        }
        let gen = generation
        var available = false
        if let stored = try? await source.read(), let id = try? DatabaseSession.kdfID(of: stored.data) {
            available = await store.hasKey(for: id)
        }
        guard gen == generation, phase == .locked else { return }
        canQuickUnlock = available
    }

    /// Unlocks with Touch ID and the transformed key kept for the stored
    /// version, without the KDF. The session is read-only. Cancelling
    /// Touch ID leaves the lock screen as it was.
    func unlockWithTouchID() async {
        guard phase == .locked, let store = quickUnlock?.store else { return }
        let gen = generation
        phase = .unlocking
        error = nil
        do {
            let stored = try await source.read()
            let id = try DatabaseSession.kdfID(of: stored.data)
            let reason = String(localized: "unlock “\(displayName)”")
            let key = try await store.key(for: id, reason: reason)
            guard gen == generation else { return }
            guard let key else {
                // Touch ID cancelled, or the key is gone since it was offered
                // (expired, or ended in Settings): then say so.
                phase = .locked
                await checkQuickUnlock()
                if gen == generation, !canQuickUnlock { self.error = Self.touchIDEnded }
                return
            }
            let session: DatabaseSession
            do {
                session = try await DatabaseSession.open(stored.data, transformedKey: key)
            } catch EngineError.invalidKey {
                // Not the key for this file after all: don't offer it again.
                await store.remove(kdfID: id)
                guard gen == generation else { return }
                phase = .locked
                canQuickUnlock = false
                self.error = Self.touchIDEnded
                return
            }
            let snapshot = try await session.snapshot()
            guard gen == generation else { return }
            self.session = session
            self.baseVersion = stored.version
            self.snapshot = snapshot
            quickUnlockKDFID = id
            didUnlock()
            await copyForAutoFill(stored.data)
        } catch {
            guard gen == generation else { return }
            phase = .locked
            canQuickUnlock = false
            self.error = error.localizedDescription
        }
    }

    private static var touchIDEnded: String {
        String(localized: "Touch ID can't unlock this database anymore. Enter its master password.")
    }

    #if DEBUG
    /// UI tests: unlocked as Touch ID does, read-only, with the transformed
    /// key of a session opened with the password (UITestHooks.readOnly).
    func unlockReadOnlyForUITests(password: String) async {
        guard phase == .locked,
              let stored = try? await source.read(),
              let full = try? await Self.open(stored.data, password: password, keyFile: nil),
              let key = try? await full.transformedKey(),
              let session = try? await DatabaseSession.open(stored.data, transformedKey: key.key),
              let snapshot = try? await session.snapshot(), phase == .locked else { return }
        self.session = session
        self.baseVersion = stored.version
        self.snapshot = snapshot
        didUnlock()
    }
    #endif

    /// Before an edit in a session unlocked with Touch ID: asks for the
    /// master key (`needsMasterKey`; the window shows a sheet) and returns
    /// whether the session can edit now. Returns false if the user cancels
    /// or the database locks meanwhile.
    func requestWritable() async -> Bool {
        guard phase == .unlocked, session != nil else { return false }
        guard isReadOnly else { return true }
        let gen = generation
        masterKeyError = nil
        needsMasterKey = true
        let entered = await withCheckedContinuation { masterKeyWaiters.append($0) }
        return entered && gen == generation && !isReadOnly
    }

    /// Not while the master key is checked: that check would then finish for
    /// a request that was cancelled, or for the next one.
    func cancelMasterKey() {
        guard !isEnteringMasterKey else { return }
        finishMasterKeyRequest(false)
    }

    private func finishMasterKeyRequest(_ entered: Bool) {
        needsMasterKey = false
        masterKeyError = nil
        let waiters = masterKeyWaiters
        masterKeyWaiters = []
        for waiter in waiters { waiter.resume(returning: entered) }
    }

    /// The master key, asked for by `requestWritable`: opens the stored file
    /// with it and continues with a session that can edit, from the version
    /// stored now (nothing is unsaved in a read-only session). A wrong key
    /// sets `masterKeyError`, to try again.
    func enterMasterKey(password: String?, keyFileURL: URL?) async {
        guard needsMasterKey, isReadOnly, !isEnteringMasterKey else { return }
        let gen = generation
        isEnteringMasterKey = true
        masterKeyError = nil
        defer {
            if gen == generation {
                isEnteringMasterKey = false
                // A change reported meanwhile: the session that can edit checks.
                if recheckPending { Task { await reloadIfChanged() } }
            }
        }
        do {
            // One already loading goes first (it may lock the window).
            if let reloadTask { await reloadTask.value }
            guard gen == generation else { return }
            let keyFile = try keyFileURL.map(Self.readKeyFile)
            let stored = try await source.read()
            let session = try await Self.open(stored.data, password: password, keyFile: keyFile?.data)
            let snapshot = try await session.snapshot()
            guard gen == generation else { return }
            guard snapshot.rootGroup == self.snapshot?.rootGroup else {
                lockForChange(String(localized: "The file now holds a different database. Unlock to open it."))
                return
            }
            self.session = session
            self.baseVersion = stored.version
            self.snapshot = snapshot
            masterKeyEntered = quickUnlock?.masterKeyEntered()
            remember(keyFileBookmark: keyFile?.bookmark)
            if snapshot.database.modified { changeCount += 1 } // repaired on opening, as in unlock
            finishMasterKeyRequest(true)
            await keepTransformedKey(of: session, generation: gen)
            if hasUnsavedChanges, gen == generation { await save() }
        } catch {
            guard gen == generation else { return }
            masterKeyError = error.localizedDescription
        }
    }

    /// Keeps the session's transformed key for Touch ID, if that is on and
    /// the master key was entered recently enough: after unlocking with the
    /// master key, after each save and after loading another app's version.
    /// The key for the version before is removed: no file has that salt
    /// anymore.
    private func keepTransformedKey(of session: DatabaseSession, generation gen: Int) async {
        guard !session.isReadOnly, let quickUnlock, let store = quickUnlock.store,
              let entered = masterKeyEntered, let expiry = quickUnlock.expiry(for: entered),
              let key = try? await session.transformedKey(), gen == generation else { return }
        let previous = quickUnlockKDFID
        quickUnlockKDFID = key.kdfID
        if let previous, previous != key.kdfID { await store.remove(kdfID: previous) }
        do {
            guard quickUnlock.isCurrent(entered) else { return }
            try await store.store(key, expiresAt: expiry)
            // Ended meanwhile (⌘L, Settings): its removal may have come first.
            if !quickUnlock.isCurrent(entered) { await store.remove(kdfID: key.kdfID) }
        } catch {
            let error = error as NSError
            Self.log.error("Couldn't keep the key for Touch ID: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
        }
    }

    // MARK: - Keys

    /// KeePass distinguishes "no password" from "empty password". The unlock
    /// UI has one field: with a key file and an empty field, try key-file-only
    /// first (the common case), then key file plus empty password.
    private static func open(_ data: Data, password: String?, keyFile: Data?) async throws -> DatabaseSession {
        if let keyFile, password?.isEmpty ?? true {
            do {
                return try await DatabaseSession.open(data, key: CompositeKey(password: nil, keyFile: keyFile))
            } catch EngineError.invalidKey {
                return try await DatabaseSession.open(data, key: CompositeKey(password: "", keyFile: keyFile))
            }
        }
        return try await DatabaseSession.open(data, key: CompositeKey(password: password ?? "", keyFile: keyFile))
    }

    /// Reads a key file and makes a bookmark to preselect it next time. Both
    /// need the security scope, so they happen together.
    private static func readKeyFile(_ url: URL) throws -> (data: Data, bookmark: Data?) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let bookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        return (data, bookmark)
    }

    private func remember(keyFileBookmark: Data?) {
        guard var location else { return }
        location.keyFileBookmark = keyFileBookmark
        self.location = location
        RecentDatabases.shared.note(location)
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
