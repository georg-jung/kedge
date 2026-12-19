// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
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
    private func launchUnlocked(_ database: TestDatabase, arguments: [String] = [], file: StaticString = #filePath, line: UInt = #line) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.kedge()
        app.launchArguments += ["-KedgeUITestOpen", database.url.path] + arguments
        app.launchEnvironment["KEDGE_UITEST_PASSWORD"] = TestDatabase.password
        app.launch()
        addTeardownBlock { database.remove() }
        XCTAssertTrue(app.element("entries").appears(timeout: 20), "unlocked browser", file: file, line: line)
        return app
    }

    /// Clicks a confirmation dialog's button. Looked up in the sheet only:
    /// on Macs with a Touch Bar (GitHub's macOS VMs emulate one) it is
    /// mirrored there, and that copy can't be clicked; and the window can
    /// have a button of the same label (the attachment's Remove).
    private func confirm(_ title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.windows.sheets.buttons.matching(identifier: title).firstMatch
        XCTAssertTrue(button.appears(timeout: 5), "\(title) button in the confirmation dialog", file: file, line: line)
        button.click()
    }

    func testWrongPasswordIsRejectedThenTheRightOneUnlocks() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launch(with: db)
        defer { app.terminate() }

        app.openDatabase(db.url)
        // No error yet, so the one below comes from the wrong password.
        XCTAssertFalse(app.element("unlock.error").exists)
        app.unlock(password: "wrong")
        XCTAssertTrue(app.element("unlock.error").appears(timeout: 15))
        XCTAssertFalse(app.element("entries").exists, "still locked")

        app.unlock()
        XCTAssertTrue(app.element("entries").appears(timeout: 15))
        XCTAssertTrue(app.text("GitHub").appears(timeout: 5))

        // Lock All locks it again.
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(app.element("unlock.password").appears(timeout: 10))
        XCTAssertFalse(app.element("entries").exists)
    }

    /// Left alone, the database locks by itself (the real timer and the
    /// Mac's real idle time; only the time to wait is shortened).
    func testLocksWhenNotUsed() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db, arguments: ["-KedgeUITestIdleTimeout", "15"])
        defer { app.terminate() }
        // XCTest's wait: polling faster gains nothing on a 15 s timer.
        XCTAssertTrue(app.element("unlock.password").waitForExistence(timeout: 45))
        XCTAssertFalse(app.element("entries").exists)
    }

    /// Recently Modified shows when entries were modified; All Entries
    /// doesn't, until the user shows the column.
    func testRecentlyModifiedShowsTheModifiedColumn() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }
        XCTAssertTrue(app.row("GitHub").appears(timeout: 15))

        // The entry was modified this year: its date is in the table.
        let year = String(Calendar.current.component(.year, from: Date()))
        let date = app.element("entries").staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", year, year)).firstMatch
        func select(_ item: String) {
            app.element("sidebar").staticTexts
                .matching(NSPredicate(format: "label == %@ OR value == %@", item, item)).firstMatch.click()
        }
        XCTAssertFalse(date.exists, "no Modified column in All Entries")
        select("Recently Modified")
        XCTAssertTrue(date.appears(timeout: 5), "Modified column in Recently Modified")
        select("All Entries")
        XCTAssertTrue(date.disappears(timeout: 5), "no Modified column back in All Entries")
    }

    func testSearchFiltersAndCanBeCleared() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat"), ("Mail", "me"), ("Bank", "me")])
        let app = launchUnlocked(db)
        defer { app.terminate() }

        XCTAssertTrue(app.text("GitHub").appears(timeout: 15))
        app.typeKey("f", modifierFlags: .command)
        // Pasted into the field ⌘F focused, not typed: on macOS 27 (seen with
        // a German keyboard layout), typeText sends some lowercase letters as
        // shortcuts, so c, x, s… are lost and q quits the app.
        app.paste("git octo")

        let summary = app.element("search.summary")
        XCTAssertTrue(summary.appears(timeout: 5))
        XCTAssertTrue(summary.shownText.contains("1 result"), "summary: \(summary.debugDescription)")
        XCTAssertTrue(app.text("GitHub").exists)
        XCTAssertTrue(app.text("Mail").disappears(timeout: 5))

        app.element("search.clear").click()
        XCTAssertTrue(summary.disappears(timeout: 5))
        XCTAssertTrue(app.text("Mail").appears(timeout: 5))
        XCTAssertTrue(app.text("Bank").exists)
    }

    func testAddEditAndDeleteAreSavedToTheFile() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }

        // Cancel closes the editor and leaves the window usable (this once hung).
        app.typeKey("n", modifierFlags: .command)
        let cancel = app.element("editor.cancel")
        XCTAssertTrue(cancel.appears(timeout: 10))
        cancel.click()
        XCTAssertTrue(cancel.disappears(timeout: 5), "editor closes on Cancel")

        // Add
        app.typeKey("n", modifierFlags: .command)
        app.fillEditor(title: "Bank", userName: "me", password: "s3cret")
        XCTAssertTrue(app.text("Bank").appears(timeout: 5))
        await eventually("new entry saved") {
            try await db.read().entries(titled: "Bank").first?.userName == "me"
        }

        // Edit, with a generated password: the new entry is selected after adding.
        app.typeKey("e", modifierFlags: .command)
        let generate = app.element("editor.generate")
        XCTAssertTrue(generate.appears(timeout: 10))
        // The form is disabled until the entry is loaded.
        XCTAssertTrue(generate.becomesEnabled(timeout: 10), "editor loaded")
        let use = app.buttons.matching(identifier: "generator.use").firstMatch
        // Escape closes the generator, not the editor with it.
        generate.click()
        XCTAssertTrue(use.appears(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(use.disappears(timeout: 5), "Escape closes the generator")
        // XCTest's wait: it runs the full second either way.
        XCTAssertFalse(app.element("editor.cancel").waitForNonExistence(timeout: 1), "the editor stays open")
        generate.click()
        XCTAssertTrue(use.appears(timeout: 5))
        // Return is Use Password (the editor's Save doesn't take it meanwhile).
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(use.disappears(timeout: 5), "Return uses the password and closes the generator")
        app.fillEditor(userName: "someone")
        await eventually("edit saved, with the generated password (20 characters by default)") {
            let entry = try await db.read().entries(titled: "Bank").first
            return entry?.userName == "someone" && entry?.field(StandardField.password)?.length == 20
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
        XCTAssertTrue(bin.appears(timeout: 5))
        bin.click()
        XCTAssertTrue(app.row("Bank").appears(timeout: 5))
        app.row("Bank").click()
        app.typeKey(.delete, modifierFlags: [])
        confirm("Delete", in: app)
        await eventually("entry deleted permanently") {
            try await db.read().entries(titled: "Bank").isEmpty
        }
        let remaining = try await db.read()
        XCTAssertEqual(remaining.entries.map(\.title), ["GitHub"])
    }

    /// An image pasted in the editor's icon popover becomes the entry's icon,
    /// and a standard icon chosen there takes its place. (⌘V typed by the test
    /// doesn't reach the popover on GitHub's VMs; typed by hand, it does.)
    /// The second edit, from the toolbar, must start from the entry as saved.
    func testAPastedImageBecomesTheEntrysIcon() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let pasteboard = NSPasteboard.general
        // Best effort for local runs: text on the pasteboard comes back, anything else is lost.
        let saved = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.writeObjects([try XCTUnwrap(NSImage(data: TestDatabase.iconPNG(.systemRed)))])
        addTeardownBlock { @MainActor in
            NSPasteboard.general.clearContents()
            if let saved { NSPasteboard.general.setString(saved, forType: .string) }
        }
        let app = launchUnlocked(db)
        defer { app.terminate() }
        XCTAssertTrue(app.row("GitHub").appears(timeout: 10))
        app.row("GitHub").click()

        for hasIcon in [true, false] {
            app.typeKey("e", modifierFlags: .command)
            let commit = app.element("editor.commit")
            XCTAssertTrue(commit.appears(timeout: 10))
            XCTAssertTrue(commit.becomesEnabled(timeout: 10), "editor loaded")
            app.element("editor.icon").click()
            let paste = app.element("icon.paste")
            XCTAssertTrue(paste.appears(timeout: 5))
            (hasIcon ? paste : app.element("icon.standard.1")).click() // World
            XCTAssertTrue(paste.disappears(timeout: 5), "the popover closes")
            commit.click()
            XCTAssertTrue(commit.disappears(timeout: 10), "editor closes")
            await eventually(hasIcon ? "pasted icon saved" : "standard icon saved") {
                let snapshot = try await db.read()
                // The icon stays in the database when no entry uses it, as in KeePass.
                let entry = snapshot.entries(titled: "GitHub").first
                return (hasIcon ? entry?.customIcon != nil : entry?.customIcon == nil && entry?.icon == 1)
                    && snapshot.customIcons.count == 1
            }
        }
    }

    func testGroupsCanBeCreatedRenamedAndEntriesMovedIntoThem() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }
        let sidebar = app.element("sidebar")
        func sidebarText(_ text: String) -> XCUIElement {
            sidebar.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", text, text)).firstMatch
        }

        // New Group with All Entries selected: at the top level. Return
        // creates it, once.
        app.typeKey("n", modifierFlags: [.command, .shift])
        let name = app.element("group.name")
        XCTAssertTrue(name.appears(timeout: 10))
        name.replaceText("Work")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(name.disappears(timeout: 5), "sheet closes")
        await eventually("group saved at the top level") {
            let snapshot = try await db.read()
            return snapshot.groups.contains { $0.name == "Work" && $0.parent == snapshot.rootGroup }
        }

        // Drag the entry onto the group.
        sidebarText("All Entries").click()
        XCTAssertTrue(app.row("GitHub").appears(timeout: 5))
        let work = sidebarText("Work")
        XCTAssertTrue(work.appears(timeout: 5))
        app.row("GitHub").click(forDuration: 0.5, thenDragTo: work)
        await eventually("entry dragged into the group") {
            let snapshot = try await db.read()
            let group = snapshot.groups.first { $0.name == "Work" }?.uuid
            return group != nil && snapshot.entries(titled: "GitHub").first?.group == group
        }

        // Rename the group from the sidebar.
        work.rightClick()
        app.menuItems.matching(NSPredicate(format: "title == 'Rename…'")).firstMatch.click()
        XCTAssertTrue(name.appears(timeout: 10))
        name.replaceText("Job")
        app.element("group.commit").click()
        await eventually("rename saved") {
            try await db.read().groups.contains { $0.name == "Job" }
        }

        // Move the entry back to the top level from its context menu
        // ("Move To" lists groups indented; the top level is the database).
        sidebarText("All Entries").click()
        XCTAssertTrue(app.row("GitHub").appears(timeout: 5))
        app.row("GitHub").rightClick()
        let moveTo = app.menuItems.matching(NSPredicate(format: "title == 'Move To'")).firstMatch
        XCTAssertTrue(moveTo.appears(timeout: 5))
        moveTo.hover()
        // Within the submenu: the Window menu lists a window titled "UITest" too.
        let top = moveTo.descendants(matching: .menuItem).matching(NSPredicate(format: "title == 'UITest'")).firstMatch
        XCTAssertTrue(top.appears(timeout: 5))
        top.click()
        await eventually("entry moved back to the top level") {
            let snapshot = try await db.read()
            return snapshot.entries(titled: "GitHub").first?.group == snapshot.rootGroup
        }

        // One group in the end: Return didn't create a second one.
        let groups = try await db.read().groups.map(\.name)
        XCTAssertEqual(groups.filter { $0 == "Job" || $0 == "Work" }, ["Job"])
    }

    /// Attachments in, previewed and out, and the history: a removed
    /// attachment comes back by restoring the version before the removal.
    func testARemovedAttachmentComesBackFromTheHistory() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }
        // Next to the database: removed with it.
        let file = db.url.deletingLastPathComponent().appending(path: "recovery-codes.txt")
        try Data("codes".utf8).write(to: file)
        func attachments() async throws -> [String]? {
            try await db.read().entries(titled: "GitHub").first?.attachments.map(\.name)
        }

        app.row("GitHub").click()
        let add = app.element("detail.addAttachments")
        XCTAssertTrue(add.appears(timeout: 5))
        add.click()
        app.choose(file)
        await eventually("attachment saved") { try await attachments() == ["recovery-codes.txt"] }

        // Text is shown by Kedge itself, not Quick Look.
        app.element("detail.preview").click()
        XCTAssertTrue(app.element("detail.inlinePreview").appears(timeout: 5), "preview opens in Kedge")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.element("detail.inlinePreview").disappears(timeout: 5), "Escape closes it")

        // Removed after confirming.
        let remove = app.element("detail.removeAttachment")
        XCTAssertTrue(remove.appears(timeout: 5))
        remove.click()
        confirm("Remove", in: app)
        await eventually("attachment removed") { try await attachments() == [] }

        // The history opens on the newest earlier version: the one with the attachment.
        let history = app.element("detail.history")
        XCTAssertTrue(history.appears(timeout: 5))
        history.click()
        let restore = app.element("history.restore")
        XCTAssertTrue(restore.appears(timeout: 10))
        XCTAssertTrue(app.text("recovery-codes.txt").appears(timeout: 5), "the version with the attachment is shown")
        restore.click()
        XCTAssertTrue(restore.disappears(timeout: 5), "sheet closes")
        await eventually("restore saved, every earlier state kept in the history") {
            let entry = try await db.read().entries(titled: "GitHub").first
            return entry?.attachments.map(\.name) == ["recovery-codes.txt"] && entry?.historyCount == 3
        }
    }

    /// The change elsewhere is merged as it happens or, at the latest, when
    /// Kedge saves (the save-time merge itself is covered by the unit tests).
    func testAChangeMadeElsewhereAndOneInKedgeAreBothSaved() async throws {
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
        XCTAssertTrue(app.text("From Elsewhere").appears(timeout: 5), "merged entry shown")
        XCTAssertFalse(app.element("banner.message").exists)
    }

    /// No save, no switching apps: the file presenter reports the change.
    func testAChangeMadeElsewhereShowsUpRightAway() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db)
        defer { app.terminate() }
        XCTAssertTrue(app.text("GitHub").appears(timeout: 15))

        try await db.editElsewhere { session, root in
            try await session.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Written in Place")])))
        }
        XCTAssertTrue(app.text("Written in Place").appears(timeout: 10), "a change written in place")

        try await db.editElsewhere(replacing: true) { session, root in
            try await session.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("Replaced")])))
        }
        XCTAssertTrue(app.text("Replaced").appears(timeout: 10), "a file replaced by another")

        // Kedge's own save replaces the file too; changes after it still show.
        app.typeKey("n", modifierFlags: .command)
        app.fillEditor(title: "From Kedge")
        await eventually("Kedge's entry in the file") { !(try await db.read().entries(titled: "From Kedge").isEmpty) }
        try await db.editElsewhere { session, root in
            try await session.apply(.addEntry(group: root, changes: EntryChanges(fields: [StandardField.title: FieldValue("After Kedge Saved")])))
        }
        XCTAssertTrue(app.text("After Kedge Saved").appears(timeout: 10), "a change after Kedge saved")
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
        XCTAssertTrue(banner.appears(timeout: 15))
        XCTAssertTrue(banner.shownText.contains("moved or deleted"), "banner: \(banner.debugDescription)")
        XCTAssertTrue(app.element("banner.saveCopy").exists)
        XCTAssertTrue(app.element("banner.discard").exists)
        // The banner moves the content down instead of covering it (it once
        // hid the sidebar's first row and the entry list's header).
        let bar = app.element("banner")
        let allEntries = app.element("sidebar").staticTexts.matching(NSPredicate(format: "label == 'All Entries' OR value == 'All Entries'")).firstMatch
        XCTAssertTrue(allEntries.exists)
        // Within 2 points: the entry list's frame reaches 1 point under the
        // bar's bottom line. Covered, the rows were 20 points and more under it.
        XCTAssertGreaterThanOrEqual(allEntries.frame.minY, bar.frame.maxY - 2, "sidebar below the banner")
        XCTAssertGreaterThanOrEqual(app.element("entries").frame.minY, bar.frame.maxY - 2, "entry list below the banner")
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.url.path), "nothing was written back blindly")

        continueAfterFailure = true // every finding, not just the first
        try app.auditAccessibility("save paused banner")
    }

    /// Unlocked with Touch ID (as the hook does it: CI has none), the
    /// database reads, and an edit asks for the master password before the
    /// editor opens. Cancel leaves everything as it was. (The upgrade itself
    /// is in the app's unit tests: typing a password into a sheet here
    /// would need Escape for macOS's AutoFill popup, which cancels the sheet.)
    func testAnEditInAReadOnlyDatabaseAsksForTheMasterPasswordFirst() async throws {
        let db = try await TestDatabase.make(entries: [("GitHub", "octocat")])
        let app = launchUnlocked(db, arguments: ["-KedgeUITestReadOnly", "YES"])
        defer { app.terminate() }
        XCTAssertTrue(app.row("GitHub").appears(timeout: 5))
        let before = try Data(contentsOf: db.url)

        app.typeKey("n", modifierFlags: .command)
        let cancel = app.element("masterKey.cancel")
        XCTAssertTrue(cancel.appears(timeout: 10), "master password sheet")
        XCTAssertFalse(app.element("editor.commit").exists, "no editor yet")
        // The master password sheet has the parent/child issue without an
        // element that the New Database sheet has (see auditAccessibility).
        try app.auditAccessibility("master password sheet", ignoringParentChildWithoutElement: true)
        cancel.click()
        XCTAssertTrue(cancel.disappears(timeout: 5))
        XCTAssertFalse(app.element("editor.commit").exists, "no editor after Cancel")
        XCTAssertEqual(try Data(contentsOf: db.url), before)
    }

    /// The system's accessibility audit (labels, hit regions, parent/child,
    /// actions; not contrast) on the main screens, in one launch. Each audit
    /// covers every window on screen, so one screen above another (a sheet,
    /// a popover) covers both. The banner is audited in
    /// testADeletedFilePausesSavingAndOffersACopy.
    func testAccessibilityAuditOfMainScreens() async throws {
        let db = try await TestDatabase.makeDemo()
        let app = launchUnlocked(db)
        defer { app.terminate() }
        continueAfterFailure = true // every screen's findings, not just the first

        XCTAssertTrue(app.row("GitHub").appears(timeout: 10))
        // Before searching: with the search field active, Escape clears it
        // instead of closing the popover.
        app.row("GitHub").click()
        app.element("detail.preview").click()
        let copy = app.element("preview.copy")
        XCTAssertTrue(copy.appears(timeout: 5))
        try app.auditAccessibility("text attachment preview")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(copy.disappears(timeout: 5))

        // One audit for the browser: search active, an entry selected.
        app.searchFields.firstMatch.replaceText("git")
        XCTAssertTrue(app.element("search.summary").appears(timeout: 5))
        app.row("GitHub").click()
        XCTAssertTrue(app.element("detail.history").appears(timeout: 5))
        try app.auditAccessibility("browser, search and entry selected")
        app.element("search.clear").click()
        XCTAssertTrue(app.element("search.summary").disappears(timeout: 5))

        app.row("GitHub").click()
        app.element("detail.history").click()
        let restore = app.element("history.restore")
        XCTAssertTrue(restore.appears(timeout: 10))
        try app.auditAccessibility("history")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(restore.disappears(timeout: 5))

        app.typeKey("e", modifierFlags: .command)
        let generate = app.element("editor.generate")
        XCTAssertTrue(generate.appears(timeout: 10))
        XCTAssertTrue(generate.becomesEnabled(timeout: 10), "editor loaded") // disabled until the entry is loaded
        app.element("editor.showPassword").click()
        XCTAssertTrue(app.textFields["editor.password"].appears(timeout: 5))
        generate.click()
        let use = app.buttons.matching(identifier: "generator.use").firstMatch
        XCTAssertTrue(use.appears(timeout: 5))
        try app.auditAccessibility("editor with the password shown, generator popover")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(use.disappears(timeout: 5))
        app.element("editor.icon").click()
        let chooseImage = app.element("icon.choose")
        XCTAssertTrue(chooseImage.appears(timeout: 5))
        try app.auditAccessibility("icon popover")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(chooseImage.disappears(timeout: 5))
        let cancel = app.element("editor.cancel")
        cancel.click()
        XCTAssertTrue(cancel.disappears(timeout: 5))

        // Locked first, so the browser isn't audited again behind the generator.
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(app.element("unlock.password").appears(timeout: 10))
        app.dismissAutoFill()
        app.typeKey("g", modifierFlags: [.command, .option])
        let generator = app.windows.matching(NSPredicate(format: "title == 'Password Generator'")).firstMatch
        XCTAssertTrue(generator.appears(timeout: 5))
        try app.auditAccessibility("unlock, generator window")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(generator.disappears(timeout: 5))

        app.typeKey(",", modifierFlags: .command)
        let idleLock = app.element("settings.idleLock")
        XCTAssertTrue(idleLock.appears(timeout: 5))
        try app.auditAccessibility("settings")
        idleLock.click() // the audit ignores that it reports no action
        XCTAssertTrue(app.menuItems["5 Minutes"].appears(timeout: 5), "the picker's menu opens")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(idleLock.disappears(timeout: 5))

        app.typeKey("n", modifierFlags: [.command, .option])
        let launcher = app.windows.matching(NSPredicate(format: "title == 'Welcome to Kedge'")).firstMatch
        XCTAssertTrue(launcher.sheets.firstMatch.appears(timeout: 10))
        // The launcher under it is audited too.
        try app.auditAccessibility("new database and launcher", ignoringParentChildWithoutElement: true)
    }
}
