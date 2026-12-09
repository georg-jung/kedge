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
    /// Not its Application Support: with a long user name that is too long
    /// for a socket.
    nonisolated static func defaultSocketURL() -> URL? {
        let directory = AutoFillCache.appGroupContainer()
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Kedge", isDirectory: true)
        return directory.appendingPathComponent("ssh-agent.sock")
    }
}

/// The keys of the open databases that are unlocked, by database name. A key
/// in several of them is offered once.
struct DatabaseKeys: Sendable {
    var documents: @MainActor @Sendable () -> [DatabaseDocument] = {
        DatabaseDocument.openDocuments.values.sorted { $0.displayName < $1.displayName }
    }

    @MainActor
    func list() async -> [DatabaseDocument.SSHKey] {
        var seen = Set<Data>()
        var keys: [DatabaseDocument.SSHKey] = []
        for document in documents() {
            keys += await document.sshKeys().filter { seen.insert($0.publicKey).inserted }
        }
        return keys
    }

    /// Signs with the key that has this public key, if it is offered, and
    /// if it is still offered once the signature is made (not locked,
    /// paused, moved to the recycle bin or changed meanwhile).
    func sign(_ data: Data, publicKey: Data, flags: UInt32) async throws -> Data {
        let notOffered = SSHKeyError.unsupported("a key Kedge doesn't offer")
        guard let found = await offered(publicKey),
              let material = await found.document.sshKeyMaterial(found.key)
        else { throw notOffered }
        // Off the main actor: decrypting can take a moment (bcrypt_pbkdf).
        let privateKey = try material.file.withData { try OpenSSHKey.privateKey(of: $0, passphrase: material.passphrase) }
        // The attachment may have been replaced since it was listed.
        guard privateKey.publicKey == publicKey else { throw notOffered }
        let signature = try privateKey.signature(for: data, flags: flags)
        guard await offered(publicKey) != nil else { throw notOffered }
        return signature
    }

    @MainActor
    private func offered(_ publicKey: Data) async -> (document: DatabaseDocument, key: DatabaseDocument.SSHKey)? {
        for document in documents() {
            if let key = await document.sshKeys(matching: publicKey).first { return (document, key) }
        }
        return nil
    }
}
