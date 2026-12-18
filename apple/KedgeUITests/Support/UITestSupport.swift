// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import Foundation
import KedgeCore
import XCTest

/// A throwaway database file in the test runner's temporary directory. The
/// unlock test opens it through the Open panel as a user would; the others
/// have the app open it directly (UITestHooks). The UI tests run the app
/// without the sandbox (see the CI step), so they don't cover sandbox access.
struct TestDatabase {
    static let password = "correct horse"

    let url: URL
    var key: CompositeKey { CompositeKey(password: Self.password) }

    /// A fresh database with a few root-level entries. AES-KDF with few rounds
    /// keeps unlocking fast; the KDF itself is covered by the engine tests.
    @MainActor
    static func make(entries: [(title: String, userName: String)]) async throws -> TestDatabase {
        try await make { session, root in
            for entry in entries {
                try await session.apply(.addEntry(group: root, changes: EntryChanges(fields: [
                    StandardField.title: FieldValue(entry.title),
                    StandardField.userName: FieldValue(entry.userName),
                    StandardField.password: FieldValue("pw-\(entry.title)", protected: true),
                ])))
            }
        }
    }

    /// A fresh database, filled by `fill` (given the session and the root group).
    @MainActor
    static func make(name: String = "UITest",
                     _ fill: (DatabaseSession, ItemID) async throws -> Void) async throws -> TestDatabase {
        let session = try await DatabaseSession.create(key: CompositeKey(password: password),
                                                       options: CreateOptions(name: name, kdf: .aes, aesRounds: 1000))
        try await fill(session, try await session.snapshot().rootGroup)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KedgeUITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).kdbx")
        try await session.save().write(to: url)
        return TestDatabase(url: url)
    }

    /// What is on disk right now, read with the engine.
    @MainActor
    func read() async throws -> Snapshot {
        let session = try await DatabaseSession.open(try Data(contentsOf: url), key: key)
        return try await session.snapshot()
    }

    /// Another client edits the file while Kedge has it open. Written in
    /// place, as a sync client might, or `replacing` it: written next to it
    /// and renamed over it, as KeePassXC saves.
    @MainActor
    func editElsewhere(replacing: Bool = false, _ edit: (DatabaseSession, ItemID) async throws -> Void) async throws {
        let session = try await DatabaseSession.open(try Data(contentsOf: url), key: key)
        try await edit(session, try await session.snapshot().rootGroup)
        try await session.save().write(to: url, options: replacing ? [.atomic] : [])
    }

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

extension Snapshot {
    func entries(titled title: String) -> [EntryRecord] { entries.filter { $0.title == title } }
}

/// Waits for a condition on the database file, which the app saves
/// asynchronously after each edit.
@MainActor
func eventually(timeout: TimeInterval = 15, _ description: String,
                _ condition: () async throws -> Bool,
                file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = Date().addingTimeInterval(timeout)
    var lastError: Error?
    while Date() < deadline {
        do {
            if try await condition() { return }
        } catch {
            lastError = error
        }
        try? await Task.sleep(for: .milliseconds(250))
    }
    XCTFail("Timed out waiting for: \(description)\(lastError.map { " (last error: \($0))" } ?? "")", file: file, line: line)
}

@MainActor
extension XCUIApplication {
    /// Any element by accessibility identifier, whatever its type.
    func element(_ identifier: String) -> XCUIElement {
        descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Text on screen, matched by label, value or title.
    func text(_ text: String) -> XCUIElement {
        staticTexts.matching(Self.showing(text)).firstMatch
    }

    /// An entry's row in the entry list (the detail pane shows the title too).
    func row(_ title: String) -> XCUIElement {
        element("entries").staticTexts.matching(Self.showing(title)).firstMatch
    }

    private static func showing(_ text: String) -> NSPredicate {
        NSPredicate(format: "label == %@ OR value == %@ OR title == %@", text, text, text)
    }

    static func kedge() -> XCUIApplication {
        let app = XCUIApplication()
        // Don't restore windows from earlier runs; keep the recents list
        // of the developer's own Kedge untouched, and ignore their generator
        // and lock settings.
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES", "-KedgeUITesting", "YES",
                                "-passwordGenerator", "", "-idleLock", "15min"]
        return app
    }

    /// Open a database through the Open panel, as a user does: ⌘⇧G, enter the
    /// path, confirm.
    func openDatabase(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        let open = element("launcher.open")
        XCTAssertTrue(open.appears(timeout: 10), "launcher window", file: file, line: line)
        open.click()
        choose(url, file: file, line: line)
        let unlock = element("unlock.password")
        XCTAssertTrue(unlock.appears(timeout: 10), "unlock view", file: file, line: line)
    }

    /// Picks a file in the Open panel that is coming up: ⌘⇧G, enter the
    /// path, confirm.
    func choose(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        let panel = dialogs.firstMatch
        XCTAssertTrue(panel.appears(timeout: 10), "open panel", file: file, line: line)
        typeKey("g", modifierFlags: [.command, .shift])
        // Go to Folder opens as a sheet; a paste before it is up is lost.
        // Not asserted: how the panel exposes it differs between macOS versions.
        _ = sheets.firstMatch.appears(timeout: 2)
        paste(url.path)
        typeKey(.return, modifierFlags: [])

        // Go to selects the file; then click the panel's Open, if it is still
        // up. Clicked, not Return: XCTest took 5 s to send a Return there,
        // a click takes under one.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        if panel.exists { panel.buttons["OKButton"].click() }
        XCTAssertTrue(panel.disappears(timeout: 5), "open panel closes", file: file, line: line)
    }

    func unlock(password: String = TestDatabase.password, file: StaticString = #filePath, line: UInt = #line) {
        let field = element("unlock.password")
        XCTAssertTrue(field.appears(timeout: 10), file: file, line: line)
        // Focusing a password field opens macOS's password AutoFill popup
        // (Passwords and any installed provider). It takes keystrokes, and a
        // key or Return there picks a provider, whose UI then takes over.
        // Dismiss it before pasting and again before Return.
        field.click()
        dismissAutoFill()
        // The field keeps a rejected password; replace it.
        field.replaceText(password, click: false)
        dismissAutoFill()
        typeKey(.return, modifierFlags: [])
    }

    /// Closes the password AutoFill popup if it is (or is about to be) up.
    /// Escape does nothing else in the unlock view.
    func dismissAutoFill() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.7))
        typeKey(.escape, modifierFlags: [])
    }

    /// Fill and commit the entry editor sheet. Only the given fields are set.
    func fillEditor(title: String? = nil, userName: String? = nil, password: String? = nil,
                    file: StaticString = #filePath, line: UInt = #line) {
        let titleField = element("editor.title")
        let commit = element("editor.commit")
        XCTAssertTrue(commit.appears(timeout: 10), "entry editor", file: file, line: line)
        // The editor loads the entry asynchronously and replaces the form when
        // done; Add/Save is enabled from then on. Typing earlier could be lost.
        let deadline = Date().addingTimeInterval(10)
        while !commit.isEnabled, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertTrue(commit.isEnabled, "editor loaded", file: file, line: line)
        // Reveal the password first: a plain text field gets no password
        // AutoFill popup (see unlock), and Escape would cancel the sheet.
        if password != nil { element("editor.showPassword").click() }
        for (identifier, value) in [("editor.title", title), ("editor.userName", userName), ("editor.password", password)] {
            guard let value else { continue }
            element(identifier).replaceText(value)
        }
        commit.click()
        XCTAssertTrue(titleField.disappears(timeout: 10), "editor closes", file: file, line: line)
    }
}

@MainActor
extension XCUIElement {
    /// A text element's text: SwiftUI puts it in the label or the value.
    var shownText: String { "\(label) \((value as? String) ?? "")" }

    /// Whether the element exists within `timeout`. Use this, not
    /// `waitForExistence`: when the element isn't there at once, XCTest's
    /// wait checks again only after about a second, so a sheet that is up
    /// in 50 ms costs a second. This checks every 0.1 s.
    func appears(timeout: TimeInterval) -> Bool { poll(timeout) { $0.exists } }

    /// Whether the element is gone within `timeout`; `waitForNonExistence`
    /// waits as `waitForExistence` does (see `appears`).
    func disappears(timeout: TimeInterval) -> Bool { poll(timeout) { !$0.exists } }

    private func poll(_ timeout: TimeInterval, until condition: (XCUIElement) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if condition(self) { return true }
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    /// Replaces a text field's contents: clears it with Delete and Forward
    /// Delete, then pastes. Pasting is one event: typed text raced the Go to
    /// Folder autocompletion (letters went missing) and the password AutoFill
    /// popup.
    func replaceText(_ text: String, click shouldClick: Bool = true) {
        if shouldClick { click() }
        let current = (value as? String) ?? ""
        let length = current == placeholderValue ? 0 : current.count
        for _ in 0..<length {
            typeKey(.delete, modifierFlags: [])
            typeKey(.forwardDelete, modifierFlags: [])
        }
        paste(text)
    }

    /// Pastes text into the focused element through the general pasteboard,
    /// restoring the pasteboard's previous text afterwards.
    func paste(_ text: String) {
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        typeKey("v", modifierFlags: .command)
        // Give the paste time to read the pasteboard before restoring it.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        pasteboard.clearContents()
        if let saved { pasteboard.setString(saved, forType: .string) }
    }
}
