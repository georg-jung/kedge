// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore

/// How long Touch ID can unlock a database after its master key was last
/// entered (Settings). Off unless chosen. Stored as a fixed name; anything
/// else stored counts as off.
enum QuickUnlockTimeout: String, CaseIterable, Identifiable {
    case off
    case oneHour = "1h"
    case eightHours = "8h"
    case oneDay = "1d"
    case oneWeek = "7d"

    static let defaultsKey = "quickUnlock"
    static let standard = QuickUnlockTimeout.off

    var id: Self { self }

    /// nil for off.
    var duration: TimeInterval? {
        switch self {
        case .off: nil
        case .oneHour: 60 * 60
        case .eightHours: 8 * 60 * 60
        case .oneDay: 24 * 60 * 60
        case .oneWeek: 7 * 24 * 60 * 60
        }
    }

    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .oneHour: String(localized: "For 1 Hour")
        case .eightHours: String(localized: "For 8 Hours")
        case .oneDay: String(localized: "For 1 Day")
        case .oneWeek: String(localized: "For 1 Week")
        }
    }

    static func stored(in defaults: UserDefaults) -> QuickUnlockTimeout {
        defaults.string(forKey: defaultsKey).flatMap(QuickUnlockTimeout.init) ?? standard
    }
}

/// Quick unlock with Touch ID (docs/architecture.md §4.2): after a database
/// is unlocked with its master key, its transformed key is kept in the
/// keychain behind Touch ID, until the time set in Settings has passed since
/// then, the Mac restarts, or Lock All (⌘L). Touch ID then opens that
/// version of the file read-only; editing asks for the master key again.
@MainActor
final class QuickUnlock {
    static let shared = QuickUnlock(store: defaultStore(), timeout: { QuickUnlockTimeout.stored(in: .standard) },
                                    hasBiometry: KeychainQuickUnlockStore.hasBiometry)

    /// nil if this build can't keep keys behind Touch ID.
    let store: (any QuickUnlockStore)?
    private let timeout: () -> QuickUnlockTimeout
    private let now: () -> Date
    private let hasBiometry: () -> Bool

    /// Tests pass their own store, setting and time.
    init(store: (any QuickUnlockStore)?, timeout: @escaping () -> QuickUnlockTimeout,
         now: @escaping () -> Date = { Date() }, hasBiometry: @escaping () -> Bool = { true }) {
        self.store = store
        self.timeout = timeout
        self.now = now
        self.hasBiometry = hasBiometry
    }

    /// Touch ID can be used now: asked each time, since it can come and go
    /// (clamshell mode). Keys are kept regardless, for when it's back.
    var isSupported: Bool { store != nil && hasBiometry() }
    /// Settings offers the choice whenever keys can be kept, also while Touch
    /// ID is away: otherwise it couldn't be turned off then.
    var canBeChosen: Bool { store != nil }
    var isEnabled: Bool { isSupported && timeout().duration != nil }

    /// When a database's master key was entered, and whether quick unlock
    /// was ended for all databases since (`forgetAll`).
    struct MasterKeyEntry {
        let date: Date
        fileprivate let epoch: Int
    }

    /// Bumped by `forgetAll`: keys of master keys entered before it aren't kept.
    private var epoch = 0

    func masterKeyEntered() -> MasterKeyEntry { MasterKeyEntry(date: now(), epoch: epoch) }

    /// Whether keys for this master key may still be kept: quick unlock
    /// wasn't ended since it was entered.
    func isCurrent(_ entry: MasterKeyEntry) -> Bool { entry.epoch == epoch }

    /// Until when a key kept for this master key works, by the current
    /// setting; nil if off, already past, or ended since.
    func expiry(for entry: MasterKeyEntry) -> Date? {
        guard store != nil, isCurrent(entry), let duration = timeout().duration else { return nil }
        let expiry = entry.date.addingTimeInterval(duration)
        return expiry > now() ? expiry : nil
    }

    /// Ends quick unlock for every database until its master key is entered
    /// again: Lock All (⌘L), and any change of the setting. Also for a key
    /// being kept right now, e.g. after a save that was still running.
    func forgetAll() async {
        epoch &+= 1
        await store?.removeAll()
    }

    private static func defaultStore() -> (any QuickUnlockStore)? {
        #if DEBUG
        // UI and unit tests use throwaway databases; keep them out of the
        // user's keychain. (Unit tests run in the app and read its settings.)
        if UITestHooks.isActive || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        #endif
        return KeychainQuickUnlockStore.appGroup()
    }
}
