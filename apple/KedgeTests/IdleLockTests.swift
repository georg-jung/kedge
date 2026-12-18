// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI
import Testing
@testable import Kedge

/// The setting: an explicit choice is kept, anything else locks.
@MainActor @Suite struct IdleTimeoutTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "app.kedge.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    /// What the Settings window shows for the same store.
    private func shown(_ defaults: UserDefaults) -> IdleTimeout {
        AppStorage(wrappedValue: IdleTimeout.standard, IdleTimeout.defaultsKey, store: defaults).wrappedValue
    }

    @Test func everyChoiceIsReadBack() {
        withDefaults { defaults in
            for timeout in IdleTimeout.allCases {
                defaults.set(timeout.rawValue, forKey: IdleTimeout.defaultsKey)
                #expect(IdleTimeout.stored(in: defaults) == timeout && shown(defaults) == timeout)
            }
        }
    }

    /// Missing or not one of the choices: the standard time, never "never".
    /// The window shows the same, so it doesn't claim something else.
    @Test func anythingElseFallsBackToLocking() {
        #expect(IdleTimeout.standard.duration != nil)
        withDefaults { defaults in
            #expect(IdleTimeout.stored(in: defaults) == .standard && shown(defaults) == .standard)
            for garbage: Any in ["", "0", "Never", "15", 0, -1, 60, false, Data(), ["never"]] {
                defaults.set(garbage, forKey: IdleTimeout.defaultsKey)
                #expect(IdleTimeout.stored(in: defaults) == .standard, "\(garbage)")
                #expect(shown(defaults) == .standard, "\(garbage)")
            }
        }
    }

    @Test func onlyNeverHasNoDuration() {
        for timeout in IdleTimeout.allCases {
            #expect((timeout.duration == nil) == (timeout == .never))
            #expect(timeout.duration.map { $0 >= .seconds(60) } ?? true)
        }
    }
}

/// When the databases lock, with the time and the Mac's input made up. The
/// real timers are set for minutes, so they don't fire during a test; the
/// tests call `check()`, as the timer does.
@MainActor @Suite(.timeLimit(.minutes(1))) struct IdleLockTests {
    @MainActor private final class World {
        var timeout: Duration? = .seconds(300)
        var documents: [DatabaseDocument] = []
        var time = ContinuousClock.now
        var lastInput = ContinuousClock.now
        private(set) lazy var lock = IdleLock(timeout: { [unowned self] in timeout },
                                              documents: { [unowned self] in documents },
                                              systemIdle: { [unowned self] in time - lastInput },
                                              now: { [unowned self] in time })

        func pass(_ seconds: Int) { time += .seconds(seconds) }
        func input() { lastInput = time }
    }

    private static let password = "correct horse"

    /// An unlocked document in `world`, which is told about the unlock.
    private func unlocked(in world: World) async throws -> (DatabaseDocument, MemorySource) {
        let data = try await DatabaseSession.create(
            key: CompositeKey(password: Self.password),
            options: CreateOptions(name: "Idle", kdf: .aes, aesRounds: 1000)).save()
        let source = MemorySource(data)
        let document = DatabaseDocument(source: source, name: "Idle")
        document.idleLock = world.lock
        world.documents.append(document)
        await document.unlock(password: Self.password, keyFileURL: nil)
        try #require(document.phase == .unlocked, "\(document.error ?? "")")
        return (document, source)
    }

    /// A world whose app is active, with one unlocked document.
    private func activeWorld() async throws -> (World, DatabaseDocument, MemorySource) {
        let world = World()
        world.lock.appBecameActive()
        world.input()
        let (document, source) = try await unlocked(in: world)
        return (world, document, source)
    }

    @Test func locksOnceUnusedForTheWholeTime() async throws {
        let (world, document, _) = try await activeWorld()
        #expect(world.lock.timerDelay == .seconds(300)) // set by the unlock
        world.pass(299)
        world.lock.check()
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(1))
        world.pass(1)
        world.lock.check()
        #expect(document.phase == .locked && !document.hasSession)
        #expect(world.lock.timerDelay == nil) // nothing left to lock, no timer
    }

    /// Input while Kedge is active starts the time anew; the timer is set
    /// again only when it fires.
    @Test func inputWhileActiveCountsAsUse() async throws {
        let (world, document, _) = try await activeWorld()
        world.pass(200)
        world.input()
        world.pass(100)
        world.lock.check()
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(200))
    }

    /// Working in another app isn't using Kedge.
    @Test func inputInOtherAppsDoesNotCount() async throws {
        let (world, document, _) = try await activeWorld()
        world.pass(100)
        world.input()
        world.lock.appResignedActive()
        #expect(world.lock.timerDelay == .seconds(300))
        world.pass(300)
        world.input()
        world.lock.check()
        #expect(document.phase == .locked)
    }

    /// Another app coming to the front by itself isn't use either: the time
    /// already unused still counts, however often it happens.
    @Test func losingFocusDoesNotStartTheTimeAnew() async throws {
        let (world, document, _) = try await activeWorld()
        world.pass(200)
        world.lock.appResignedActive()
        #expect(world.lock.timerDelay == .seconds(100))
        world.pass(50)
        world.lock.appBecameActive()
        world.pass(40)
        world.lock.appResignedActive()
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(10))
        world.pass(10)
        world.lock.check()
        #expect(document.phase == .locked)
    }

    /// Nor does it call off a lock that is due already (a late timer).
    @Test func losingFocusWhenTheLockIsDueLocks() async throws {
        let (world, document, _) = try await activeWorld()
        world.pass(301)
        world.lock.appResignedActive()
        #expect(document.phase == .locked)
    }

    /// Coming back in time counts as use; too late, with the timer late too
    /// (App Nap), locks before anything is shown.
    @Test func comingBackLocksOnlyWhenItIsTooLate() async throws {
        let (world, document, _) = try await activeWorld()
        world.lock.appResignedActive()
        world.pass(299)
        world.input()
        world.lock.appBecameActive()
        #expect(document.phase == .unlocked)
        world.pass(200)
        world.lock.check() // 499 s after leaving, 200 s after coming back
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(100))

        world.lock.appResignedActive()
        world.pass(301)
        world.input()
        world.lock.appBecameActive()
        #expect(document.phase == .locked)
    }

    /// A slow unlock isn't undone at once, however long ago the last input
    /// was, whether or not Kedge is still the active app.
    @Test(arguments: [true, false]) func unlockingCountsAsUse(active: Bool) async throws {
        let world = World()
        if active { world.lock.appBecameActive() } else { world.lock.appResignedActive() }
        world.pass(1000)
        let (document, _) = try await unlocked(in: world)
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(300))
    }

    @Test func neverSetsNoTimerAndAChangeAppliesAtOnce() async throws {
        let world = World()
        world.timeout = nil
        world.lock.appBecameActive()
        let (document, _) = try await unlocked(in: world)
        world.pass(100_000)
        world.lock.check()
        #expect(document.phase == .unlocked && world.lock.timerDelay == nil)

        world.input() // choosing it in Settings
        world.timeout = .seconds(60)
        world.lock.check()
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(60))

        world.timeout = nil
        world.lock.check()
        #expect(world.lock.timerDelay == nil)
    }

    @Test func noTimerWhileEverythingIsLocked() async throws {
        let (world, first, _) = try await activeWorld()
        let (second, _) = try await unlocked(in: world)
        first.lock()
        #expect(world.lock.timerDelay != nil)
        second.lock()
        #expect(world.lock.timerDelay == nil)
    }

    /// The app delegate reports both switches.
    @Test func theAppDelegateReportsSwitchingApps() async throws {
        let (world, document, _) = try await activeWorld()
        let delegate = AppDelegate()
        delegate.idleLock = world.lock
        world.pass(10)
        world.input()
        delegate.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
        world.pass(100)
        world.input() // in the other app
        world.lock.check()
        #expect(world.lock.timerDelay == .seconds(200))
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        world.lock.check()
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(300))
    }

    /// Changes that can't be saved aren't lost: the database stays unlocked,
    /// and is tried again after the same time, by when it may be saved.
    @Test func unsavedChangesStayAndAreTriedAgain() async throws {
        let (world, document, source) = try await activeWorld()
        source.failNextWrite(with: CocoaError(.fileWriteOutOfSpace))
        let root = try #require(document.snapshot).rootGroup
        await document.apply(.addGroup(parent: root, name: "Unsaved"))
        try #require(document.needsAttention)
        world.pass(300)
        world.lock.check()
        #expect(document.phase == .unlocked && document.hasUnsavedChanges)
        #expect(world.lock.timerDelay == .seconds(300))
        // Not again on the next switch of apps, which would now save and
        // lock: the time starts anew with the failed try.
        world.pass(10)
        world.lock.appResignedActive()
        world.lock.appBecameActive()
        #expect(document.phase == .unlocked && world.lock.timerDelay == .seconds(290))

        await document.retrySave()
        #expect(document.phase == .unlocked && !document.hasUnsavedChanges)
        world.pass(300)
        world.lock.check()
        #expect(document.phase == .locked)
    }

    /// The timer itself, with a time short enough to wait for.
    @Test func theTimerLocks() async throws {
        let world = World()
        world.timeout = nil
        let (document, _) = try await unlocked(in: world)
        let lock = IdleLock(timeout: { .milliseconds(50) }, documents: { world.documents })
        defer { withExtendedLifetime(lock) {} } // its timer doesn't keep it
        lock.databaseUnlocked()
        #expect(document.phase == .unlocked)
        let deadline = ContinuousClock.now + .seconds(20)
        while document.phase != .locked, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(document.phase == .locked)
    }

    /// The Mac's own idle time can be read, and it passes.
    @Test func theMacsIdleTimeIsReadable() {
        #expect(IdleLock.timeSinceLastInput() >= .zero)
    }

    /// A reading that isn't a time is no input, not a trap or "just now".
    @Test func anIdleReadingThatIsntATimeCountsAsNoInput() {
        #expect(IdleLock.idleTime(seconds: 12.5) == .milliseconds(12_500))
        for reading in [Double.nan, .infinity, -.infinity, -1] {
            #expect(IdleLock.idleTime(seconds: reading) > .seconds(365 * 24 * 60 * 60), "\(reading)")
        }
    }

    /// A timer set while a database was still unlocking doesn't outlive an
    /// unlock that fails.
    @Test func noTimerAfterAFailedUnlock() async throws {
        let world = World()
        world.lock.appBecameActive()
        let data = try await DatabaseSession.create(
            key: CompositeKey(password: Self.password),
            options: CreateOptions(name: "Idle", kdf: .aes, aesRounds: 1000)).save()
        let document = DatabaseDocument(source: MemorySource(data), name: "Idle")
        document.idleLock = world.lock
        world.documents.append(document)
        let unlocking = Task { await document.unlock(password: "wrong", keyFileURL: nil) }
        for _ in 0..<100 where document.phase != .unlocking { await Task.yield() }
        try #require(document.phase == .unlocking)
        world.lock.check()
        await unlocking.value
        #expect(document.phase == .locked && world.lock.timerDelay == nil)
    }
}
