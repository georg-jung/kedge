// SPDX-License-Identifier: GPL-2.0-or-later
//
// Layout of the main views, rendered off screen in a real AppKit window.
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
        content.overlayPreferenceValue(LayoutTags.self) { anchors in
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
final class HostedView {
    let window: NSWindow
    let host: NSView
    private let controller: NSViewController
    private let tagged: TaggedFrames

    enum Size {
        /// What it asks for (NSView.fittingSize).
        case fitting
        /// Its own width, and as short as it lets itself be made: what a
        /// window that resizes with its content, or a popover, can shrink to.
        case minimumHeight
        case fixed(CGSize)
    }

    init(_ content: some View, size: Size = .fitting) async {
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
        case .fitting: resize(to: host.fittingSize)
        case .minimumHeight: resize(to: controller.sizeThatFits(in: CGSize(width: host.fittingSize.width, height: 0)))
        case .fixed(let size): resize(to: size)
        }
        await settle()
    }

    func resize(to size: CGSize) {
        window.setContentSize(size)
        host.frame = CGRect(origin: .zero, size: size)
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

    /// Waits for a condition, settling in between.
    func wait(timeout: Duration = .seconds(10), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            await settle()
        }
        return condition()
    }

    func close() { window.close() }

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
    /// most zero if it fits without scrolling.
    func overflow(of scrollView: NSScrollView) -> CGFloat {
        guard let document = scrollView.documentView else { return 0 }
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

/// A settings store of its own, so the generator's options don't come from
/// (or go to) the app's settings. Removed by `remove()`.
private struct GeneratorSettings {
    let name: String
    let store: UserDefaults

    init(_ generator: PasswordGenerator = PasswordGenerator()) {
        name = "KedgeLayoutTests-\(UUID().uuidString)"
        store = UserDefaults(suiteName: name)!
        store.set(try! JSONEncoder().encode(generator), forKey: "passwordGenerator")
    }

    func remove() { store.removePersistentDomain(forName: name) }
}

private let password = "correct horse"
private let fastKdf = CreateOptions(name: "Layout", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct LayoutTests {
    // MARK: Password generator

    /// Hosts the generator, with its options in a store of its own.
    private func generator(popover: Bool, _ options: PasswordGenerator = PasswordGenerator(),
                           size: HostedView.Size = .fitting) async -> (HostedView, GeneratorSettings) {
        let settings = GeneratorSettings(options)
        let view = PasswordGeneratorView(onUse: popover ? { _ in } : nil).defaultAppStorage(settings.store)
        return (await HostedView(view, size: size), settings)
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

    /// The window resizes with its content and the popover takes its size:
    /// even at its smallest, the form shows all its rows.
    @Test(arguments: [false, true])
    func generatorFitsItsRowsWithoutScrolling(popover: Bool) async throws {
        let (hosted, settings) = await generator(popover: popover, size: .minimumHeight)
        defer { hosted.close(); settings.remove() }
        expectFormFits(hosted, popover ? "popover" : "window")
    }

    @Test func generatorUseButtonIsBelowTheFormNotOverIt() async throws {
        let (hosted, settings) = await generator(popover: true)
        defer { hosted.close(); settings.remove() }
        let use = try #require(hosted.frame(of: "generator.use"), "Use Password not found. \(hosted.dump)")
        let form = try #require(hosted.outerScrollViews.first, "no form. \(hosted.dump)")
        let formFrame = hosted.frame(of: form)
        #expect(inside(use, hosted.bounds), "Use Password \(use) outside \(hosted.bounds)")
        #expect(!overlap(use, formFrame), "Use Password \(use) overlaps the form \(formFrame)")
        #expect(use.maxY <= formFrame.minY + 1, "Use Password \(use) isn't below the form \(formFrame)")
    }

    @Test(arguments: [false, true])
    func generatorGrowsForTheSpecialCharactersRow(popover: Bool) async throws {
        var without = PasswordGenerator()
        without.special = false
        let (plain, plainSettings) = await generator(popover: popover, without, size: .minimumHeight)
        defer { plain.close(); plainSettings.remove() }
        let (special, specialSettings) = await generator(popover: popover, size: .minimumHeight)
        defer { special.close(); specialSettings.remove() }

        #expect(special.bounds.height > plain.bounds.height,
                "with special characters: \(special.bounds), without: \(plain.bounds)")
        expectFormFits(plain, "without special characters")
        expectFormFits(special, "with special characters")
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
        let document = try await unlockedDocument()
        let root = try #require(document.snapshot?.rootGroup)
        let request: EditorRequest
        if editing { request = try await editRequest(in: document) } else { request = .new(group: root) }
        // Its minimum size, the smallest the sheet gets.
        let hosted = await HostedView(EntryEditorView(document: document, request: request) { _ in },
                                      size: .fixed(CGSize(width: 480, height: 520)))
        defer { hosted.close() }
        // Loaded (the entry's secrets are fetched first): the form is enabled.
        let loaded = await hosted.wait {
            hosted.views(NSTextField.self).contains { $0.isEditable && $0.isEnabled }
        }
        #expect(loaded, "editor loaded. \(hosted.dump)")

        let form = try #require(hosted.outerScrollViews.first, "no form. \(hosted.dump)")
        let formFrame = hosted.frame(of: form)
        #expect(inside(formFrame, hosted.bounds), "form \(formFrame) outside \(hosted.bounds)")
        for title in ["editor.cancel", "editor.commit"] {
            let button = try #require(hosted.frame(of: title), "\(title) not found. \(hosted.dump)")
            #expect(button.width > 0 && button.height > 0, "\(title): \(button)")
            #expect(inside(button, hosted.bounds), "\(title) \(button) outside \(hosted.bounds)")
            #expect(!overlap(button, formFrame), "\(title) \(button) overlaps the form \(formFrame)")
            #expect(button.maxY <= formFrame.minY + 1, "\(title) \(button) isn't below the form \(formFrame)")
        }
    }

    // MARK: Unlock, launcher, new database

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

    @Test(arguments: [false, true])
    func unlockControlsAreInsideAndApart(withError: Bool) async throws {
        let data = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf).save()
        let document = DatabaseDocument(source: MemorySource(data), name: "Layout")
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

    @Test func launcherControlsAreInsideAndApart() async throws {
        let hosted = await HostedView(LauncherView())
        defer { hosted.close() }
        #expect(hosted.bounds.width > 0 && hosted.bounds.height > 0)
        expectApart(["launcher.header", "launcher.recents", "launcher.new", "launcher.open"], in: hosted)
    }

    @Test func newDatabaseControlsAreInsideAndApart() async throws {
        let hosted = await HostedView(NewDatabaseView { _ in })
        defer { hosted.close() }
        #expect(hosted.bounds.width > 0 && hosted.bounds.height > 0)
        expectApart(["newDatabase.title", "newDatabase.form", "newDatabase.cancel", "newDatabase.create"], in: hosted)
    }
}
