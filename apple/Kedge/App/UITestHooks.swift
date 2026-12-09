// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import AppKit

/// Shortcuts for the UI tests (KedgeUITests). Compiled into Debug builds only
/// and active only with `-KedgeUITesting YES`:
///
/// - `-KedgeUITestOpen <path>` opens that database at launch, without the
///   Open panel.
/// - `KEDGE_UITEST_PASSWORD` (environment) unlocks it with that password.
/// - `-KedgeUITestAppearance light|dark` sets the app's appearance,
///   whatever the Mac's (the screenshots take both).
///
/// Most tests start in the unlocked browser this way. One test still opens
/// and unlocks the way a user does.
@MainActor
enum UITestHooks {
    static var isActive: Bool { UserDefaults.standard.bool(forKey: "KedgeUITesting") }

    /// Call once at launch.
    static func applyAppearance() {
        guard isActive else { return }
        switch UserDefaults.standard.string(forKey: "KedgeUITestAppearance") {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
    }

    private static var databaseTaken = false
    private static var passwordTaken = false

    /// The database to open at launch, once.
    static func takeDatabaseToOpen() -> URL? {
        guard isActive, !databaseTaken, let path = UserDefaults.standard.string(forKey: "KedgeUITestOpen") else { return nil }
        databaseTaken = true
        return URL(fileURLWithPath: path)
    }

    /// The password for the first unlock, once.
    static func takePassword() -> String? {
        guard isActive, !passwordTaken, let password = ProcessInfo.processInfo.environment["KEDGE_UITEST_PASSWORD"] else { return nil }
        passwordTaken = true
        return password
    }
}
#endif
