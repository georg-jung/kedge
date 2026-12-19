// SPDX-License-Identifier: GPL-2.0-or-later
//
// Layout of the main views, rendered off screen in a real AppKit window
// (and, while at it, when the entry table is made anew).
// The checks are relational (a form fits without scrolling, a button bar
// doesn't cover the form, controls are inside the window and apart), never
// pixel sizes. New popovers, sheets and utility windows get a check here.
import AppKit
import KedgeCore
import SwiftUI
import Testing
@testable import Kedge

/// Collects where the tagged views (`layoutTag`) of the content are, in the
/// content's coordinates.
@MainActor
private final class TaggedFrames {
    var frames: [String: CGRect] = [:]
}

private struct Measured<Content: View>: View {
    let content: Content
    let tagged: TaggedFrames

    var body: some View {
        // Filling the host, so that the content's coordinates are the host's
        // even when the host is larger than the content (it centers it).
        content.frame(maxWidth: .infinity, maxHeight: .infinity).overlayPreferenceValue(LayoutTags.self) { anchors in
            GeometryReader { proxy in
                Color.clear.onChange(of: anchors.mapValues { proxy[$0] }, initial: true) { _, frames in
                    tagged.frames = frames
                }
            }
        }
    }
}

/// A SwiftUI view in a borderless window off screen, so that AppKit lays it
/// out for real. Frames are in window coordinates (origin bottom left).
@MainActor
private final class HostedView {
    let window: NSWindow
    let host: NSView
    private let controller: NSViewController
    private let tagged: TaggedFrames
    /// Runs on `close()`.
    var onClose: () -> Void = {}

    enum Size {
        /// Its own width, and as short as it lets itself be made: what a
        /// window that resizes with its content, or a popover, can shrink to.
        case minimumHeight
        case fixed(CGSize)
    }

    init(_ content: some View, size: Size) async {
        let tagged = TaggedFrames()
        self.tagged = tagged
        let controller = NSHostingController(rootView: Measured(content: content, tagged: tagged))
        self.controller = controller
        host = controller.view
        window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 200, height: 200),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // Ordered in, but off every screen: the view appears (onAppear,
        // task) without being seen.
        window.orderFrontRegardless()
        await settle()
        switch size {
        case .minimumHeight: window.setContentSize(controller.sizeThatFits(in: CGSize(width: host.fittingSize.width, height: 0)))
        case .fixed(let size): window.setContentSize(size)
        }
        await settle()
    }

    /// Lets SwiftUI apply state changes and AppKit lay out.
    func settle() async {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
        host.layoutSubtreeIfNeeded()
    }

    /// Waits up to 10 s for a condition, settling in between.
    func wait(until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            await settle()
        }
        return condition()
    }

    func close() {
        window.close()
        onClose()
    }

    var bounds: CGRect { host.convert(host.bounds, to: nil) }

    func frame(of view: NSView) -> CGRect { view.convert(view.bounds, to: nil) }

    /// A view tagged with `layoutTag(name)`.
    func frame(of name: String) -> CGRect? {
        guard let frame = tagged.frames[name] else { return nil }
        // SwiftUI's origin is top left.
        return CGRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Every view of a type under the host, in hierarchy order.
    func views<T: NSView>(_ type: T.Type) -> [T] {
        var found: [T] = []
        func visit(_ view: NSView) {
            if let match = view as? T { found.append(match) }
            view.subviews.forEach(visit)
        }
        visit(host)
        return found
    }

    /// Scroll views that aren't inside another one (a form's own, not a
    /// text editor's in it).
    var outerScrollViews: [NSScrollView] {
        views(NSScrollView.self).filter { scrollView in
            var parent = scrollView.superview
            while let view = parent, view !== host {
                if view is NSScrollView { return false }
                parent = view.superview
            }
            return true
        }
    }

    /// How much taller a scroll view's content is than what it shows; at
    /// most zero if it fits without scrolling. Infinite without content.
    func overflow(of scrollView: NSScrollView) -> CGFloat {
        guard let document = scrollView.documentView else { return .infinity }
        let clip = scrollView.contentView
        let visible = clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom
        return document.frame.height - visible
    }

    /// One line, for a failure message: the scroll views and tagged views.
    var dump: String {
        let scrollViews = outerScrollViews.map { "\(type(of: $0))@\(frame(of: $0)) overflow \(overflow(of: $0))" }
        let tags = tagged.frames.keys.sorted().map { "\($0)@\(frame(of: $0)!)" }
        return "bounds \(bounds); scroll views: \(scrollViews.joined(separator: ", ")); tagged: \(tags.joined(separator: ", "))"
    }
}

/// Rectangles overlap by more than a rounding error.
private func overlap(_ a: CGRect, _ b: CGRect) -> Bool {
    a.insetBy(dx: 1, dy: 1).intersects(b.insetBy(dx: 1, dy: 1))
}

/// Inside, give or take a rounding error.
private func inside(_ inner: CGRect, _ outer: CGRect) -> Bool {
    outer.insetBy(dx: -1, dy: -1).contains(inner)
}

private let password = "correct horse"
private let fastKdf = CreateOptions(name: "Layout", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct LayoutTests {
    // MARK: Password generator

    /// Hosts the generator at its smallest height, with its options in a
    /// settings store of its own: the app's settings are neither read nor
    /// written. The store is removed on close.
    private func generator(popover: Bool, _ options: PasswordGenerator) async throws -> HostedView {
        let name = "KedgeLayoutTests-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        store.set(try JSONEncoder().encode(options), forKey: "passwordGenerator")
        let view = PasswordGeneratorView(onUse: popover ? { _ in } : nil).defaultAppStorage(store)
        let hosted = await HostedView(view, size: .minimumHeight)
        hosted.onClose = { store.removePersistentDomain(forName: name) }
        return hosted
    }

    /// The form's scroll view (grouped forms are one), and that it fits.
    private func expectFormFits(_ hosted: HostedView, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let scrollViews = hosted.outerScrollViews
        #expect(!scrollViews.isEmpty, "\(what): no scroll view for the form. \(hosted.dump)", sourceLocation: sourceLocation)
        for scrollView in scrollViews {
            #expect(hosted.overflow(of: scrollView) <= 2,
                    "\(what): the form scrolls by \(hosted.overflow(of: scrollView)) pt. \(hosted.dump)",
                    sourceLocation: sourceLocation)
            #expect(inside(hosted.frame(of: scrollView), hosted.bounds), "\(what): form outside the view. \(hosted.dump)",
                    sourceLocation: sourceLocation)
        }
    }

    /// Every control found, with a non-empty frame inside the view, and no
    /// two overlapping.
    private func expectApart(_ keys: [String], in hosted: HostedView, sourceLocation: SourceLocation = #_sourceLocation) {
        var frames: [(String, CGRect)] = []
        for key in keys {
            guard let frame = hosted.frame(of: key) else {
                Issue.record("\(key) not found. \(hosted.dump)", sourceLocation: sourceLocation)
                continue
            }
            #expect(frame.width > 0 && frame.height > 0, "\(key): \(frame)", sourceLocation: sourceLocation)
            #expect(inside(frame, hosted.bounds), "\(key) \(frame) outside \(hosted.bounds)", sourceLocation: sourceLocation)
            frames.append((key, frame))
        }
        for (i, a) in frames.enumerated() {
            for b in frames[(i + 1)...] {
                #expect(!overlap(a.1, b.1), "\(a.0) \(a.1) overlaps \(b.0) \(b.1)", sourceLocation: sourceLocation)
            }
        }
    }

    /// The buttons are apart and inside the view, below its form, not over it.
    private func expectBelowTheForm(_ keys: [String], in hosted: HostedView,
                                    sourceLocation: SourceLocation = #_sourceLocation) throws {
        let form = try #require(hosted.outerScrollViews.first, "no form. \(hosted.dump)", sourceLocation: sourceLocation)
        let formFrame = hosted.frame(of: form)
        #expect(inside(formFrame, hosted.bounds), "form \(formFrame) outside \(hosted.bounds)", sourceLocation: sourceLocation)
        expectApart(keys, in: hosted, sourceLocation: sourceLocation)
        for key in keys {
            guard let button = hosted.frame(of: key) else { continue } // recorded by expectApart
            #expect(button.maxY <= formFrame.minY + 1, "\(key) \(button) isn't below the form \(formFrame)",
                    sourceLocation: sourceLocation)
        }
    }

    /// The window resizes with its content and the popover takes its size:
    /// even at its smallest, the form shows all its rows, the special
    /// characters' too, and the popover's Use Password is below the form.
    @Test(arguments: [false, true])
    func generatorFitsItsRowsAtItsSmallest(popover: Bool) async throws {
        var without = PasswordGenerator()
        without.special = false
        let plain = try await generator(popover: popover, without)
        defer { plain.close() }
        let special = try await generator(popover: popover, PasswordGenerator())
        defer { special.close() }

        #expect(special.bounds.height > plain.bounds.height,
                "with special characters: \(special.bounds), without: \(plain.bounds)")
        expectFormFits(plain, "without special characters")
        expectFormFits(special, "with special characters")
        if popover { try expectBelowTheForm(["generator.use"], in: special) }
    }

    // MARK: Entry editor

    private func unlockedDocument() async throws -> DatabaseDocument {
        let data = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf).save()
        let document = DatabaseDocument(source: MemorySource(data), name: "Layout")
        await document.unlock(password: password, keyFileURL: nil)
        try #require(document.phase == .unlocked)
        return document
    }

    private func editRequest(in document: DatabaseDocument) async throws -> EditorRequest {
        let root = try #require(document.snapshot?.rootGroup)
        let result = try #require(await document.apply(.addEntry(group: root, changes: EntryChanges(fields: [
            StandardField.title: FieldValue("GitHub"),
            StandardField.userName: FieldValue("octocat"),
            StandardField.password: FieldValue("s3cret", protected: true),
            "Recovery": FieldValue("4f2a-9c1e", protected: true),
        ]))))
        let entry = try #require(document.snapshot?.entries.first { $0.uuid == result.created })
        return .edit(entry)
    }

    @Test(arguments: [false, true])
    func editorButtonBarStaysInTheWindowBelowTheForm(editing: Bool) async throws {
        let document: DatabaseDocument
        let request: EditorRequest
        if editing {
            document = try await unlockedDocument()
            request = try await editRequest(in: document)
        } else {
            // A new entry's form reads nothing from the database.
            document = DatabaseDocument(source: MemorySource(nil), name: "Layout")
            request = .new(group: "root")
        }
        // Its minimum size, the smallest the sheet gets.
        let index = document.snapshot.map(SnapshotIndex.init) ?? SnapshotIndex()
        let hosted = await HostedView(EntryEditorView(document: document, request: request, index: index) { _ in },
                                      size: .fixed(CGSize(width: 480, height: 520)))
        defer { hosted.close() }
        // Loaded (the entry's secrets are fetched first): the form is enabled.
        let loaded = await hosted.wait {
            hosted.views(NSTextField.self).contains { $0.isEditable && $0.isEnabled }
        }
        #expect(loaded, "editor loaded. \(hosted.dump)")
        try expectBelowTheForm(["editor.cancel", "editor.commit"], in: hosted)
    }

    // MARK: Icon popover

    /// With the standard icons alone, with a few custom ones, and with more
    /// than fit (the grid scrolls): the popover's buttons are inside and
    /// apart, below the grid.
    @Test(arguments: [0, 3, 100])
    func iconPickerButtonsAreInsideAndApart(icons: Int) async throws {
        let png = try #require(CustomIconImage.icon(from: redImage(width: 16, height: 16))?.png)
        var builder = SnapshotBuilder()
        for i in 0..<icons { _ = builder.addCustomIcon("icon \(i)", png: png) }
        let index = SnapshotIndex(try builder.build())
        #expect(index.customIconOrder.count == icons)
        let view = IconPicker(icon: .constant(.standard(0)), index: index) {}
        let hosted = await HostedView(view, size: .minimumHeight)
        defer { hosted.close() }

        let buttons = ["icon.choose", "icon.paste"]
        expectApart(buttons + ["icon.grid"], in: hosted)
        if let grid = hosted.frame(of: "icon.grid") {
            for key in buttons {
                guard let button = hosted.frame(of: key) else { continue } // recorded by expectApart
                #expect(button.maxY <= grid.minY + 1, "\(key) \(button) isn't below the grid \(grid)")
            }
        }
    }

    // MARK: Attachment preview

    /// Text longer than the popover scrolls, and its Copy bar is below it, not over it.
    @Test func textPreviewCopyBarIsBelowTheText() async throws {
        let text = (1...200).map { "line \($0)" }.joined(separator: "\n")
        // The popover's size in the entry detail.
        let hosted = await HostedView(InlinePreviewView(preview: .text(text)), size: .fixed(CGSize(width: 560, height: 440)))
        defer { hosted.close() }
        let scrollView = try #require(hosted.outerScrollViews.first, "no scroll view. \(hosted.dump)")
        #expect(hosted.overflow(of: scrollView) > 0, "the text doesn't scroll. \(hosted.dump)")
        try expectBelowTheForm(["preview.copy"], in: hosted)
    }

    // MARK: Entry table

    /// A new list (here: another sort order) gets a new table: updating a
    /// large table row by row can block the window for seconds. A change
    /// to the database keeps the table, and with it the scroll position.
    @Test func entryTableIsNewForANewListOnly() async throws {
        let document = try await unlockedDocument()
        let root = try #require(document.snapshot?.rootGroup)
        func add(_ title: String, _ userName: String) async throws {
            _ = try #require(await document.apply(.addEntry(group: root, changes: EntryChanges(fields: [
                StandardField.title: FieldValue(title), StandardField.userName: FieldValue(userName),
            ]))))
        }
        try await add("GitHub", "octocat")
        try await add("Mail", "alice")
        let hosted = await HostedView(BrowserView(document: document), size: .fixed(CGSize(width: 1100, height: 700)))
        defer { hosted.close() }
        // The sidebar is a one-column table too.
        func entryTable() -> NSTableView? { hosted.views(NSTableView.self).first { $0.tableColumns.count > 1 } }
        #expect(await hosted.wait { entryTable()?.numberOfRows == 2 }, "entries listed. \(hosted.dump)")
        let table = try #require(entryTable())

        try await add("Bank", "bob")
        #expect(await hosted.wait { entryTable()?.numberOfRows == 3 }, "new entry listed")
        #expect(entryTable() === table, "a change to the database made a new table")

        let byUserName = try #require(table.tableColumns.compactMap(\.sortDescriptorPrototype)
            .first { $0 != table.sortDescriptors.first })
        table.sortDescriptors = [byUserName]
        #expect(await hosted.wait { entryTable().map { $0 !== table } ?? false }, "re-sorting kept the table")
        #expect(entryTable()?.numberOfRows == 3)
    }

    // MARK: Unlock

    @Test(arguments: [false, true])
    func unlockControlsAreInsideAndApart(withError: Bool) async throws {
        let document = DatabaseDocument(source: MemorySource(nil), name: "Layout") // locked, never read
        var keys = ["unlock.password", "unlock.keyFile", "unlock.unlock"]
        if withError {
            document.error = "The master password or key file is wrong, or the file isn't a KeePass database. Check both and try again."
            keys.append("unlock.error")
        }
        // A database window made small (its default is 1100×700).
        let hosted = await HostedView(UnlockView(document: document), size: .fixed(CGSize(width: 480, height: 480)))
        defer { hosted.close() }
        expectApart(keys, in: hosted)
    }

    /// With Touch ID offered, next to Unlock, and an error.
    @Test func unlockWithTouchIDIsInsideAndApart() async throws {
        let data = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf).save()
        let store = MemoryQuickUnlockStore()
        await store.put(try DatabaseSession.kdfID(of: data), key: [UInt8](repeating: 0, count: 32), expiresAt: .distantFuture)
        let document = DatabaseDocument(source: MemorySource(data), name: "Layout")
        document.quickUnlock = QuickUnlock(store: store, timeout: { .oneDay })
        document.error = "Touch ID can't unlock this database anymore. Enter its master password."
        let hosted = await HostedView(UnlockView(document: document), size: .fixed(CGSize(width: 480, height: 480)))
        defer { hosted.close() }
        #expect(await hosted.wait { hosted.frame(of: "unlock.touchID") != nil }, "Touch ID not offered. \(hosted.dump)")
        expectApart(["unlock.password", "unlock.keyFile", "unlock.error", "unlock.touchID", "unlock.unlock"], in: hosted)
    }

    /// The sheet that asks for the master key before an edit, with an error.
    @Test func masterKeySheetControlsAreInsideAndApart() async throws {
        let document = DatabaseDocument(source: MemorySource(nil), name: "A Database With A Rather Long Name")
        document.masterKeyError = "The password or key file is incorrect."
        let hosted = await HostedView(MasterKeySheet(document: document), size: .minimumHeight)
        defer { hosted.close() }
        expectApart(["masterKey.message", "masterKey.password", "masterKey.keyFile", "masterKey.error",
                     "masterKey.cancel", "masterKey.unlock"], in: hosted)
    }

    // MARK: Settings

    /// The rows show without scrolling, the explanation under its control.
    @Test func settingsFitWithoutScrolling() async throws {
        let name = "KedgeLayoutTests-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        for quickUnlock in [QuickUnlock(store: MemoryQuickUnlockStore(), timeout: { .off }),
                            QuickUnlock(store: MemoryQuickUnlockStore(), timeout: { .off }, hasBiometry: { false }),
                            QuickUnlock(store: nil, timeout: { .off })] {
            let hosted = await HostedView(SettingsView(quickUnlock: quickUnlock).defaultAppStorage(store), size: .minimumHeight)
            defer { hosted.close() }
            let what = quickUnlock.isSupported ? "settings" : "settings without Touch ID"
            expectFormFits(hosted, what)
            expectApart(["settings.idleLock", "settings.idleLockNote", "settings.quickUnlock", "settings.quickUnlockNote"], in: hosted)
        }
    }

    /// Another choice ends the keys kept so far.
    @Test func aChangedTouchIDChoiceForgetsTheKeys() async throws {
        let name = "KedgeLayoutTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = MemoryQuickUnlockStore()
        await store.put(Data([1]), key: [1], expiresAt: .distantFuture)
        let quickUnlock = QuickUnlock(store: store, timeout: { QuickUnlockTimeout.stored(in: defaults) })
        let hosted = await HostedView(SettingsView(quickUnlock: quickUnlock).defaultAppStorage(defaults), size: .minimumHeight)
        defer { hosted.close() }
        defaults.set(QuickUnlockTimeout.oneHour.rawValue, forKey: QuickUnlockTimeout.defaultsKey)
        var forgotten = false
        for _ in 0..<200 where !forgotten {
            forgotten = await store.items.isEmpty
            if !forgotten { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(forgotten)
    }

    /// Another choice applies at once, not when the timer set for the old
    /// one fires.
    @Test func aChangedIdleTimeAppliesAtOnce() async throws {
        let name = "KedgeLayoutTests-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let document = try await unlockedDocument()
        let lock = IdleLock(timeout: { IdleTimeout.stored(in: store).duration }, documents: { [document] })
        lock.databaseUnlocked()
        let before = try #require(lock.timerDelay)
        #expect(before > .seconds(14 * 60))
        let hosted = await HostedView(SettingsView(idleLock: lock).defaultAppStorage(store), size: .minimumHeight)
        defer { hosted.close() }
        store.set(IdleTimeout.fiveMinutes.rawValue, forKey: IdleTimeout.defaultsKey)
        #expect(await hosted.wait { lock.timerDelay.map { $0 <= .seconds(5 * 60) } ?? false })
        document.lock()
    }
}
