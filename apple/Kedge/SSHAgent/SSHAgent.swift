// SPDX-License-Identifier: GPL-2.0-or-later
//
// Kedge's SSH agent: offers the SSH keys of unlocked databases to ssh, git
// and other clients over a Unix domain socket (IdentityAgent or
// SSH_AUTH_SOCK), with the OpenSSH agent protocol (draft-miller-ssh-agent).
// It holds no keys: each request asks the unlocked databases, and a private
// key is decrypted only for the signature it makes.
import Foundation
import OSLog

/// The agent protocol: one reply for each request.
struct SSHAgent: Sendable {
    let keys: DatabaseKeys

    enum Message {
        static let failure: UInt8 = 5
        static let requestIdentities: UInt8 = 11
        static let identitiesAnswer: UInt8 = 12
        static let signRequest: UInt8 = 13
        static let signResponse: UInt8 = 14
    }

    /// The reply to a request, both without their length. Other requests than
    /// listing the keys and signing (adding or removing keys, locking the
    /// agent, extensions) fail, as the protocol has it for unsupported ones.
    func reply(to request: Data) async -> Data {
        var w = SSHWriter()
        do {
            var r = SSHReader(request)
            switch try r.byte() {
            case Message.requestIdentities:
                let offered = await keys.list()
                w.byte(Message.identitiesAnswer)
                w.uint32(UInt32(offered.count))
                for key in offered {
                    w.string(key.publicKey)
                    w.string(key.comment)
                }
            case Message.signRequest:
                let publicKey = Data(try r.string())
                let data = Data(try r.string())
                let flags = try r.uint32()
                let signature = try await keys.sign(data, publicKey: publicKey, flags: flags)
                w.byte(Message.signResponse)
                w.string(signature)
            default:
                w.byte(Message.failure)
            }
        } catch {
            Self.log.error("SSH agent request failed: \(String(describing: error), privacy: .public)")
            return Data([Message.failure])
        }
        return w.data
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kedge", category: "ssh-agent")
}

/// KeeAgent's settings of an entry, which KeePassXC reads and writes too: an
/// attachment "KeeAgent.settings" (XML). Kedge offers an entry's key where
/// KeePassXC adds it to its agent on unlock: its use allowed, added when the
/// database opens, and stored as an attachment. Not with a constraint
/// (confirm each use, a lifetime): Kedge can't honour those.
enum KeeAgentSettings {
    static let attachmentName = "KeeAgent.settings"

    /// The name of the attachment with the key, if the settings offer it.
    static func keyAttachment(_ xml: Data) -> String? {
        guard let root = try? XMLDocument(data: xml, options: [.nodeLoadExternalEntitiesNever]).rootElement(),
              root.name == "EntrySettings"
        else { return nil }
        func value(_ path: String) -> String? {
            (try? root.nodes(forXPath: path))?.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // As KeePassXC reads them.
        func isTrue(_ path: String) -> Bool { value(path)?.lowercased().hasPrefix("t") ?? false }
        guard isTrue("AllowUseOfSshKey"), isTrue("AddAtDatabaseOpen"),
              !isTrue("UseConfirmConstraintWhenAdding"), !isTrue("UseLifetimeConstraintWhenAdding"),
              value("Location/SelectedType") == "attachment",
              let name = value("Location/AttachmentName"), !name.isEmpty
        else { return nil }
        return name
    }
}

/// Listens on a Unix domain socket and answers each connection's requests,
/// one after the other. It replaces a socket file left at the path, but not
/// one another app (another Kedge) is listening on, and removes it when
/// stopped.
final class SSHAgentSocket: @unchecked Sendable { // `listener` is set once; the rest is immutable
    /// Longer requests close the connection (OpenSSH's own agent has the same limit).
    static let maxRequestLength = 256 * 1024

    let path: String
    private let listener: DispatchSourceRead

    init(path: String, agent: SSHAgent) throws {
        var address = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) } // zero-terminated: zeroed before
        func withAddress<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        }
        // Another Kedge listening there (a second copy of the app) keeps it.
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        let inUse = probe >= 0 && withAddress { connect(probe, $0, $1) } == 0
        if probe >= 0 { close(probe) }
        guard !inUse else { throw POSIXError(.EADDRINUSE) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.posixError() }
        unlink(path)
        // Only this user may connect.
        guard withAddress({ bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let error = Self.posixError()
            close(fd)
            unlink(path)
            throw error
        }
        self.path = path
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "Kedge.SSHAgent"))
        listener.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            // A client that goes away before its reply must not kill Kedge with SIGPIPE.
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            Connection(fd: client, agent: agent).start()
        }
        listener.setCancelHandler { close(fd) }
        listener.resume()
    }

    /// Stops listening. Connections already open are answered until they close.
    func stop() {
        listener.cancel()
        unlink(path)
    }

    fileprivate static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    /// One client. Its state is used only on its own queue; reading pauses
    /// while a request is being answered.
    private final class Connection: @unchecked Sendable {
        private let fd: Int32
        private let agent: SSHAgent
        private let queue = DispatchQueue(label: "Kedge.SSHAgent.connection")
        private let source: DispatchSourceRead
        private var buffer = Data()

        init(fd: Int32, agent: SSHAgent) {
            self.fd = fd
            self.agent = agent
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        }

        /// The source holds the connection until it is cancelled.
        func start() {
            source.setEventHandler { self.readAvailable() }
            source.setCancelHandler { close(self.fd) }
            source.resume()
        }

        private func readAvailable() {
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else {
                source.cancel() // closed by the client, or failed
                return
            }
            buffer.append(contentsOf: chunk[..<count])
            answerNext()
        }

        private func answerNext() {
            guard buffer.count >= 4 else { return }
            let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard length <= SSHAgentSocket.maxRequestLength else {
                source.cancel()
                return
            }
            guard buffer.count >= 4 + length else { return }
            let request = Data(buffer.dropFirst(4).prefix(length))
            buffer = Data(buffer.dropFirst(4 + length))
            source.suspend()
            Task {
                let reply = await agent.reply(to: request)
                queue.async {
                    self.send(reply)
                    self.source.resume()
                    self.answerNext()
                }
            }
        }

        private func send(_ reply: Data) {
            var framed = SSHWriter()
            framed.string(reply)
            framed.data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { return } // the client went away: reading sees it
                    offset += written
                }
            }
        }
    }
}
