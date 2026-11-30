// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import Foundation

/// Shortcuts for the UI tests (KedgeUITests). Compiled into Debug builds only
/// and active only with `-KedgeUITesting YES`:
///
/// - `-KedgeUITestOpen <path>` opens that database at launch, without the
///   Open panel.
/// - `KEDGE_UITEST_PASSWORD` (environment) unlocks it with that password.
///
/// Most tests start in the unlocked browser this way. One test still opens
/// and unlocks the way a user does.
@MainActor
enum UITestHooks {
    static var isActive: Bool { UserDefaults.standard.bool(forKey: "KedgeUITesting") }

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
