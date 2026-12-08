// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import XCTest

/// Screenshots of the main screens, light and dark, to review the UI without
/// a Mac at hand: `.github/workflows/screenshots.yml` runs these and uploads
/// the PNGs (`make screenshots` locally). They check nothing beyond getting
/// there, and are skipped unless `KEDGE_SCREENSHOTS` is set: `all`, or names
/// and name prefixes, comma separated (`editor,generator`). xcodebuild passes
/// it on from `TEST_RUNNER_KEDGE_SCREENSHOTS`.
@MainActor
final class ScreenshotTests: XCTestCase {
    private var appearance = ""
    private var wanted: [String] = []

    func testLight() async throws { try await takeAll(appearance: "light") }
    func testDark() async throws { try await takeAll(appearance: "dark") }

    private func takeAll(appearance: String) async throws {
        let filter = ProcessInfo.processInfo.environment["KEDGE_SCREENSHOTS"] ?? ""
        guard !filter.isEmpty else { throw XCTSkip("Screenshots only (KEDGE_SCREENSHOTS)") }
        wanted = filter == "all" ? [] : filter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        continueAfterFailure = false
        self.appearance = appearance
        let db = try await TestDatabase.makeDemo()
        defer { db.remove() }

        // Locked: the launcher and the unlock view.
        var app = launch(db, unlocked: false)
        let unlockWindow = app.windows.containing(.any, identifier: "unlock.password").firstMatch
        XCTAssertTrue(unlockWindow.waitForExistence(timeout: 20))
        take("unlock", unlockWindow)
        let launcher = app.windows.matching(NSPredicate(format: "title == 'Welcome to Kedge'")).firstMatch
        if launcher.exists { take("launcher", launcher) }
        if wants("new-database") {
            app.typeKey("n", modifierFlags: [.command, .option])
            XCTAssertTrue(launcher.sheets.firstMatch.waitForExistence(timeout: 10))
            take("new-database", launcher)
        }
        app.terminate()

        // Unlocked.
        app = launch(db, unlocked: true)
        defer { app.terminate() }
        let window = app.windows.containing(.any, identifier: "entries").firstMatch
        XCTAssertTrue(app.row("GitHub").waitForExistence(timeout: 10))
        app.row("GitHub").click()
        take("browser", window)

        if wants("history") {
            let history = app.element("detail.history")
            XCTAssertTrue(history.waitForExistence(timeout: 10))
            history.click()
            XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout: 10))
            take("history", window)
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        }

        if wants("search") {
            app.searchFields.firstMatch.replaceText("mail")
            XCTAssertTrue(app.element("search.summary").waitForExistence(timeout: 5))
            take("search", window)
            app.element("search.clear").click()
        }

        if wants("editor") || wants("generator-popover") {
            app.row("GitHub").click()
            app.typeKey("e", modifierFlags: .command)
            let generate = app.element("editor.generate")
            XCTAssertTrue(generate.waitForExistence(timeout: 10))
            let loaded = Date().addingTimeInterval(10) // disabled until the entry is loaded
            while !generate.isEnabled, Date() < loaded { try await Task.sleep(for: .milliseconds(100)) }
            take("editor", window)
            if wants("generator-popover") {
                generate.click()
                let popover = app.popovers.firstMatch
                XCTAssertTrue(popover.waitForExistence(timeout: 5))
                take("generator-popover", window, popover)
                app.typeKey(.escape, modifierFlags: [])
                XCTAssertTrue(popover.waitForNonExistence(timeout: 5))
            }
            app.element("editor.cancel").click()
        }

        if wants("generator-window") {
            app.typeKey("g", modifierFlags: [.command, .option])
            let generator = app.windows.matching(NSPredicate(format: "title == 'Password Generator'")).firstMatch
            XCTAssertTrue(generator.waitForExistence(timeout: 10))
            take("generator-window", generator)
        }
    }

    private func launch(_ db: TestDatabase, unlocked: Bool) -> XCUIApplication {
        let app = XCUIApplication.kedge()
        app.launchArguments += ["-KedgeUITestOpen", db.url.path, "-KedgeUITestAppearance", appearance]
        if unlocked { app.launchEnvironment["KEDGE_UITEST_PASSWORD"] = TestDatabase.password }
        app.launch()
        return app
    }

    private func wants(_ name: String) -> Bool {
        wanted.isEmpty || wanted.contains { name.hasPrefix($0) }
    }

    /// Attaches a PNG named `<name>-<appearance>` of the area the elements
    /// cover (windows, sheets, popovers), with a margin.
    private func take(_ name: String, _ elements: XCUIElement...) {
        guard wants(name) else { return }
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
    /// attachment, an older version, an expired entry.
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
            _ = try await entry(banking, "Example Bank", "12345678", "https://bank.example.com")
            let card = try await entry(banking, "Credit Card", "Jane Doe", "", notes: "PIN in the password field.")
            try await session.apply(.updateEntry(card, changes: EntryChanges(
                expires: true, expiry: Date(timeIntervalSinceNow: -30 * 86_400))))
            _ = try await entry(shopping, "Bookshop", "jane@example.com", "https://books.example.com")
            _ = try await entry(root, "Home Wi-Fi", "", "", notes: "Network: Example-5G")
        }
    }
}
