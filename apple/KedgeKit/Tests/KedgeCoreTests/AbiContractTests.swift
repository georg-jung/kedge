// SPDX-License-Identifier: GPL-2.0-or-later
//
// The C ABI's contract (engine/include/kedge_engine.h), checked against the
// real Native AOT library: what a caller may pass (NULL pointers and handles,
// bad lengths, malformed JSON), what it gets back (statuses, error JSON,
// buffers), and that the JSON schemas of Model.cs and Model.swift match.
import Foundation
import Testing
import KedgeEngineC
@testable import KedgeCore

private let password = Array("abi contract".utf8)
private let fastOptions = Array(#"{"name":"ABI","kdf":"aes","aesRounds":1000}"#.utf8)
private let noEntry = "00000000000000000000000000000001"

private func status(_ s: kedge_status) -> Int32 { Int32(s.rawValue) }

private func withKey<R>(_ body: (UnsafePointer<kedge_key>) throws -> R) rethrows -> R {
    try password.withUnsafeBufferPointer { pw in
        var key = kedge_key(password: pw.baseAddress, password_length: Int64(pw.count), has_password: 1,
                            key_file: nil, key_file_length: 0)
        return try withUnsafePointer(to: &key) { try body($0) }
    }
}

/// The status of a call and the error JSON it returned.
private struct Outcome {
    var status: Int32
    var error: ErrorPayload?
}

private func run(_ body: (UnsafeMutablePointer<kedge_buffer>) -> Int32) -> Outcome {
    var err = kedge_buffer(data: nil, length: 0)
    defer { kedge_buffer_free(&err) }
    let s = body(&err)
    guard let data = err.data, err.length > 0 else { return Outcome(status: s, error: nil) }
    return Outcome(status: s, error: try? JSONDecoder().decode(ErrorPayload.self, from: Data(bytes: data, count: Int(err.length))))
}

/// The call fails with `expected`, and its error JSON carries the same code and a message.
private func expectFailure(_ expected: kedge_status, _ what: Comment,
                           sourceLocation: SourceLocation = #_sourceLocation,
                           _ body: (UnsafeMutablePointer<kedge_buffer>) -> Int32) {
    let outcome = run(body)
    #expect(outcome.status == status(expected), what, sourceLocation: sourceLocation)
    #expect(outcome.error?.code == outcome.status, what, sourceLocation: sourceLocation)
    #expect(outcome.error?.message.isEmpty == false, what, sourceLocation: sourceLocation)
}

/// The output of a call that succeeds.
private func output(sourceLocation: SourceLocation = #_sourceLocation,
                    _ body: (UnsafeMutablePointer<kedge_buffer>, UnsafeMutablePointer<kedge_buffer>) -> Int32) throws -> Data {
    var out = kedge_buffer(data: nil, length: 0)
    defer { kedge_buffer_free(&out) }
    let outcome = run { body(&out, $0) }
    try #require(outcome.status == status(KEDGE_OK), "\(outcome.error?.message ?? "")", sourceLocation: sourceLocation)
    let data = try #require(out.data, "a successful call returns a buffer", sourceLocation: sourceLocation)
    return Data(bytes: data, count: Int(out.length))
}

/// A new database through the raw ABI; close it with kedge_db_close.
private func createDatabase() throws -> OpaquePointer {
    var db: OpaquePointer?
    let outcome = run { err in withKey { kedge_db_create($0, fastOptions, Int64(fastOptions.count), &db, err) } }
    try #require(outcome.status == status(KEDGE_OK))
    return try #require(db)
}

private func openDatabase(_ file: Data) throws -> OpaquePointer {
    var db: OpaquePointer?
    let outcome = run { err in
        file.withUnsafeBytes { bytes in
            withKey { kedge_db_open(bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(bytes.count), $0, &db, err) }
        }
    }
    try #require(outcome.status == status(KEDGE_OK), "\(outcome.error?.message ?? "")")
    return try #require(db)
}

private func apply(_ db: OpaquePointer, _ json: String) throws -> Data {
    let bytes = Array(json.utf8)
    return try output { out, err in kedge_db_apply(db, bytes, Int64(bytes.count), out, err) }
}

private func snapshot(_ db: OpaquePointer) throws -> Data {
    try output { out, err in kedge_db_snapshot(db, out, err) }
}

@Suite struct AbiContractTests {
    /// A NULL output pointer or string argument is an argument error, with or without an error buffer.
    @Test func nullOutputPointers() throws {
        let db = try createDatabase()
        defer { kedge_db_close(db) }
        let root = try rootGroup(db)
        let added = try JSONDecoder().decode(CommandResult.self, from: apply(db, #"{"op":"addEntry","group":"\#(root)"}"#))
        let entry = try #require(added.created)
        let before = try snapshot(db)

        let calls: [(Comment, (UnsafeMutablePointer<kedge_buffer>?) -> Int32)] = [
            ("create, no outDb", { err in withKey { kedge_db_create($0, fastOptions, Int64(fastOptions.count), nil, err) } }),
            ("create, no key", { err in var h: OpaquePointer?; return kedge_db_create(nil, fastOptions, Int64(fastOptions.count), &h, err) }),
            ("open, no outDb", { err in withKey { kedge_db_open([1, 2, 3], 3, $0, nil, err) } }),
            ("open, no key", { err in var h: OpaquePointer?; return kedge_db_open([1, 2, 3], 3, nil, &h, err) }),
            ("snapshot, no outJson", { err in kedge_db_snapshot(db, nil, err) }),
            ("get_field, no outValue", { err in kedge_db_get_field(db, entry, -1, "Password", nil, err) }),
            ("get_attachment, no outData", { err in kedge_db_get_attachment(db, entry, -1, "a", nil, err) }),
            ("history, no outJson", { err in kedge_db_history(db, entry, nil, err) }),
            ("get_field, NULL entry", { err in var out = kedge_buffer(data: nil, length: 0); return kedge_db_get_field(db, nil, -1, "Password", &out, err) }),
            ("get_field, NULL field", { err in var out = kedge_buffer(data: nil, length: 0); return kedge_db_get_field(db, entry, -1, nil, &out, err) }),
            ("get_attachment, NULL entry", { err in var out = kedge_buffer(data: nil, length: 0); return kedge_db_get_attachment(db, nil, -1, "a", &out, err) }),
            ("get_attachment, NULL name", { err in var out = kedge_buffer(data: nil, length: 0); return kedge_db_get_attachment(db, entry, -1, nil, &out, err) }),
            ("history, NULL entry", { err in var out = kedge_buffer(data: nil, length: 0); return kedge_db_history(db, nil, &out, err) }),
            ("apply, no outResult", { err in
                let json = Array(#"{"op":"deleteEntry","uuid":"\#(entry)"}"#.utf8)
                return kedge_db_apply(db, json, Int64(json.count), nil, err)
            }),
            ("save, no outData", { err in kedge_db_save(db, nil, err) }),
        ]
        for (what, call) in calls {
            expectFailure(KEDGE_E_ARGUMENT, what) { call($0) }
            #expect(call(nil) == status(KEDGE_E_ARGUMENT), what)
        }
        // None of them changed anything (the delete didn't run).
        #expect(try snapshot(db) == before)
    }

    /// A NULL handle is an argument error for every call, and closing it is a no-op.
    @Test func nullHandles() throws {
        let file = try withDatabase { db in try output { out, err in kedge_db_save(db, out, err) } }
        let command = Array(#"{"op":"addGroup","parent":"\#(noEntry)","name":"x"}"#.utf8)
        let calls: [(Comment, (UnsafeMutablePointer<kedge_buffer>?, UnsafeMutablePointer<kedge_buffer>?) -> Int32)] = [
            ("snapshot", { out, err in kedge_db_snapshot(nil, out, err) }),
            ("get_field", { out, err in kedge_db_get_field(nil, noEntry, -1, "Password", out, err) }),
            ("get_attachment", { out, err in kedge_db_get_attachment(nil, noEntry, -1, "a", out, err) }),
            ("history", { out, err in kedge_db_history(nil, noEntry, out, err) }),
            ("apply", { out, err in kedge_db_apply(nil, command, Int64(command.count), out, err) }),
            ("save", { out, err in kedge_db_save(nil, out, err) }),
            ("merge", { _, err in file.withUnsafeBytes { kedge_db_merge(nil, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64($0.count), err) } }),
            ("reload", { _, err in file.withUnsafeBytes { kedge_db_reload(nil, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64($0.count), err) } }),
        ]
        for (what, call) in calls {
            var out = kedge_buffer(data: nil, length: 0)
            expectFailure(KEDGE_E_ARGUMENT, what) { call(&out, $0) }
            #expect(out.data == nil && out.length == 0, "a failed call returns no output: \(what)")
            #expect(call(&out, nil) == status(KEDGE_E_ARGUMENT), what)
        }
        kedge_db_close(nil)
    }

    /// Negative lengths, and NULL data with a length, are argument errors; nothing changes.
    @Test func badLengthsAndNullData() throws {
        try withDatabase { db in
            let file = try output { out, err in kedge_db_save(db, out, err) }
            let before = try snapshot(db)
            let command = Array(#"{"op":"addGroup","parent":"\#(try rootGroup(db))","name":"x"}"#.utf8)
            var h: OpaquePointer?
            expectFailure(KEDGE_E_ARGUMENT, "open, negative length") { err in withKey { kedge_db_open([1], -1, $0, &h, err) } }
            expectFailure(KEDGE_E_ARGUMENT, "open, NULL data") { err in withKey { kedge_db_open(nil, 16, $0, &h, err) } }
            expectFailure(KEDGE_E_FORMAT, "open, no data") { err in withKey { kedge_db_open(nil, 0, $0, &h, err) } }
            expectFailure(KEDGE_E_ARGUMENT, "create, negative options length") { err in
                withKey { kedge_db_create($0, fastOptions, -1, &h, err) }
            }
            expectFailure(KEDGE_E_ARGUMENT, "create, NULL options with a length") { err in
                withKey { kedge_db_create($0, nil, 16, &h, err) }
            }
            #expect(h == nil)
            expectFailure(KEDGE_E_ARGUMENT, "apply, negative length") { err in
                var out = kedge_buffer(data: nil, length: 0)
                return kedge_db_apply(db, command, -1, &out, err)
            }
            expectFailure(KEDGE_E_ARGUMENT, "apply, NULL command") { err in
                var out = kedge_buffer(data: nil, length: 0)
                return kedge_db_apply(db, nil, Int64(command.count), &out, err)
            }
            expectFailure(KEDGE_E_ARGUMENT, "merge, negative length") { err in
                file.withUnsafeBytes { kedge_db_merge(db, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), -1, err) }
            }
            expectFailure(KEDGE_E_ARGUMENT, "merge, NULL data") { err in kedge_db_merge(db, nil, Int64(file.count), err) }
            expectFailure(KEDGE_E_ARGUMENT, "reload, negative length") { err in
                file.withUnsafeBytes { kedge_db_reload(db, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), -1, err) }
            }
            expectFailure(KEDGE_E_ARGUMENT, "reload, NULL data") { err in kedge_db_reload(db, nil, Int64(file.count), err) }

            // Key components: a NULL password with a length, negative lengths, no component at all.
            password.withUnsafeBufferPointer { pw in
                let keys: [(Comment, kedge_key)] = [
                    ("NULL password with a length", kedge_key(password: nil, password_length: 4, has_password: 1, key_file: nil, key_file_length: 0)),
                    ("negative password length", kedge_key(password: pw.baseAddress, password_length: -1, has_password: 1, key_file: nil, key_file_length: 0)),
                    ("negative key file length", kedge_key(password: nil, password_length: 0, has_password: 0, key_file: pw.baseAddress, key_file_length: -1)),
                    // Not a password-only key: the caller meant to pass a key file.
                    ("NULL key file with a length", kedge_key(password: pw.baseAddress, password_length: Int64(pw.count), has_password: 1, key_file: nil, key_file_length: 5)),
                    ("no component", kedge_key(password: nil, password_length: 0, has_password: 0, key_file: nil, key_file_length: 0)),
                ]
                for (what, key) in keys {
                    var k = key
                    expectFailure(KEDGE_E_ARGUMENT, what) { err in
                        file.withUnsafeBytes { kedge_db_open($0.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64($0.count), &k, &h, err) }
                    }
                    expectFailure(KEDGE_E_ARGUMENT, what) { err in kedge_db_create(&k, fastOptions, Int64(fastOptions.count), &h, err) }
                }
            }
            #expect(h == nil)
            #expect(try snapshot(db) == before)
        }
    }

    /// Malformed options and commands, and an unknown "op", are argument errors; nothing changes.
    @Test func malformedJson() throws {
        for options in ["{", "[]", "null x", #"{"kdf":"scrypt"}"#, #"{"name":"x","unknown":1}"#, #"{"aesRounds":"many"}"#] {
            let bytes = Array(options.utf8)
            var h: OpaquePointer?
            expectFailure(KEDGE_E_ARGUMENT, "create with \(options)") { err in
                withKey { kedge_db_create($0, bytes, Int64(bytes.count), &h, err) }
            }
            #expect(h == nil)
        }

        try withDatabase { db in
            let root = try rootGroup(db)
            let before = try snapshot(db)
            for command in [
                "", "{", "[]", "42", #"{"op":"explode"}"#, #"{"op":"addEntry"}"#, #"{"group":"\#(root)"}"#,
                #"{"op":"addGroup","parent":"\#(root)","name":"x","extra":true}"#,
                #"{"op":"addGroup","parent":"not a uuid","name":"x"}"#,
                #"{"op":"restoreEntry","uuid":"\#(noEntry)","version":"first"}"#,
            ] {
                let bytes = Array(command.utf8)
                expectFailure(KEDGE_E_ARGUMENT, "apply \(command)") { err in
                    var out = kedge_buffer(data: nil, length: 0)
                    defer { kedge_buffer_free(&out) }
                    return kedge_db_apply(db, bytes, Int64(bytes.count), &out, err)
                }
            }
            #expect(try snapshot(db) == before)
        }
    }

    /// kedge_db_create takes NULL or empty options (KeePass defaults), and each KDF Swift can ask for.
    @Test func createOptions() throws {
        let kdfs: [CreateOptions.Kdf] = [.aes, .argon2d, .argon2id]
        var options: [[UInt8]?] = [nil, []]
        options += try kdfs.map { Array(try JSONEncoder().encode(CreateOptions(kdf: $0))) }
        for json in options {
            var db: OpaquePointer?
            let outcome = run { err in
                withKey { key in
                    // One byte more than the length, so that the empty case passes a non-NULL pointer.
                    ((json ?? []) + [0]).withUnsafeBufferPointer {
                        kedge_db_create(key, json == nil ? nil : $0.baseAddress, Int64(json?.count ?? 0), &db, err)
                    }
                }
            }
            #expect(outcome.status == status(KEDGE_OK), "\(json.map { String(decoding: $0, as: UTF8.self) } ?? "NULL")")
            kedge_db_close(db)
        }
    }

    /// kedge_buffer_free takes NULL and empty buffers, and leaves a freed buffer {NULL, 0}.
    @Test func bufferFree() throws {
        kedge_buffer_free(nil)
        var empty = kedge_buffer(data: nil, length: 0)
        kedge_buffer_free(&empty)
        #expect(empty.data == nil && empty.length == 0)

        try withDatabase { db in
            var out = kedge_buffer(data: nil, length: 0)
            #expect(kedge_db_snapshot(db, &out, nil) == status(KEDGE_OK))
            #expect(out.data != nil && out.length > 0)
            kedge_buffer_free(&out)
            #expect(out.data == nil && out.length == 0)
            kedge_buffer_free(&out) // a second free is a no-op

            var err = kedge_buffer(data: nil, length: 0)
            #expect(kedge_db_snapshot(nil, &out, &err) == status(KEDGE_E_ARGUMENT))
            #expect(err.data != nil && err.length > 0)
            kedge_buffer_free(&err)
            #expect(err.data == nil && err.length == 0)
        }
    }

    /// Every status the engine returns maps to its EngineError case, through the raw ABI and through DatabaseSession.
    @Test func statusesMapToEngineErrors() async throws {
        #expect(EngineError(status: status(KEDGE_E_ARGUMENT), message: "m") == .argument("m"))
        #expect(EngineError(status: status(KEDGE_E_KEY), message: "m") == .invalidKey("m"))
        #expect(EngineError(status: status(KEDGE_E_FORMAT), message: "m") == .format("m"))
        #expect(EngineError(status: status(KEDGE_E_NOT_FOUND), message: "m") == .notFound("m"))
        #expect(EngineError(status: status(KEDGE_E_COMMAND), message: "m") == .command("m"))
        #expect(EngineError(status: status(KEDGE_E_DIFFERENT_DATABASE), message: "m") == .differentDatabase("m"))
        #expect(EngineError(status: status(KEDGE_E_INTERNAL), message: "m") == .internal("m"))
        #expect(EngineError(status: 1234, message: "") == .internal("Engine status 1234"))

        let key = CompositeKey(password: String(decoding: password, as: UTF8.self))
        let session = try await DatabaseSession.create(key: key, options: CreateOptions(kdf: .aes, aesRounds: 1000))
        let file = try await session.save()
        let root = try await session.snapshot().rootGroup
        let other = try await DatabaseSession.create(key: key, options: CreateOptions(kdf: .aes, aesRounds: 1000)).save()
        let otherKey = try await DatabaseSession.create(key: CompositeKey(password: "other"), options: CreateOptions(kdf: .aes, aesRounds: 1000)).save()

        // The raw status of each case...
        try withDatabase(file) { db in
            var h: OpaquePointer?
            var out = kedge_buffer(data: nil, length: 0)
            defer { kedge_buffer_free(&out) }
            expectFailure(KEDGE_E_ARGUMENT, "bad UUID") { kedge_db_history(db, "xyz", &out, $0) }
            expectFailure(KEDGE_E_KEY, "wrong key") { err in
                otherKey.withUnsafeBytes { b in withKey { kedge_db_open(b.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(b.count), $0, &h, err) } }
            }
            expectFailure(KEDGE_E_FORMAT, "garbage") { err in withKey { kedge_db_open([1, 2, 3, 4], 4, $0, &h, err) } }
            expectFailure(KEDGE_E_NOT_FOUND, "missing entry") { kedge_db_history(db, noEntry, &out, $0) }
            let deleteRoot = Array(#"{"op":"deleteGroup","uuid":"\#(root)"}"#.utf8)
            expectFailure(KEDGE_E_COMMAND, "delete the root group") { kedge_db_apply(db, deleteRoot, Int64(deleteRoot.count), &out, $0) }
            expectFailure(KEDGE_E_DIFFERENT_DATABASE, "merge another database") { err in
                other.withUnsafeBytes { kedge_db_merge(db, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64($0.count), err) }
            }
            #expect(h == nil)
        }

    }

    /// The JSON the engine writes (Model.cs) and the Swift model (Model.swift)
    /// have the same members: decoding and encoding again loses nothing, and
    /// every member of the Swift model occurs in a database that uses all of them.
    @Test func schemaParity() async throws {
        let key = CompositeKey(password: String(decoding: password, as: UTF8.self))
        // CreateOptions with every member set (aesRounds is accepted, and unused, with Argon2).
        let argon2 = CreateOptions(name: "Parity", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2,
                                   argon2Parallelism: 2, aesRounds: 1000)
        let file = try await richDatabase(key: key, options: argon2)

        let session = try await DatabaseSession.open(file, key: key)
        let snapshot = try await session.snapshot()
        let raw = try withDatabase(file) { db in try output { out, err in kedge_db_snapshot(db, out, err) } }
        #expect(try canonical(raw) == canonical(Self.encoder.encode(snapshot)), "the snapshot loses nothing in Swift")

        let (listed, commands) = try jsonMembers()
        let entry = try #require(snapshot.entries.first { $0.customIcon != nil })
        // On the wire too: the history, with a version that has the custom icon, and
        // kedge_db_apply's result for a command that creates and for a no-op.
        let history = try await session.history(of: entry.uuid)
        #expect(history.contains { $0.customIcon != nil })
        try withDatabase(file) { db in
            let raw = try output { out, err in kedge_db_history(db, entry.uuid, out, err) }
            #expect(try canonical(raw) == canonical(Self.encoder.encode(history)), "the history loses nothing in Swift")
            let created = try #require(try JSONSerialization.jsonObject(
                with: apply(db, #"{"op":"addGroup","parent":"\#(snapshot.rootGroup)","name":"x"}"#)) as? [String: Any])
            #expect(Set(created.keys) == ["created", "changed"] && created["created"] is String && created["changed"] as? Bool == true)
            let noOp = try #require(try JSONSerialization.jsonObject(
                with: apply(db, #"{"op":"updateEntry","uuid":"\#(entry.uuid)","changes":{"fields":{"Title":{"value":"\#(entry.title)"}}}}"#)) as? [String: Any])
            #expect(Set(noOp.keys) == ["changed"] && noOp["changed"] as? Bool == false)
        }
        var group = snapshot.groups[1]
        group.customIcon = "icon"
        let changes = EntryChanges(fields: ["F": FieldValue("", protected: true)], removeFields: [], tags: [], attachments: [:],
                                   removeAttachments: [], expires: true, expiry: Date(), customIcon: "", customIconPng: Data(), icon: 0)
        let swift: [String: Set<String>] = [
            "SnapshotDto": try jsonKeys(of: snapshot), "DatabaseInfoDto": try jsonKeys(of: snapshot.database),
            "KdfDto": try jsonKeys(of: KdfInfo(kind: "aes", rounds: 1, iterations: 1, memory: 1, parallelism: 1)),
            "GroupDto": try jsonKeys(of: group),
            "EntryDto": try jsonKeys(of: entry), "TimesDto": try jsonKeys(of: entry.times),
            "FieldDto": try jsonKeys(of: entry.fields[0]), "AttachmentDto": try jsonKeys(of: try #require(entry.attachments.first)),
            "CustomIconDto": try jsonKeys(of: try #require(snapshot.customIcons.first)),
            "EntryChangesDto": try jsonKeys(of: changes),
            "FieldValueDto": try jsonKeys(of: try #require(changes.fields?["F"])),
            "CreateOptionsDto": try jsonKeys(of: argon2),
            "CommandResultDto": try jsonKeys(of: CommandResult(created: "x", changed: false)),
            // Decodable only, without CodingKeys: its properties are its keys.
            "ErrorDto": Set(Mirror(reflecting: ErrorPayload(code: 0, message: "")).children.compactMap(\.label)),
        ]
        #expect(Set(swift.keys) == Set(listed.keys), "every listed type has its Swift type here")
        for (dto, keys) in swift {
            #expect(keys == listed[dto], "\(dto): keys Swift writes vs. the list")
        }
        #expect(Set(Op.allCases.map(\.rawValue)) == Set(commands.keys), "DatabaseCommand's cases vs. the engine's commands")
        // One of each command, with every member set: the keys Swift encodes vs. the engine's members.
        let id = "00000000000000000000000000000000"
        let sample: [DatabaseCommand] = [
            .addEntry(group: id, changes: changes), .updateEntry(id, changes: changes), .deleteEntry(id), .deleteGroup(id),
            .moveEntry(id, to: id), .addGroup(parent: id, name: "x"), .renameGroup(id, name: "x"), .moveGroup(id, to: id),
            .restoreEntry(id, version: 1),
        ]
        #expect(Set(sample.map { op($0).rawValue }) == Set(commands.keys), "a sample of every command the engine has")
        for command in sample {
            let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? [String: Any])
            #expect(json["op"] as? String == op(command).rawValue)
            #expect(Set(json.keys) == commands[op(command).rawValue, default: []].union(["op"]), "\(op(command)): keys Swift sends vs. the engine's members")
        }
    }

    // MARK: - Helpers

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
}

/// engine/include/json-members.txt: the members of each object type and of each command (by op).
private func jsonMembers() throws -> (types: [String: Set<String>], commands: [String: Set<String>]) {
    let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: repo.appendingPathComponent("engine/include/json-members.txt"), encoding: .utf8)
    var types: [String: Set<String>] = [:]
    var commands: [String: Set<String>] = [:]
    for line in text.split(separator: "\n") where !line.hasPrefix("#") {
        let parts = line.split(separator: ":", maxSplits: 1)
        let name = parts[0].split(separator: " ")
        let members = Set(parts.count > 1 ? parts[1].split(separator: " ").map(String.init) : [])
        if name.count == 3, name[1] == "(op" {
            commands[String(name[2].dropLast())] = members
        } else {
            types[String(name[0])] = members
        }
    }
    return (types, commands)
}

private func withDatabase<R>(_ file: Data? = nil, _ body: (OpaquePointer) throws -> R) throws -> R {
    let db = try file.map(openDatabase) ?? createDatabase()
    defer { kedge_db_close(db) }
    return try body(db)
}

private func rootGroup(_ db: OpaquePointer) throws -> String {
    try JSONDecoder().decode(RootOnly.self, from: snapshot(db)).rootGroup
}

private struct RootOnly: Decodable { var rootGroup: String }

/// The same JSON value, with keys sorted.
private func canonical(_ json: Data) throws -> String {
    let object = try JSONSerialization.jsonObject(with: json)
    return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}

/// Fails if an optional member of `value` is nil, so that a new member has to be exercised.
private func expectEveryMemberSet(_ value: Any, sourceLocation: SourceLocation = #_sourceLocation) {
    for child in Mirror(reflecting: value).children {
        let m = Mirror(reflecting: child.value)
        #expect(!(m.displayStyle == .optional && m.children.isEmpty), "\(type(of: value)).\(child.label ?? "?") is nil",
                sourceLocation: sourceLocation)
    }
}

/// The keys `value` encodes (CodingKeys included); every optional member must be set, so that none is left out.
private func jsonKeys(of value: some Encodable, sourceLocation: SourceLocation = #_sourceLocation) throws -> Set<String> {
    expectEveryMemberSet(value, sourceLocation: sourceLocation)
    return Set(try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any]).keys)
}

/// The "op" of each DatabaseCommand case. `op(_:)` has no default, so a new
/// case doesn't compile until it has an Op here, which must be the engine's.
private enum Op: String, CaseIterable {
    case addEntry, updateEntry, deleteEntry, deleteGroup, moveEntry, addGroup, renameGroup, moveGroup, restoreEntry
}

private func op(_ command: DatabaseCommand) -> Op {
    switch command {
    case .addEntry: .addEntry
    case .updateEntry: .updateEntry
    case .deleteEntry: .deleteEntry
    case .deleteGroup: .deleteGroup
    case .moveEntry: .moveEntry
    case .addGroup: .addGroup
    case .renameGroup: .renameGroup
    case .moveGroup: .moveGroup
    case .restoreEntry: .restoreEntry
    }
}

/// A database that uses every member of the snapshot model: nested groups, an
/// entry with tags, expiry, protected and plain custom fields, attachments, a
/// custom icon and history, and a recycle bin. Every command and every member
/// of EntryChanges goes across the ABI on the way.
private func richDatabase(key: CompositeKey, options: CreateOptions) async throws -> Data {
    let db = try await DatabaseSession.create(key: key, options: options)
    let root = try await db.snapshot().rootGroup
    let work = try #require(try await db.apply(.addGroup(parent: root, name: "Work")).created)
    let nested = try #require(try await db.apply(.addGroup(parent: root, name: "Nested")).created)
    try await db.apply(.renameGroup(nested, name: "Nested 🗂"))
    try await db.apply(.moveGroup(nested, to: work))

    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
    let entry = try #require(try await db.apply(.addEntry(group: root, changes: EntryChanges(fields: [
        StandardField.title: FieldValue("Rich"),
        StandardField.password: FieldValue("first"),
        "Plain": FieldValue("plain value", protected: false),
        "PIN": FieldValue("1234", protected: true),
        "Obsolete": FieldValue("x"),
    ], attachments: ["old.txt": Data("old".utf8)]))).created)
    let changes = EntryChanges(
        fields: [StandardField.password: FieldValue("second", protected: true)],
        removeFields: ["Obsolete"],
        tags: ["web", "work"],
        attachments: ["note.txt": Data("attachment".utf8)],
        removeAttachments: ["old.txt"],
        expires: true,
        expiry: Date(timeIntervalSince1970: 1_950_000_000),
        customIcon: "",
        customIconPng: png,
        icon: 12)
    expectEveryMemberSet(changes)
    expectEveryMemberSet(try #require(changes.fields?[StandardField.password]))
    // customIcon and customIconPng go together only in JSON's shape: the engine refuses both at once
    // (a command error, not an argument error, which an unknown member would give).
    await #expect {
        try await db.apply(.updateEntry(entry, changes: changes))
    } throws: { error in
        if case .command = error as? EngineError { true } else { false }
    }
    var valid = changes
    valid.customIcon = nil
    try await db.apply(.updateEntry(entry, changes: valid))
    try await db.apply(.updateEntry(entry, changes: EntryChanges(fields: [StandardField.userName: FieldValue("alice")])))
    try await db.apply(.moveEntry(entry, to: work))
    try await db.apply(.restoreEntry(entry, version: 1))
    let icon = try #require(try await db.snapshot().customIcons.first?.uuid)
    try await db.apply(.updateEntry(entry, changes: EntryChanges(customIcon: icon)))

    // A recycle bin, from deleting an entry and a group.
    let doomed = try #require(try await db.apply(.addEntry(group: root)).created)
    try await db.apply(.deleteEntry(doomed))
    let doomedGroup = try #require(try await db.apply(.addGroup(parent: root, name: "Doomed")).created)
    try await db.apply(.deleteGroup(doomedGroup))
    return try await db.save()
}
