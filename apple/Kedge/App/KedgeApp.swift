// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI

@main
struct KedgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Welcome to Kedge", id: WindowID.launcher) {
            LauncherView()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.presented)

        // One window per open database; native window tabs come for free.
        WindowGroup(id: WindowID.database, for: DatabaseLocation.self) { $location in
            if let location {
                DatabaseWindow(location: location)
            }
        }
        .defaultSize(width: 1100, height: 700)
        .commands { KedgeCommands() }

        // Listed in the Window menu; needs no open database.
        Window("Password Generator", id: WindowID.generator) {
            PasswordGeneratorView()
        }
        .windowResizability(.contentSize)
        .keyboardShortcut("g", modifiers: [.command, .option])

        Settings { SettingsView() }
    }
}

enum WindowID {
    static let launcher = "launcher"
    static let database = "database"
    static let generator = "generator"
}

/// App-wide UI state that crosses windows.
@MainActor @Observable
final class AppState {
    static let shared = AppState()
    /// Show the New Database sheet in the launcher (also when it opens later).
    var showNewDatabase = false
    /// A just-created, unlocked session waiting for its window. Window values
    /// must be Codable, a live session isn't.
    var createdSessions: [DatabaseLocation.ID: (DatabaseSession, VersionToken)] = [:]
}

extension FocusedValues {
    @Entry var database: DatabaseDocument?
}

struct KedgeCommands: Commands {
    @FocusedValue(\.database) private var database
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Entry") { database?.newEntryRequests += 1 }
                .keyboardShortcut("n")
                .disabled(database?.canAddEntry != true)
            Button("New Group") { database?.newGroupRequests += 1 }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(database?.canAddEntry != true)

            Button("New Database…") {
                AppState.shared.showNewDatabase = true
                openWindow(id: WindowID.launcher)
            }
            .keyboardShortcut("n", modifiers: [.command, .option])

            Button("Open Database…") {
                if let location = FilePanels.chooseDatabase() { openWindow(id: WindowID.database, value: location) }
            }
            .keyboardShortcut("o")
        }
        // After the standard Close (⌘W). Closing after a failed save is
        // blocked by windowDismissBehavior (DatabaseContentView).
        CommandGroup(after: .saveItem) {
            Button("Save") { Task { await database?.save() } }
                .keyboardShortcut("s")
                .disabled(database?.canSave != true)

            // All databases, like KeePass's Lock Workspace. Also ends Touch
            // ID unlock, unlike locking on sleep or when unused.
            Button("Lock All") { Task { await DatabaseDocument.lockAllManually() } }
                .keyboardShortcut("l")
        }
        CommandGroup(after: .pasteboard) {
            Button("Find…") { database?.searchRequests += 1 }
                .keyboardShortcut("f")
                .disabled(database?.canSearch != true)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Told when Kedge becomes or stops being the active app. Tests set their own.
    var idleLock = IdleLock.shared

    // Quick Look copies of attachments, left by a quit or crash during a preview.
    func applicationDidFinishLaunching(_ notification: Notification) {
        AttachmentFiles.removeTemporaryCopies()
        #if DEBUG
        UITestHooks.applyAppearance()
        #endif
        // Lock when the Mac sleeps, the screen locks or another user takes over.
        // Delivered on the main queue: what can be locked is locked before
        // the handler returns, so before the Mac sleeps.
        let lockAll: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated { DatabaseDocument.lockAll() } }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main, using: lockAll)
        }
        DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: lockAll)
    }
    /// A quit ends the task that would clear a copied secret: clear it now.
    func applicationWillTerminate(_ notification: Notification) {
        AttachmentFiles.removeTemporaryCopies()
        Pasteboard.clearSecret()
    }

    /// Back from another app: check the open databases for changes made
    /// there, also where the file presenter misses them (some network and
    /// synced volumes). Cheap when nothing changed: one read and a hash.
    /// First, lock what is due: a locked database isn't read.
    func applicationDidBecomeActive(_ notification: Notification) {
        idleLock.appBecameActive()
        for document in DatabaseDocument.openDocuments.values {
            Task { await document.reloadIfChanged() }
        }
    }

    func applicationDidResignActive(_ notification: Notification) { idleLock.appResignedActive() }

    /// Don't quit while a database has changes that couldn't be saved.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let documents = Array(DatabaseDocument.openDocuments.values)
        guard documents.contains(where: \.mustNotClose) else { return .terminateNow }
        Task { @MainActor in
            let stillUnsaved = await DatabaseDocument.saveBeforeQuit(documents)
            var quit = stillUnsaved.isEmpty
            if !quit {
                let alert = NSAlert()
                alert.messageText = String(localized: "Some changes couldn't be saved.")
                alert.informativeText = stillUnsaved.map(\.displayName).joined(separator: ", ")
                alert.addButton(withTitle: String(localized: "Cancel"))
                alert.addButton(withTitle: String(localized: "Quit Anyway"))
                quit = alert.runModal() == .alertSecondButtonReturn
            }
            sender.reply(toApplicationShouldTerminate: quit)
        }
        return .terminateLater
    }
}
