// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeEngineC

/// Composite key components as raw bytes. The engine never sees paths: a key
/// file is passed by its contents.
public struct CompositeKey: Sendable {
    public var password: SecureBytes?
    public var keyFile: SecureBytes?

    public init(password: SecureBytes? = nil, keyFile: SecureBytes? = nil) {
        self.password = password
        self.keyFile = keyFile
    }

    public init(password: String?, keyFile: Data? = nil) {
        self.password = password.map(SecureBytes.init)
        self.keyFile = keyFile.map { SecureBytes(bytes: $0) }
    }

    func withCKey<R>(_ body: (UnsafePointer<kedge_key>) throws -> R) rethrows -> R {
        try withOptionalBytes(password) { pw in
            try withOptionalBytes(keyFile) { kf in
                var key = kedge_key(
                    password: pw?.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    password_length: Int64(pw?.count ?? 0),
                    has_password: pw == nil ? 0 : 1,
                    // SecureBytes always has a non-NULL base address, even when empty,
                    // so an empty key file is still "present".
                    key_file: kf?.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    key_file_length: Int64(kf?.count ?? 0))
                return try withUnsafePointer(to: &key) { try body($0) }
            }
        }
    }
}

private func withOptionalBytes<R>(_ bytes: SecureBytes?, _ body: (UnsafeRawBufferPointer?) throws -> R) rethrows -> R {
    guard let bytes else { return try body(nil) }
    return try bytes.withUnsafeBytes { try body($0) }
}

/// One open database: a KeePassLib `PwDatabase` inside the engine.
///
/// An actor, so engine calls never run on the main thread. Opening, saving
/// and merging run the KDF and can take seconds.
public actor DatabaseSession {
    /// kedge_db handles may be used from any thread (the engine serializes
    /// calls per handle), so the handle is safe to send.
    private struct Handle: @unchecked Sendable { let raw: OpaquePointer }

    private let storage: Handle
    private var handle: OpaquePointer { storage.raw }

    private init(handle: OpaquePointer) {
        storage = Handle(raw: handle)
    }

    deinit {
        kedge_db_close(storage.raw)
    }

    /// The ABI version of the loaded engine library.
    public static var engineABIVersion: Int32 { kedge_abi_version() }

    /// Decrypts and parses a KDBX 3.1/4.x file.
    public static func open(_ data: Data, key: CompositeKey) async throws -> DatabaseSession {
        try checkABI()
        var db: OpaquePointer?
        try data.withUnsafeBytes { bytes in
            try key.withCKey { k in
                try call { err in
                    kedge_db_open(bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(bytes.count), k, &db, err)
                }
            }
        }
        return DatabaseSession(handle: try unwrap(db))
    }

    /// Creates a new, empty database. Nothing is written anywhere until you
    /// `save()` and store the bytes.
    public static func create(key: CompositeKey, options: CreateOptions = CreateOptions()) async throws -> DatabaseSession {
        try checkABI()
        let json = try encoder.encode(options)
        var db: OpaquePointer?
        try json.withUnsafeBytes { opts in
            try key.withCKey { k in
                try call { err in
                    kedge_db_create(k, opts.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(opts.count), &db, err)
                }
            }
        }
        return DatabaseSession(handle: try unwrap(db))
    }

    /// Full non-secret view of the database.
    public func snapshot() throws -> Snapshot {
        let json = try callReturningData { out, err in kedge_db_snapshot(handle, out, err) }
        do {
            return try Self.decoder.decode(Snapshot.self, from: json)
        } catch {
            throw EngineError.internal("Cannot decode snapshot: \(error)")
        }
    }

    /// Value of a string field, protected or not, of the entry or of one of
    /// its history versions (an index into `history(of:)`). Use it for
    /// revealing, copying and filling.
    public func field(_ name: String, of entry: ItemID, version: Int? = nil) throws -> SecureBytes {
        try callReturningSecret { out, err in kedge_db_get_field(handle, entry, Self.cVersion(version), name, out, err) }
    }

    /// Contents of an attachment of the entry or of one of its history versions.
    public func attachment(_ name: String, of entry: ItemID, version: Int? = nil) throws -> SecureBytes {
        try callReturningSecret { out, err in kedge_db_get_attachment(handle, entry, Self.cVersion(version), name, out, err) }
    }

    /// -1 is the ABI's "the entry itself"; a negative version is not found.
    private static func cVersion(_ version: Int?) -> Int32 {
        version.map { $0 < 0 ? -2 : Int32(clamping: $0) } ?? -1
    }

    /// The entry's history versions, oldest first, without protected values.
    public func history(of entry: ItemID) throws -> [EntryRecord] {
        let json = try callReturningData { out, err in kedge_db_history(handle, entry, out, err) }
        return try Self.decoder.decode([EntryRecord].self, from: json)
    }

    /// Applies one command. A command that fails changes nothing.
    @discardableResult
    public func apply(_ command: DatabaseCommand) throws -> CommandResult {
        var request = try Self.encoder.encode(command)
        defer { request.resetBytes(in: 0..<request.count) } // may contain secrets
        let json = try request.withUnsafeBytes { req in
            try callReturningData { out, err in
                kedge_db_apply(handle, req.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(req.count), out, err)
            }
        }
        return try Self.decoder.decode(CommandResult.self, from: json)
    }

    /// Serializes to KDBX bytes and clears the modified flag. Store the
    /// bytes with a `DatabaseSource`, which handles conflicts.
    public func save() throws -> Data {
        try callReturningData { out, err in kedge_db_save(handle, out, err) }
    }

    /// Merges another version of this database (KeePass "Synchronize"),
    /// opened with this database's key. Throws `.invalidKey` if it has a
    /// different master key (Kedge doesn't merge across a key change),
    /// `.differentDatabase` if it is another database.
    /// Nothing changes on error.
    public func merge(_ other: Data) throws {
        try other.withUnsafeBytes { bytes in
            try call { err in
                kedge_db_merge(handle, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(bytes.count), err)
            }
        }
    }

    /// Replaces the database with another version of it, opened with this
    /// database's key: one saved elsewhere, while this one has no unsaved
    /// changes. Throws as `merge` does; nothing changes on error.
    public func reload(_ other: Data) throws {
        try other.withUnsafeBytes { bytes in
            try call { err in
                kedge_db_reload(handle, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(bytes.count), err)
            }
        }
    }

    // MARK: - Plumbing

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private static func checkABI() throws {
        let found = kedge_abi_version()
        if found != KEDGE_ABI_VERSION { throw EngineError.abiMismatch(expected: KEDGE_ABI_VERSION, found: found) }
    }

    private static func unwrap(_ db: OpaquePointer?) throws -> OpaquePointer {
        guard let db else { throw EngineError.internal("Engine returned no database handle.") }
        return db
    }
}

// MARK: - Calling convention helpers (see kedge_engine.h)

private func call(_ body: (UnsafeMutablePointer<kedge_buffer>) -> Int32) throws {
    var err = kedge_buffer(data: nil, length: 0)
    let status = body(&err)
    defer { kedge_buffer_free(&err) }
    guard status != 0 else { return }
    var message = ""
    if let data = err.data, err.length > 0 {
        let json = Data(bytes: data, count: Int(err.length))
        message = (try? JSONDecoder().decode(ErrorPayload.self, from: json).message) ?? ""
    }
    throw EngineError(status: status, message: message)
}

private func callReturningData(
    _ body: (UnsafeMutablePointer<kedge_buffer>, UnsafeMutablePointer<kedge_buffer>) -> Int32
) throws -> Data {
    var out = kedge_buffer(data: nil, length: 0)
    defer { kedge_buffer_free(&out) }
    try call { err in body(&out, err) }
    guard let data = out.data else { return Data() }
    return Data(bytes: data, count: Int(out.length))
}

private func callReturningSecret(
    _ body: (UnsafeMutablePointer<kedge_buffer>, UnsafeMutablePointer<kedge_buffer>) -> Int32
) throws -> SecureBytes {
    var out = kedge_buffer(data: nil, length: 0)
    defer { kedge_buffer_free(&out) } // zeroes the engine's copy
    try call { err in body(&out, err) }
    return SecureBytes(copying: UnsafeRawBufferPointer(start: out.data, count: Int(out.length)))
}
