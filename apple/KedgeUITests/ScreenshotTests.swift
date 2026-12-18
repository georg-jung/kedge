// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import XCTest

/// Screenshots of the main screens, light and dark, to review the UI without
/// a Mac at hand: `.github/workflows/screenshots.yml` runs these and uploads
/// the PNGs (`make screenshots` locally). They check nothing beyond getting
/// there, and are skipped unless `KEDGE_SCREENSHOTS` is set (xcodebuild passes
/// it on from `TEST_RUNNER_KEDGE_SCREENSHOTS`).
@MainActor
final class ScreenshotTests: XCTestCase {
    private var appearance = ""

    func testLight() async throws { try await takeAll(appearance: "light") }
    func testDark() async throws { try await takeAll(appearance: "dark") }

    private func takeAll(appearance: String) async throws {
        guard ProcessInfo.processInfo.environment["KEDGE_SCREENSHOTS"] != nil else {
            throw XCTSkip("Screenshots only (KEDGE_SCREENSHOTS)")
        }
        self.appearance = appearance
        let db = try await TestDatabase.makeDemo()
        defer { db.remove() }
        // A screen that can't be reached is reported (shown(_:_:)); the
        // others are still taken.

        // The launcher, with no database open, and Settings.
        var app = launch(nil)
        let launcher = app.windows.matching(NSPredicate(format: "title == 'Welcome to Kedge'")).firstMatch
        if shown(launcher, "launcher") {
            take("launcher", launcher)
            app.typeKey("n", modifierFlags: [.command, .option])
            if shown(launcher.sheets.firstMatch, "New Database sheet") {
                take("new-database", launcher)
                app.typeKey(.escape, modifierFlags: []) // closed before Settings opens
                _ = launcher.sheets.firstMatch.waitForNonExistence(timeout: 5)
            }
        }
        app.typeKey(",", modifierFlags: .command)
        if shown(app.element("settings.idleLock"), "settings") {
            take("settings", app.windows.containing(.any, identifier: "settings.idleLock").firstMatch)
        }
        app.terminate()

        // Locked.
        app = launch(db, unlocked: false)
        let unlockWindow = app.windows.containing(.any, identifier: "unlock.password").firstMatch
        if shown(unlockWindow, "unlock view", timeout: 20) { take("unlock", unlockWindow) }
        app.terminate()

        // Unlocked.
        app = launch(db, unlocked: true)
        defer { app.terminate() }
        let window = app.windows.containing(.any, identifier: "entries").firstMatch
        guard shown(app.row("GitHub"), "unlocked browser", timeout: 20) else { return }
        app.row("GitHub").click()
        take("browser", window)

        let preview = app.element("detail.preview")
        if shown(preview, "attachment preview button") {
            preview.click()
            if shown(app.element("detail.inlinePreview"), "attachment preview") {
                take("preview", window, app.popovers.firstMatch)
                app.typeKey(.escape, modifierFlags: [])
                _ = app.popovers.firstMatch.waitForNonExistence(timeout: 5)
            }
        }

        let remove = app.element("detail.removeAttachment")
        if shown(remove, "remove attachment button") {
            remove.click()
            // In the sheet: the trash button is labelled Remove too.
            let confirm = window.sheets.buttons.matching(identifier: "Remove").firstMatch
            if shown(confirm, "remove attachment dialog") {
                take("remove-attachment", window)
                app.typeKey(.escape, modifierFlags: []) // cancels: the history below needs the attachment
                _ = confirm.waitForNonExistence(timeout: 5)
            }
        }

        let history = app.element("detail.history")
        if shown(history, "History link") {
            history.click()
            if shown(window.sheets.firstMatch, "history sheet") {
                take("history", window)
                app.typeKey(.escape, modifierFlags: [])
                _ = window.sheets.firstMatch.waitForNonExistence(timeout: 5)
            }
        }

        app.searchFields.firstMatch.replaceText("mail")
        if shown(app.element("search.summary"), "search results") {
            take("search", window)
            app.element("search.clear").click()
        }

        app.row("GitHub").click()
        app.typeKey("e", modifierFlags: .command)
        let generate = app.element("editor.generate")
        if shown(generate, "editor") {
            let loaded = Date().addingTimeInterval(10) // disabled until the entry is loaded
            while !generate.isEnabled, Date() < loaded { try await Task.sleep(for: .milliseconds(100)) }
            take("editor", window)
            // The revealed password is a text field (monospaced, its label not).
            app.element("editor.showPassword").click()
            if shown(app.textFields["editor.password"], "revealed password") { take("editor-revealed", window) }
            generate.click()
            let popover = app.popovers.firstMatch
            if shown(popover, "generator popover") {
                take("generator-popover", window, popover)
                app.typeKey(.escape, modifierFlags: [])
                _ = popover.waitForNonExistence(timeout: 5)
            }
            app.element("editor.icon").click()
            if shown(app.element("icon.choose"), "icon popover") {
                take("icon-popover", window, app.popovers.firstMatch)
                app.typeKey(.escape, modifierFlags: [])
                _ = app.popovers.firstMatch.waitForNonExistence(timeout: 5)
            }
            let cancel = app.element("editor.cancel")
            if cancel.waitForExistence(timeout: 2) { cancel.click() }
            _ = app.element("editor.title").waitForNonExistence(timeout: 5)
        }

        // Saving paused: the file is gone when Kedge saves an edit. Changes
        // the database, so it comes last but for the generator window.
        try FileManager.default.removeItem(at: db.url)
        app.typeKey("n", modifierFlags: .command)
        app.fillEditor(title: "Unsaved")
        if shown(app.element("banner.message"), "save-blocked banner", timeout: 15) { take("save-blocked", window) }

        app.menuBars.menuBarItems["Window"].click()
        app.menuBars.menuItems["Password Generator"].click()
        let generator = app.windows.matching(NSPredicate(format: "title == 'Password Generator'")).firstMatch
        if shown(generator, "generator window") { take("generator-window", generator) }
    }

    /// Waits for an element of the screen being taken. If it doesn't show,
    /// fails and attaches what is on screen and the accessibility tree,
    /// to find out why.
    private func shown(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 10,
                       file: StaticString = #filePath, line: UInt = #line) -> Bool {
        if element.waitForExistence(timeout: timeout) { return true }
        XCTFail("not shown: \(what)", file: file, line: line)
        let name = "failed-\(what.replacingOccurrences(of: " ", with: "-"))-\(appearance)"
        let screen = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        screen.name = name
        screen.lifetime = .keepAlways
        add(screen)
        let tree = XCTAttachment(string: XCUIApplication().debugDescription)
        tree.name = name
        tree.lifetime = .keepAlways
        add(tree)
        return false
    }

    /// Launches the app, with `db` open (unlocked or not) or without one.
    private func launch(_ db: TestDatabase?, unlocked: Bool = false) -> XCUIApplication {
        let app = XCUIApplication.kedge()
        app.launchArguments += ["-KedgeUITestAppearance", appearance]
        if let db { app.launchArguments += ["-KedgeUITestOpen", db.url.path] }
        if unlocked { app.launchEnvironment["KEDGE_UITEST_PASSWORD"] = TestDatabase.password }
        app.launch()
        return app
    }

    /// Attaches a PNG named `<name>-<appearance>` of the area the elements
    /// cover (windows, sheets, popovers), with a margin.
    private func take(_ name: String, _ elements: XCUIElement...) {
        // Let animations (sheets, popovers, selection) finish.
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let png: Data
        if elements.count == 1 {
            png = elements[0].screenshot().pngRepresentation
        } else {
            let area = elements.map(\.frame).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -16, dy: -16)
            guard let crop = Self.crop(XCUIScreen.main.screenshot(), to: area) else {
                XCTFail("can't crop the screenshot for \(name)")
                return
            }
            png = crop
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "\(name)-\(appearance)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The part of a screen shot in `rect` (screen points, top-left origin).
    private static func crop(_ shot: XCUIScreenshot, to rect: CGRect) -> Data? {
        guard let image = shot.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let points = shot.image.size
        let scale = CGFloat(image.width) / points.width
        let bounds = CGRect(origin: .zero, size: points)
        let area = rect.intersection(bounds)
        let pixels = CGRect(x: area.minX * scale, y: area.minY * scale,
                            width: area.width * scale, height: area.height * scale).integral
        guard !area.isNull, let cropped = image.cropping(to: pixels) else { return nil }
        return NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])
    }
}

extension TestDatabase {
    /// A small database that looks used: groups, URLs, notes, tags, an
    /// attachment, an older version, an expired entry, custom icons.
    @MainActor
    static func makeDemo() async throws -> TestDatabase {
        try await make(name: "Personal") { session, root in
            func group(_ name: String) async throws -> ItemID {
                try await session.apply(.addGroup(parent: root, name: name)).created!
            }
            func entry(_ group: ItemID, _ title: String, _ userName: String, _ url: String,
                       notes: String = "", tags: [String]? = nil) async throws -> ItemID {
                try await session.apply(.addEntry(group: group, changes: EntryChanges(fields: [
                    StandardField.title: FieldValue(title),
                    StandardField.userName: FieldValue(userName),
                    StandardField.password: FieldValue("k8#Lq2!vW9$zT4", protected: true),
                    StandardField.url: FieldValue(url),
                    StandardField.notes: FieldValue(notes),
                ], tags: tags))).created!
            }
            let work = try await group("Work")
            let banking = try await group("Banking")
            let shopping = try await group("Shopping")

            let github = try await entry(work, "GitHub", "octocat", "https://github.com",
                                         notes: "Recovery codes are attached.", tags: ["dev"])
            // A second version for the history, and an attachment.
            try await session.apply(.updateEntry(github, changes: EntryChanges(
                fields: [StandardField.password: FieldValue("Rt7!mPx2$Qa9vL", protected: true)],
                attachments: ["recovery-codes.txt": Data("4f2a-9c1e\n77b3-d0e5\n1a8c-62f9\n".utf8)])))
            _ = try await entry(work, "Mail", "jane@example.com", "https://mail.example.com", tags: ["mail"])
            _ = try await entry(work, "VPN", "jane", "vpn.example.com",
                                notes: "Ask IT for a new token when this one expires.")
            let bank = try await entry(banking, "Example Bank", "12345678", "https://bank.example.com")
            try await session.apply(.updateEntry(bank, changes: EntryChanges(customIconPng: iconPNG(.systemTeal))))
            let card = try await entry(banking, "Credit Card", "Jane Doe", "", notes: "PIN in the password field.")
            try await session.apply(.updateEntry(card, changes: EntryChanges(
                expires: true, expiry: Date(timeIntervalSinceNow: -30 * 86_400))))
            let bookshop = try await entry(shopping, "Bookshop", "jane@example.com", "https://books.example.com")
            try await session.apply(.updateEntry(bookshop, changes: EntryChanges(customIconPng: iconPNG(.systemOrange))))
            _ = try await entry(root, "Home Wi-Fi", "", "", notes: "Network: Example-5G")
        }
    }

    /// A custom icon: a filled circle, as PNG.
    static func iconPNG(_ color: NSColor) -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 4, y: 4, width: 56, height: 56)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])!
    }
}
