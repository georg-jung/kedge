// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import XCTest

/// End-to-end flows through the real app: Open panel, unlock, browse,
/// edit, and what ends up in the file, checked with the engine. Only the
/// unlock test opens and unlocks the way a user does; the others start in
/// the unlocked browser (UITestHooks in the app).
///
/// These drive the mouse and keyboard of the Mac they run on (own scheme,
/// `KedgeUITests`, so ⌘U doesn't start them). CI runs them on a fresh
/// GitHub-hosted macOS VM.
@MainActor
final class KedgeUITests: XCTestCase {
    private func launch(with database: TestDatabase) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.kedge()
        app.launch()
        addTeardownBlock { database.remove() }
        return app
    }

    /// Launches with the database already open and unlocked.
    private func launchUnlocked(_ database: TestDatabase, file: StaticString = #filePath, line: UInt = #line) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.kedge()
        app.launchArguments += ["-KedgeUITestOpen", database.url.path]
        app.launchEnvironment["KEDGE_UITEST_PASSWORD"] = TestDatabase.password
        app.launch()
        addTeardownBlock { database.remove() }
        XCTAssertTrue(app.element("entries").waitForExistence(timeout: 20), "unlocked browser", file: file, line: line)
        return app
    }

    func testWrongPasswordIsRejectedThenTheRightOneUnlocks() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launch(with: db)
        defer { app.terminate() }

        app.openDatabase(db.url)
        // No error yet, so the one below comes from the wrong password.
        XCTAssertFalse(app.element("unlock.error").exists)
        app.unlock(password: "wrong")
        XCTAssertTrue(app.element("unlock.error").waitForExistence(timeout: 15))
        XCTAssertFalse(app.element("entries").exists, "still locked")

        app.unlock()
        XCTAssertTrue(app.element("entries").waitForExistence(timeout: 15))
        XCTAssertTrue(app.text("GitHub").waitForExistence(timeout: 5))
    }

    func testSearchFiltersAndCanBeCleared() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat"), ("Mail", "me"), ("Bank", "me")])
        let app = launchUnlocked(db)
        defer { app.terminate() }

        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.replaceText("git")

        let summary = app.element("search.summary")
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.shownText.contains("1 result"), "summary: \(summary.debugDescription)")
        XCTAssertTrue(app.text("GitHub").exists)
        XCTAssertTrue(app.text("Mail").waitForNonExistence(timeout: 5))

        app.element("search.clear").click()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.text("Mail").waitForExistence(timeout: 5))
        XCTAssertTrue(app.text("Bank").exists)
    }

    func testAddEditAndDeleteAreSavedToTheFile() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }

        // Cancel closes the editor and leaves the window usable (this once hung).
        app.typeKey("n", modifierFlags: .command)
        let cancel = app.element("editor.cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), "editor closes on Cancel")

        // Add
        app.typeKey("n", modifierFlags: .command)
        app.fillEditor(title: "Bank", userName: "me", password: "s3cret")
        XCTAssertTrue(app.text("Bank").waitForExistence(timeout: 5))
        await eventually("new entry saved") {
            try await db.read().entries(titled: "Bank").first?.userName == "me"
        }

        // Edit: the new entry is selected after adding.
        app.typeKey("e", modifierFlags: .command)
        app.fillEditor(userName: "someone")
        await eventually("edit saved") {
            try await db.read().entries(titled: "Bank").first?.userName == "someone"
        }

        // Delete: first into the recycle bin...
        app.row("Bank").click()
        app.typeKey(.delete, modifierFlags: [])
        await eventually("entry moved to the recycle bin") {
            let snapshot = try await db.read()
            guard let bin = snapshot.database.recycleBinGroup else { return false }
            return snapshot.entries(titled: "Bank").first?.group == bin
        }

        // ...then permanently, from the recycle bin, after confirming.
        let bin = app.element("sidebar").staticTexts.matching(NSPredicate(format: "label == 'Recycle Bin' OR value == 'Recycle Bin'")).firstMatch
        XCTAssertTrue(bin.waitForExistence(timeout: 5))
        bin.click()
        XCTAssertTrue(app.row("Bank").waitForExistence(timeout: 5))
        app.row("Bank").click()
        app.typeKey(.delete, modifierFlags: [])
        // The dialog's button, looked up in windows and dialogs only: on Macs
        // with a Touch Bar (GitHub's macOS VMs emulate one) it is mirrored
        // there, and that copy can't be clicked.
        let inWindow = app.windows.buttons.matching(identifier: "Delete").firstMatch
        let inDialog = app.dialogs.buttons.matching(identifier: "Delete").firstMatch
        let deadline = Date().addingTimeInterval(5)
        while !inWindow.exists, !inDialog.exists, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        let confirm = inWindow.exists ? inWindow : inDialog
        XCTAssertTrue(confirm.exists, "Delete button in the confirmation dialog")
        confirm.click()
        await eventually("entry deleted permanently") {
            try await db.read().entries(titled: "Bank").isEmpty
        }
        let remaining = try await db.read()
        XCTAssertEqual(remaining.entries.map(\.title), ["GitHub"])
    }

    func testAChangeMadeElsewhereIsMergedOnSave() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }

        try await db.editElsewhere { session, root in
            try await session.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("From Elsewhere")])))
        }

        app.typeKey("n", modifierFlags: .command)
        app.fillEditor(title: "From Kedge")

        await eventually("both edits in the file") {
            let snapshot = try await db.read()
            return !snapshot.entries(titled: "From Elsewhere").isEmpty && !snapshot.entries(titled: "From Kedge").isEmpty
        }
        XCTAssertTrue(app.text("From Elsewhere").waitForExistence(timeout: 5), "merged entry shown")
        XCTAssertFalse(app.element("banner.message").exists)
    }

    func testADeletedFilePausesSavingAndOffersACopy() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }

        try FileManager.default.removeItem(at: db.url)
        app.typeKey("n", modifierFlags: .command)
        app.fillEditor(title: "Unsaved")

        // The banner is also shown for other failures; this must be the paused state.
        let banner = app.element("banner.message")
        XCTAssertTrue(banner.waitForExistence(timeout: 15))
        XCTAssertTrue(banner.shownText.contains("moved or deleted"), "banner: \(banner.debugDescription)")
        XCTAssertTrue(app.element("banner.saveCopy").exists)
        XCTAssertTrue(app.element("banner.discard").exists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.url.path), "nothing was written back blindly")
    }
}
