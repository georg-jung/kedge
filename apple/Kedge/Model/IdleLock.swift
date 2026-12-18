// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit

/// How long Kedge may go unused before its databases lock (Settings). Stored
/// as a fixed name, not a number: a missing number reads as 0, which could
/// pass for "never".
enum IdleTimeout: String, CaseIterable, Identifiable {
    case oneMinute = "1min"
    case fiveMinutes = "5min"
    case fifteenMinutes = "15min"
    case thirtyMinutes = "30min"
    case oneHour = "1h"
    case fourHours = "4h"
    case never

    static let defaultsKey = "idleLock"
    /// Also used when what is stored isn't one of the names: only an explicit
    /// `never` turns the lock off.
    static let standard = IdleTimeout.fifteenMinutes

    var id: Self { self }

    /// nil for never.
    var duration: Duration? {
        switch self {
        case .oneMinute: .seconds(60)
        case .fiveMinutes: .seconds(5 * 60)
        case .fifteenMinutes: .seconds(15 * 60)
        case .thirtyMinutes: .seconds(30 * 60)
        case .oneHour: .seconds(60 * 60)
        case .fourHours: .seconds(4 * 60 * 60)
        case .never: nil
        }
    }

    var title: String {
        switch self {
        case .oneMinute: String(localized: "1 Minute")
        case .fiveMinutes: String(localized: "5 Minutes")
        case .fifteenMinutes: String(localized: "15 Minutes")
        case .thirtyMinutes: String(localized: "30 Minutes")
        case .oneHour: String(localized: "1 Hour")
        case .fourHours: String(localized: "4 Hours")
        case .never: String(localized: "Never")
        }
    }

    static func stored(in defaults: UserDefaults) -> IdleTimeout {
        defaults.string(forKey: defaultsKey).flatMap(IdleTimeout.init) ?? standard
    }
}

/// Locks all databases when Kedge hasn't been used for the time set in
/// Settings. While Kedge is the active app, any input on the Mac counts as
/// using it (so VoiceOver's commands, menus and Open panels do, too); while
/// another app is, nothing does. Unlocking a database always counts.
///
/// No polling: one timer, only while a database is unlocked, set for the
/// earliest moment the lock can be due. If Kedge was used meanwhile, it is
/// set again for the time left.
@MainActor
final class IdleLock {
    static let shared = IdleLock(timeout: {
        #if DEBUG
        if let timeout = UITestHooks.idleTimeout { return timeout }
        #endif
        return IdleTimeout.stored(in: .standard).duration
    })

    private let timeout: () -> Duration?
    private let documents: () -> [DatabaseDocument]
    private let systemIdle: () -> Duration
    private let now: () -> ContinuousClock.Instant

    /// Whether Kedge is the active app, as far as it was told.
    private var isActive = false
    /// The last use known for sure. While Kedge is active, the Mac's last
    /// input can be a later one.
    private var lastUse: ContinuousClock.Instant
    private var timer: (any DispatchSourceTimer)?
    /// How long the running timer was set for; nil if none runs. For tests.
    private(set) var timerDelay: Duration?

    /// Tests pass their own settings, documents, input and time.
    init(timeout: @escaping () -> Duration?,
         documents: @escaping () -> [DatabaseDocument] = { Array(DatabaseDocument.openDocuments.values) },
         systemIdle: @escaping () -> Duration = IdleLock.timeSinceLastInput,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.timeout = timeout
        self.documents = documents
        self.systemIdle = systemIdle
        self.now = now
        lastUse = now()
    }

    /// Locks if that is due, else sets the timer for when it can be. Call it
    /// when the setting changes.
    func check() {
        stopTimer()
        guard let timeout = timeout(), anyUnlocked else { return }
        var remaining = timeout - unused
        if remaining <= .zero {
            DatabaseDocument.lockAll(documents())
            // What couldn't lock (a save failed, an editor is open) is
            // tried again after the same time, not on the next switch of apps.
            guard anyUnlocked else { return }
            lastUse = now()
            remaining = timeout
        }
        startTimer(remaining)
    }

    func databaseUnlocked() {
        lastUse = now()
        check()
    }

    func databaseLocked() {
        if !anyUnlocked { stopTimer() }
    }

    /// Losing focus isn't use: another app can come to the front by itself.
    func appResignedActive() {
        lastUse = now() - unused
        isActive = false
        check()
    }

    /// Checks before coming back counts as use: the timer may be late.
    func appBecameActive() {
        check()
        isActive = true
    }

    /// How long Kedge hasn't been used.
    private var unused: Duration {
        let sinceLastUse = now() - lastUse
        return isActive ? min(sinceLastUse, systemIdle()) : sinceLastUse
    }

    /// Unlocked, not unlocking: an unlock that fails sets the phase back
    /// without locking, and an unlock that succeeds reports itself.
    private var anyUnlocked: Bool { documents().contains { $0.phase == .unlocked } }

    /// Strict: App Nap could otherwise delay the timer while Kedge is in the
    /// background, which is when it matters most.
    private func startTimer(_ delay: Duration) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.check() } }
        timer.schedule(deadline: .now() + delay / .seconds(1), leeway: .milliseconds(500))
        timer.activate()
        self.timer = timer
        timerDelay = delay
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        timerDelay = nil
    }

    /// Since the last keyboard, mouse or trackpad input to any app, remote
    /// control included. Needs no permission, also in the sandbox.
    nonisolated static func timeSinceLastInput() -> Duration {
        let anyInput = CGEventType(rawValue: ~0)! // kCGAnyInputEventType, which Swift doesn't import
        return idleTime(seconds: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput))
    }

    /// A reading that isn't a time (not finite, or negative) counts as no
    /// input at all, so only the use Kedge knows of counts: it can lock, not
    /// stay unlocked. `Duration.seconds` would trap on a value that isn't
    /// finite.
    nonisolated static func idleTime(seconds: Double) -> Duration {
        seconds.isFinite && seconds >= 0 ? .seconds(seconds) : .seconds(Int64.max)
    }
}
