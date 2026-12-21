// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore
import Observation

/// The AutoFill extension's state: unlock the cached database, offer its
/// entries, hand out one credential. Kept out of the extension's views so it
/// can be tested (KedgeTests/AutoFillTests.swift); the app target compiles it
/// too, only for that.
@MainActor @Observable
final class AutoFillModel {
    enum Phase: Equatable {
        /// The app hasn't stored a database for AutoFill yet.
        case noDatabase
        case locked
        case unlocking
        case unlocked
    }

    struct Credential {
        let user: String
        let password: SecureBytes
    }

    private(set) var phase: Phase = .noDatabase
    private(set) var info: AutoFillCache.Info?
    private(set) var candidates: [AutoFillCandidate] = []
    private(set) var error: String?
    /// How long opening took (key derivation, decryption, parsing), and the
    /// KDF that ran. For the M2 measurements.
    private(set) var unlockDuration: Duration?
    private(set) var kdf: KdfInfo?
    var search = "" {
        didSet { keepSelectionVisible() }
    }
    var selection: AutoFillCandidate.ID?

    var visibleCandidates: [AutoFillCandidate] { AutoFillCandidates.filter(candidates, search: search) }

    /// The selected entry, if the search shows it. Only a visible entry can
    /// be filled.
    var selectedCandidate: AutoFillCandidate? {
        selection.flatMap(visibleCandidate(_:))
    }

    func visibleCandidate(_ id: AutoFillCandidate.ID) -> AutoFillCandidate? {
        visibleCandidates.first { $0.id == id }
    }

    private let cache: AutoFillCache?
    private let siteHosts: [String]
    private var session: DatabaseSession?

    /// `sites` are the service identifiers the system passed (URLs or domains).
    init(cache: AutoFillCache?, sites: [String]) {
        self.cache = cache
        self.siteHosts = sites.compactMap(AutoFillCandidates.host(of:))
    }

    func load() async {
        info = await cache?.info()
        phase = info == nil ? .noDatabase : .locked
    }

    func unlock(password: String) async {
        guard phase == .locked, let cache else { return }
        phase = .unlocking
        error = nil
        let clock = ContinuousClock()
        let start = clock.now
        do {
            guard let data = await cache.database() else {
                phase = .noDatabase
                return
            }
            let session = try await DatabaseSession.open(data, key: CompositeKey(password: password))
            unlockDuration = clock.now - start
            let snapshot = try await session.snapshot()
            kdf = snapshot.database.kdf
            candidates = AutoFillCandidates.make(from: snapshot, siteHosts: siteHosts)
            self.session = session
            phase = .unlocked
            keepSelectionVisible()
        } catch {
            self.error = error.localizedDescription
            phase = .locked
        }
    }

    /// Drops the session (and with it the key) once the request is done.
    func close() {
        session = nil
        candidates = []
        selection = nil
        phase = info == nil ? .noDatabase : .locked
    }

    /// When nothing visible is selected, selects the entry to offer. Return
    /// fills it, so without a search that's only one for the site: Return
    /// pressed once too often after unlocking must not send another site's
    /// password. A search is the user's choice; its first result will do.
    private func keepSelectionVisible() {
        guard selectedCandidate == nil else { return }
        let searching = !search.trimmingCharacters(in: .whitespaces).isEmpty
        selection = visibleCandidates.first { searching || $0.matchesSite }?.id
    }

    /// User name and password of a candidate, fetched from the engine only now.
    func credential(for candidate: AutoFillCandidate) async -> Credential? {
        guard let session else { return nil }
        do {
            let password = try await session.field(StandardField.password, of: candidate.id)
            // A protected user name isn't in the snapshot (KeePass's "protect user name").
            var user = candidate.userName
            if user.isEmpty, let fetched = try? await session.field(StandardField.userName, of: candidate.id) {
                user = fetched.utf8String()
            }
            return Credential(user: user, password: password)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }
}
