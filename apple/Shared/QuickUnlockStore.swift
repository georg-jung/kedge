// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore
import LocalAuthentication
import Security

/// Where quick unlock keeps transformed keys (docs/architecture.md §4.2):
/// one per version of a database file, under the id of its KDF parameters.
/// Never the master password or the composite key. A protocol so tests can
/// use one in memory.
protocol QuickUnlockStore: Sendable {
    /// Whether a key for this id is stored and still valid. Asks for no
    /// Touch ID. Removes one that has expired.
    func hasKey(for kdfID: Data) async -> Bool
    /// The key, after Touch ID. nil if there is none (or it expired, and is
    /// removed), or the user cancelled.
    func key(for kdfID: Data, reason: String) async throws -> SecureBytes?
    /// Stores the key until `expiresAt` (or the Mac restarts), replacing one
    /// with the same id.
    func store(_ key: TransformedKey, expiresAt: Date) async throws
    func remove(kdfID: Data) async
    func removeAll() async
}

/// What is stored with a key, readable without Touch ID: when it was kept,
/// until when it may be used, and in which boot of the Mac. A restart, or a
/// clock set past the expiry or back before the key was kept, ends it.
struct QuickUnlockLease: Codable, Equatable, Sendable {
    var keptAt: Date
    var expiresAt: Date
    /// `kern.bootsessionuuid` when the key was stored.
    var bootSession: String

    func isValid(now: Date, bootSession current: String?) -> Bool {
        guard let current, !current.isEmpty else { return false }
        return keptAt <= now && now < expiresAt && bootSession == current
    }

    /// The format in the keychain item's generic attribute. Anything that
    /// doesn't decode counts as expired.
    var encoded: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    init(keptAt: Date, expiresAt: Date, bootSession: String) {
        self.keptAt = keptAt
        self.expiresAt = expiresAt
        self.bootSession = bootSession
    }

    init?(encoded: Data?) {
        guard let encoded, let lease = try? JSONDecoder().decode(Self.self, from: encoded) else { return nil }
        self = lease
    }

    /// Identifies this boot of the Mac: it changes on every restart and not
    /// when the clock is set. nil if it can't be read.
    static func currentBootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let uuid = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return uuid.isEmpty ? nil : uuid
    }
}

/// The Data Protection Keychain, in the app group's access group, so the
/// AutoFill extension can read what the app stores. Each key is readable
/// only with Touch ID, by the fingerprints enrolled when it was stored
/// (`.biometryCurrentSet`), only on this Mac and while it is unlocked. The
/// lease is in the item's generic attribute, which the access group protects
/// from other apps, and which can be read without Touch ID.
struct KeychainQuickUnlockStore: QuickUnlockStore {
    static let service = "Kedge Quick Unlock"

    let accessGroup: String
    var now: @Sendable () -> Date = { Date() }
    var bootSession: @Sendable () -> String? = { QuickUnlockLease.currentBootSession() }

    /// The store, if the build has an app group (signed with a team):
    /// otherwise there's no keychain access group to keep keys in.
    static func appGroup(bundle: Bundle = .main) -> KeychainQuickUnlockStore? {
        guard let group = AutoFillCache.groupIdentifier(
                  team: bundle.object(forInfoDictionaryKey: "KedgeTeamID") as? String,
                  suffix: bundle.object(forInfoDictionaryKey: "KedgeAppGroupSuffix") as? String)
        else { return nil }
        return KeychainQuickUnlockStore(accessGroup: group)
    }

    /// Touch ID is there and has fingerprints enrolled. Can change while
    /// Kedge runs: a Mac in clamshell mode, a keyboard with Touch ID plugged in.
    static func hasBiometry() -> Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    private static func account(_ kdfID: Data) -> String {
        kdfID.map { String(format: "%02x", $0) }.joined()
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private func query(_ kdfID: Data) -> [String: Any] {
        var query = baseQuery
        query[kSecAttrAccount as String] = Self.account(kdfID)
        return query
    }

    func hasKey(for kdfID: Data) async -> Bool {
        (try? await Self.offMain { lease(kdfID) != nil }) ?? false
    }

    /// The item's lease, without Touch ID; nil, and the item removed, if it
    /// is no longer valid.
    private func lease(_ kdfID: Data) -> QuickUnlockLease? {
        var request = query(kdfID)
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        // Attributes need no authentication: no Touch ID. (An LAContext that
        // doesn't allow interaction makes the keychain refuse even them.)
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any] else { return nil }
        guard let lease = QuickUnlockLease(encoded: attributes[kSecAttrGeneric as String] as? Data),
              lease.isValid(now: now(), bootSession: bootSession()) else {
            SecItemDelete(query(kdfID) as CFDictionary)
            return nil
        }
        return lease
    }

    func key(for kdfID: Data, reason: String) async throws -> SecureBytes? {
        // On a queue of its own: Touch ID waits for the user, and saves in
        // other windows mustn't wait with it. A key that comes back after
        // ⌘L is dropped: the unlock waiting for it is locked.
        try await Self.offMain(on: Self.touchIDQueue) {
            guard lease(kdfID) != nil else { return nil }
            var request = query(kdfID)
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            let context = LAContext()
            context.localizedReason = reason
            request[kSecUseAuthenticationContext as String] = context
            var result: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                // The keychain's buffer can't be wiped from here (resetting a
                // bridged Data zeroes a copy); it is freed right after.
                guard let data = result as? Data else { return nil }
                return SecureBytes(bytes: data)
            case errSecUserCanceled, errSecAuthFailed:
                return nil
            case errSecItemNotFound:
                // Fingerprints were added or removed since: `.biometryCurrentSet`
                // makes the key unreadable. Clear it away.
                SecItemDelete(query(kdfID) as CFDictionary)
                return nil
            default:
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        }
    }

    func store(_ key: TransformedKey, expiresAt: Date) async throws {
        guard let boot = bootSession() else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecNotAvailable))
        }
        let lease = QuickUnlockLease(keptAt: now(), expiresAt: expiresAt, bootSession: boot)
        try await Self.offMain {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .biometryCurrentSet, &error) else {
                throw error!.takeRetainedValue() as Error
            }
            // The keychain takes a Data: a copy that can't be wiped reliably
            // once it is in the dictionary. It is freed right after.
            let data = key.key.withUnsafeBytes { Data($0) }
            var item = query(key.kdfID)
            SecItemDelete(item as CFDictionary)
            item[kSecAttrAccessControl as String] = access
            item[kSecAttrGeneric as String] = lease.encoded
            item[kSecAttrLabel as String] = Self.service
            item[kSecValueData as String] = data
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
    }

    func remove(kdfID: Data) async {
        _ = try? await Self.offMain { SecItemDelete(query(kdfID) as CFDictionary) }
    }

    func removeAll() async {
        _ = try? await Self.offMain { SecItemDelete(baseQuery as CFDictionary) }
    }

    /// Keychain calls block, while Touch ID asks for seconds: never on the
    /// main thread or in the cooperative pool. One at a time, in the order
    /// asked: a removal (⌘L) isn't overtaken by an earlier store.
    private static let queue = DispatchQueue(label: "Kedge.QuickUnlock", qos: .userInitiated)
    private static let touchIDQueue = DispatchQueue(label: "Kedge.QuickUnlock.TouchID", qos: .userInitiated)

    private static func offMain<T: Sendable>(on queue: DispatchQueue = queue,
                                             _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}
