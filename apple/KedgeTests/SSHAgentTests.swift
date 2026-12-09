// SPDX-License-Identifier: GPL-2.0-or-later
//
// The SSH agent with OpenSSH as the oracle: keys made by ssh-keygen, stored
// in a database as KeePassXC and KeeAgent store them, listed through the
// agent's socket by ssh-add, and signatures made through it checked by
// ssh-keygen -Y verify.
import Foundation
import KedgeCore
import Testing
@testable import Kedge

private let password = "correct horse"
private let fastKdf = CreateOptions(name: "Keys", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)

private struct ToolFailed: Error, CustomStringConvertible {
    var description: String
}

/// Runs /usr/bin/`tool` on a thread of its own: the agent it talks to may
/// need the main actor meanwhile.
@discardableResult
private func run(_ tool: String, _ arguments: [String], socket: String? = nil, input: URL? = nil) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/\(tool)")
                process.arguments = arguments
                var environment = ProcessInfo.processInfo.environment
                environment["SSH_AUTH_SOCK"] = socket
                process.environment = environment
                let output = Pipe(), errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                process.standardInput = try input.map(FileHandle.init(forReadingFrom:)) ?? FileHandle.nullDevice
                try process.run()
                let out = output.fileHandleForReading.readDataToEndOfFile()
                let err = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    throw ToolFailed(description: "\(tool) \(arguments): \(String(decoding: err, as: UTF8.self))")
                }
                return String(decoding: out, as: UTF8.self)
            })
        }
    }
}

/// A key made by ssh-keygen.
private struct GeneratedKey {
    var file: Data
    /// The line of `.pub` without the comment: "type base64".
    var publicLine: String
    var publicKey: Data { Data(base64Encoded: String(publicLine.split(separator: " ")[1]))! }
}

private func temporaryDirectory() throws -> URL {
    // Short: a socket's path has at most 103 bytes.
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(String(UUID().uuidString.prefix(8)))
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// `type` and `bits` as ssh-keygen's -t and -b. Few KDF rounds: Debug builds
/// derive the key slowly.
private func generateKey(_ type: String, bits: Int? = nil, passphrase: String = "", cipher: String? = nil,
                         in dir: URL) async throws -> GeneratedKey {
    let path = dir.appendingPathComponent(UUID().uuidString).path
    try await run("ssh-keygen", ["-q", "-t", type, "-N", passphrase, "-a", "2", "-C", "made by ssh-keygen", "-f", path]
                  + (bits.map { ["-b", "\($0)"] } ?? []) + (cipher.map { ["-Z", $0] } ?? []))
    let publicLine = try String(contentsOfFile: path + ".pub", encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ")
    return GeneratedKey(file: try Data(contentsOf: URL(fileURLWithPath: path)), publicLine: publicLine)
}

/// KeeAgent's settings as KeePassXC writes them.
private func keeAgentSettings(attachment: String, addAtOpen: Bool = true, confirm: Bool = false,
                              selectedType: String = "attachment") -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <EntrySettings xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <AllowUseOfSshKey>true</AllowUseOfSshKey>
      <AddAtDatabaseOpen>\(addAtOpen)</AddAtDatabaseOpen>
      <RemoveAtDatabaseClose>true</RemoveAtDatabaseClose>
      <UseConfirmConstraintWhenAdding>\(confirm)</UseConfirmConstraintWhenAdding>
      <UseLifetimeConstraintWhenAdding>false</UseLifetimeConstraintWhenAdding>
      <LifetimeConstraintDuration>600</LifetimeConstraintDuration>
      <Location>
        <SelectedType>\(selectedType)</SelectedType>
        <AttachmentName>\(attachment)</AttachmentName>
        <SaveAttachmentToTempFile>false</SaveAttachmentToTempFile>
        <FileName />
      </Location>
    </EntrySettings>
    """
}

/// Offers no keys.
private let noKeys = DatabaseKeys(documents: { [] })

/// A client of the agent's socket, one request at a time.
private final class AgentClient: @unchecked Sendable {
    private let fd = socket(AF_UNIX, SOCK_STREAM, 0)

    init(path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 10, tv_usec: 0) // no test waits for ever
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close(fd) }

    /// The type of the reply, or nil if the agent closed the connection.
    /// Waits off the main actor, where the agent prepares its replies.
    func request(_ message: [UInt8]) async -> UInt8? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [fd] in
                let framed = [0, 0, 0, UInt8(message.count)] + message
                var length = [UInt8](repeating: 0, count: 4)
                guard write(fd, framed, framed.count) == framed.count,
                      recv(fd, &length, 4, MSG_WAITALL) == 4
                else { return continuation.resume(returning: nil) }
                var reply = [UInt8](repeating: 0, count: length.reduce(0) { $0 << 8 | Int($1) })
                let complete = !reply.isEmpty && recv(fd, &reply, reply.count, MSG_WAITALL) == reply.count
                continuation.resume(returning: complete ? reply[0] : nil)
            }
        }
    }

    /// Whether the agent closed the connection, without a request.
    func isClosed() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [fd] in
                var byte: UInt8 = 0
                continuation.resume(returning: recv(fd, &byte, 1, 0) == 0)
            }
        }
    }
}

@Suite(.timeLimit(.minutes(3))) struct SSHKeyTests {
    @Test(arguments: [("ed25519", nil), ("ecdsa", 256), ("ecdsa", 384), ("ecdsa", 521), ("rsa", 2048)] as [(String, Int?)])
    func keyFromSSHKeygenOpensWithItsPassphrase(type: String, bits: Int?) async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // AES-256-CTR, ssh-keygen's default, and AES-256-CBC, its default before OpenSSH 7.6.
        for (passphrase, cipher) in [("", nil), ("secret passphrase", nil), ("secret passphrase", "aes256-cbc")] {
            let key = try await generateKey(type, bits: bits, passphrase: passphrase, cipher: cipher, in: dir)
            // The public key is readable without the passphrase.
            #expect(try OpenSSHKey.publicKey(of: key.file) == key.publicKey)
            let privateKey = try OpenSSHKey.privateKey(of: key.file, passphrase: SecureBytes(passphrase))
            #expect(privateKey.publicKey == key.publicKey)
            if !passphrase.isEmpty {
                #expect(throws: SSHKeyError.passphrase) { try OpenSSHKey.privateKey(of: key.file, passphrase: SecureBytes("wrong")) }
                #expect(throws: SSHKeyError.passphrase) { try OpenSSHKey.privateKey(of: key.file, passphrase: nil) }
            }
        }
    }

    /// The hash of an RSA signature follows the request's flags.
    @Test func rsaSignatureAlgorithmFollowsTheFlags() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = try OpenSSHKey.privateKey(of: try await generateKey("rsa", bits: 2048, in: dir).file, passphrase: nil)
        for (flags, name) in [(0, "ssh-rsa"), (SSHPrivateKey.rsaSHA256, "rsa-sha2-256"), (SSHPrivateKey.rsaSHA512, "rsa-sha2-512")] {
            var r = SSHReader(try key.signature(for: Data("data".utf8), flags: UInt32(flags)))
            #expect(try r.text() == name)
            #expect(try r.string().count == 256)
        }
    }

    @Test func otherFilesAreNotKeys() throws {
        #expect(throws: SSHKeyError.format) { try OpenSSHKey.publicKey(of: Data("not a key".utf8)) }
        #expect(throws: SSHKeyError.format) {
            try OpenSSHKey.publicKey(of: Data("-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n".utf8))
        }
    }

    /// As OpenBSD's bcrypt_pbkdf (values from pyca/bcrypt), also for a
    /// length that leaves the last block short.
    @Test func bcryptPBKDFAsOpenBSD() {
        func kdf(_ count: Int) -> String {
            Array("pw".utf8).withUnsafeBytes { bcryptPBKDF(password: $0, salt: Array("salt".utf8), rounds: 2, count: count) }
                .map { String(format: "%02x", $0) }.joined()
        }
        #expect(kdf(48) == "110cfb1da4e8c56f3c71d08b332ecad302536eaa2824719bf42e8221fe4f1d26cc7df3c410acacab2d6c1547857eb666")
        #expect(kdf(67) == "110c63fb1df1a4e82ac56f613c7111d08b33332e6bcad3fe0253e56eaaba282423719bb6f42edf8221c2fe4fc01d26d4cc7df4f3c4da10ac0facab482d6cf01547c485")
    }

    /// Padding other than OpenSSH's (1, 2, 3, …) is a damaged file.
    @Test func damagedPaddingIsNoKey() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = try await generateKey("ed25519", in: dir) // 3 bytes of padding
        #expect(throws: Never.self) { try OpenSSHKey.privateKey(of: key.file, passphrase: nil) }
        let lines = String(decoding: key.file, as: UTF8.self).split(separator: "\n")
        var raw = try #require(Data(base64Encoded: lines.dropFirst().dropLast().joined()))
        #expect(raw.suffix(3) == Data([1, 2, 3]))
        raw[raw.index(before: raw.endIndex)] = 4
        let damaged = "\(lines.first!)\n\(raw.base64EncodedString(options: .lineLength64Characters))\n\(lines.last!)\n"
        #expect(throws: SSHKeyError.format) { try OpenSSHKey.privateKey(of: Data(damaged.utf8), passphrase: nil) }
    }

    /// A key Kedge couldn't decrypt isn't listed either.
    @Test func keyOfAnotherCipherIsNoKey() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = try await generateKey("ed25519", passphrase: "secret", in: dir)
        #expect(try OpenSSHKey.publicKey(of: key.file) == key.publicKey)
        let lines = String(decoding: key.file, as: UTF8.self).split(separator: "\n")
        var raw = try #require(Data(base64Encoded: lines.dropFirst().dropLast().joined()))
        let cipher = try #require(raw.range(of: Data("aes256-ctr".utf8)))
        raw.replaceSubrange(cipher, with: Data("aes128-ctr".utf8))
        let other = "\(lines.first!)\n\(raw.base64EncodedString(options: .lineLength64Characters))\n\(lines.last!)\n"
        #expect(throws: SSHKeyError.unsupported("aes128-ctr")) { try OpenSSHKey.publicKey(of: Data(other.utf8)) }
    }

    @Test func remainderOfLargeNumbers() {
        // 2^64 + 5 mod 2^32 + 15 = 230 (2^32 ≡ −15, so 2^64 ≡ 225), and a number smaller than the modulus stays.
        #expect(BigEndian.trimmed(BigEndian.remainder([1, 0, 0, 0, 0, 0, 0, 0, 5], [1, 0, 0, 0, 15])) == [230])
        #expect(BigEndian.trimmed(BigEndian.remainder([0x7F, 0xFF], [0x80, 0x00])) == [0x7F, 0xFF])
    }

    @Test func keeAgentSettingsAsKeePassXCAndKeeAgentWriteThem() {
        let enabled = keeAgentSettings(attachment: "id_ed25519")
        #expect(KeeAgentSettings.keyAttachment(Data(enabled.utf8)) == "id_ed25519")
        // KeeAgent writes UTF-16 with a byte order mark.
        let utf16 = enabled.replacingOccurrences(of: "UTF-8", with: "utf-16").data(using: .utf16)!
        #expect(KeeAgentSettings.keyAttachment(utf16) == "id_ed25519")
        // Not added when the database opens, confirmed on use, or in a file.
        #expect(KeeAgentSettings.keyAttachment(Data(keeAgentSettings(attachment: "k", addAtOpen: false).utf8)) == nil)
        #expect(KeeAgentSettings.keyAttachment(Data(keeAgentSettings(attachment: "k", confirm: true).utf8)) == nil)
        #expect(KeeAgentSettings.keyAttachment(Data(keeAgentSettings(attachment: "k", selectedType: "file").utf8)) == nil)
        #expect(KeeAgentSettings.keyAttachment(Data("garbage".utf8)) == nil)
        // The name exactly as written, as KeePassXC looks it up.
        #expect(KeeAgentSettings.keyAttachment(Data(keeAgentSettings(attachment: "id_key ").utf8)) == "id_key ")
    }

    /// Turning the agent off closes the connections, also those that wait
    /// for no reply; and only so many are open at once.
    @Test func agentClosesConnections() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("agent.sock").path
        let socket = try SSHAgentSocket(path: path, agent: SSHAgent(keys: noKeys))
        var clients: [AgentClient] = []
        for _ in 0..<SSHAgentSocket.maxConnections {
            let client = try AgentClient(path: path)
            #expect(await client.request([SSHAgent.Message.requestIdentities]) == SSHAgent.Message.identitiesAnswer)
            clients.append(client)
        }
        let oneTooMany = try AgentClient(path: path)
        #expect(await oneTooMany.isClosed())
        socket.stop()
        #expect(await clients[0].isClosed())
    }

    @Test func otherRequestsFail() async throws {
        let agent = SSHAgent(keys: noKeys)
        var listed = SSHReader(await agent.reply(to: Data([SSHAgent.Message.requestIdentities])))
        #expect(try listed.byte() == SSHAgent.Message.identitiesAnswer)
        #expect(try listed.uint32() == 0)
        let failure = Data([SSHAgent.Message.failure])
        #expect(await agent.reply(to: Data()) == failure)
        #expect(await agent.reply(to: Data([17])) == failure) // add identity
        #expect(await agent.reply(to: Data([27, 0, 0, 0, 0])) == failure) // an extension
        #expect(await agent.reply(to: Data([SSHAgent.Message.signRequest, 0, 0])) == failure) // truncated
    }
}

@MainActor @Suite(.timeLimit(.minutes(3))) struct SSHAgentTests {
    /// Every kind of key, through the socket: ssh-add lists the keys the
    /// unlocked database offers (and no others), ssh-keygen signs with each
    /// through the agent and verifies the signature, and once the database
    /// is locked the agent offers nothing.
    @Test func agentServesTheUnlockedDatabasesKeysToOpenSSH() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let passphrase = "entry password"
        let offered: [(String, GeneratedKey)] = [
            ("Ed25519", try await generateKey("ed25519", passphrase: passphrase, in: dir)),
            ("ECDSA 256", try await generateKey("ecdsa", bits: 256, in: dir)),
            ("ECDSA 384", try await generateKey("ecdsa", bits: 384, passphrase: passphrase, in: dir)),
            ("ECDSA 521", try await generateKey("ecdsa", bits: 521, in: dir)),
            ("RSA", try await generateKey("rsa", bits: 2048, passphrase: passphrase, in: dir)),
            ("No password", try await generateKey("ed25519", in: dir)),
        ]
        let notOffered = try await generateKey("ed25519", in: dir)

        let session = try await DatabaseSession.create(key: CompositeKey(password: password), options: fastKdf)
        let root = try await session.snapshot().rootGroup
        @discardableResult
        func add(_ title: String, _ key: GeneratedKey, settings: String?) async throws -> ItemID {
            var attachments = ["id_key": key.file]
            if let settings { attachments[KeeAgentSettings.attachmentName] = Data(settings.utf8) }
            var fields = [StandardField.title: FieldValue(title)]
            // An unencrypted key's entry may have no password at all.
            if title != "No password" { fields[StandardField.password] = FieldValue(passphrase, protected: true) }
            let result = try await session.apply(.addEntry(group: root, changes: EntryChanges(fields: fields, attachments: attachments)))
            return try #require(result.created)
        }
        var offeredEntries: [ItemID] = []
        for (title, key) in offered {
            offeredEntries.append(try await add(title, key, settings: keeAgentSettings(attachment: "id_key")))
        }
        try await add("No settings", notOffered, settings: nil)
        try await add("Confirm each use", notOffered, settings: keeAgentSettings(attachment: "id_key", confirm: true))
        try await add("Not at open", notOffered, settings: keeAgentSettings(attachment: "id_key", addAtOpen: false))
        try await add("Missing attachment", notOffered, settings: keeAgentSettings(attachment: "other"))
        let recycled = try await add("Recycled", notOffered, settings: keeAgentSettings(attachment: "id_key"))
        try await session.apply(.deleteEntry(recycled))

        let document = DatabaseDocument(source: MemorySource(try await session.save()), name: "Keys")
        await document.unlock(password: password, keyFileURL: nil)
        try #require(document.phase == .unlocked)
        let socketPath = dir.appendingPathComponent("agent.sock").path
        let socket = try SSHAgentSocket(path: socketPath, agent: SSHAgent(keys: DatabaseKeys(documents: { [document] })))
        defer { socket.stop() }

        let listed = try await run("ssh-add", ["-L"], socket: socketPath)
        #expect(Set(listed.split(separator: "\n").map(String.init))
                == Set(offered.map { "\($1.publicLine) \($0)" }))

        let message = dir.appendingPathComponent("message")
        try Data("signed through Kedge".utf8).write(to: message)
        for (title, key) in offered {
            let publicKey = dir.appendingPathComponent("signer.pub")
            try (key.publicLine + "\n").write(to: publicKey, atomically: true, encoding: .utf8)
            let signature = dir.appendingPathComponent("message.sig")
            try? FileManager.default.removeItem(at: signature)
            // With a public key, ssh-keygen asks the agent to sign.
            try await run("ssh-keygen", ["-Y", "sign", "-f", publicKey.path, "-n", "file", message.path], socket: socketPath)
            let allowed = dir.appendingPathComponent("allowed_signers")
            try "kedge@test \(key.publicLine)\n".write(to: allowed, atomically: true, encoding: .utf8)
            await #expect(throws: Never.self, "\(title)") {
                try await run("ssh-keygen", ["-Y", "verify", "-f", allowed.path, "-I", "kedge@test", "-n", "file",
                                             "-s", signature.path], input: message)
            }
        }

        // Only offered keys sign: not one in the recycle bin, also not once
        // it was listed.
        let agent = SSHAgent(keys: DatabaseKeys(documents: { [document] }))
        func signs(_ key: GeneratedKey) async -> Bool {
            var request = SSHWriter()
            request.byte(SSHAgent.Message.signRequest)
            request.string(key.publicKey)
            request.string(Data("data".utf8))
            request.uint32(0)
            return await agent.reply(to: request.data).first == SSHAgent.Message.signResponse
        }
        #expect(await signs(offered[1].1))
        #expect(await !signs(notOffered))
        _ = await document.apply(.deleteEntry(offeredEntries[1]))
        #expect(await !signs(offered[1].1))

        // Lock All while an entry editor is open: the document locks once
        // the editor closes, and offers no keys meanwhile.
        document.editorOpened()
        DatabaseDocument.lockAll([document])
        #expect(document.phase == .unlocked)
        await #expect(throws: ToolFailed.self, "no keys while the lock waits") {
            try await run("ssh-add", ["-L"], socket: socketPath) // fails: "The agent has no identities."
        }
        document.editorClosed()
        #expect(document.phase == .locked)
        await #expect(throws: ToolFailed.self, "a locked database offers no keys") {
            try await run("ssh-add", ["-L"], socket: socketPath)
        }
        #expect(await !signs(offered[0].1))
    }

    /// The setting starts the agent at its socket and stops it, removing the
    /// socket; a path too long for a socket is reported.
    @Test func settingStartsAndStopsTheAgent() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "SSHAgentTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let url = dir.appendingPathComponent("Agent/agent.sock")
        let service = SSHAgentService(socketURL: url, keys: noKeys)
        service.update(defaults: defaults)
        #expect(service.socket == nil)

        defaults.set(true, forKey: SSHAgentService.enabledKey)
        service.update(defaults: defaults)
        #expect(service.socket?.path == url.path)
        #expect(FileManager.default.fileExists(atPath: url.path))
        // A second copy of the app leaves the socket to the first.
        let second = SSHAgentService(socketURL: url, keys: noKeys)
        second.update(defaults: defaults)
        #expect(second.socket == nil)
        #expect(second.error != nil)
        #expect(FileManager.default.fileExists(atPath: url.path))

        defaults.set(false, forKey: SSHAgentService.enabledKey)
        service.update(defaults: defaults)
        #expect(service.socket == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // Once the first stops, the second may serve the path.
        defaults.set(true, forKey: SSHAgentService.enabledKey)
        second.update(defaults: defaults)
        #expect(second.socket != nil)
        second.stop()

        let tooLong = SSHAgentService(socketURL: dir.appendingPathComponent(String(repeating: "x", count: 110)), keys: noKeys)
        tooLong.update(defaults: defaults)
        #expect(tooLong.socket == nil)
        #expect(tooLong.error != nil)
    }
}
