// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore
import Observation

/// Runs the SSH agent while it is turned on in Settings.
@MainActor @Observable
final class SSHAgentService {
    static let shared = SSHAgentService()
    static let enabledKey = "sshAgent"

    private(set) var socket: SSHAgentSocket?
    /// Why the agent isn't running although it is turned on.
    private(set) var error: String?
    private let socketURL: URL?
    private let keys: DatabaseKeys

    init(socketURL: URL? = defaultSocketURL(), keys: DatabaseKeys = DatabaseKeys()) {
        self.socketURL = socketURL
        self.keys = keys
    }

    /// Starts or stops the agent to match the setting.
    func update(defaults: UserDefaults = .standard) {
        guard defaults.bool(forKey: Self.enabledKey) else {
            stop()
            return
        }
        guard socket == nil else { return }
        do {
            guard let url = socketURL else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            socket = try SSHAgentSocket(path: url.path, agent: SSHAgent(keys: keys))
            error = nil
        } catch POSIXError.EADDRINUSE {
            error = String(localized: "Another copy of Kedge offers SSH keys already.")
        } catch {
            self.error = error.localizedDescription
        }
    }

    func stop() {
        socket?.stop()
        socket = nil
        error = nil
    }

    /// In the app group container, whose path is short and stays the same;
    /// in builds without an app group (no team), the app's own container.
    nonisolated static func defaultSocketURL() -> URL? {
        let directory = AutoFillCache.appGroupContainer()
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Kedge", isDirectory: true)
        return directory?.appendingPathComponent("ssh-agent.sock")
    }
}

/// The keys of the open databases that are unlocked, by database name. A key
/// in several of them is offered once.
struct DatabaseKeys: Sendable {
    var documents: @MainActor @Sendable () -> [DatabaseDocument] = {
        DatabaseDocument.openDocuments.values.sorted { $0.displayName < $1.displayName }
    }

    @MainActor
    func list() async -> [DatabaseDocument.SSHKey] { await offered().map(\.key) }

    /// Signs with the key that has this public key, if it is offered.
    func sign(_ data: Data, publicKey: Data, flags: UInt32) async throws -> Data {
        guard let offered = await offered().first(where: { $0.key.publicKey == publicKey }),
              let material = await offered.document.sshKeyMaterial(offered.key)
        else { throw SSHKeyError.unsupported("a key Kedge doesn't offer") }
        // Off the main actor: decrypting can take a moment (bcrypt_pbkdf).
        let privateKey = try material.file.withData { try OpenSSHKey.privateKey(of: $0, passphrase: material.passphrase) }
        let signature = try privateKey.signature(for: data, flags: flags)
        // Locked meanwhile: no signature.
        guard await offered.document.offers(offered.key) else { throw SSHKeyError.unsupported("a key Kedge doesn't offer") }
        return signature
    }

    @MainActor
    private func offered() async -> [(document: DatabaseDocument, key: DatabaseDocument.SSHKey)] {
        var result: [(document: DatabaseDocument, key: DatabaseDocument.SSHKey)] = []
        for document in documents() {
            for key in await document.sshKeys() where !result.contains(where: { $0.key.publicKey == key.publicKey }) {
                result.append((document, key))
            }
        }
        return result
    }
}
