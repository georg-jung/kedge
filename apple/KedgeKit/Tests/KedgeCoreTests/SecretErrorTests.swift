// SPDX-License-Identifier: GPL-2.0-or-later
//
// Errors cross the C ABI as JSON that the engine builds itself (Exports.Fail),
// apart from the exceptions the engine tests see. A secret in a failing call
// must not come back in it (InvariantTests checks the engine side).
import Foundation
import Testing
import KedgeEngineC
@testable import KedgeCore

@Suite struct SecretErrorTests {
    @Test func errorJsonDoesNotEchoSecrets() async throws {
        let master = "kedge-master-\(UUID().uuidString)"
        let secret = "kedge-secret-\(UUID().uuidString)"
        let session = try await DatabaseSession.create(
            key: CompositeKey(password: master), options: CreateOptions(kdf: .aes, aesRounds: 1000))
        let root = try await session.snapshot().rootGroup
        let entry = try #require(try await session.apply(.addEntry(group: root, changes: EntryChanges(
            fields: [StandardField.password: FieldValue(secret)]))).created)
        let file = try await session.save()

        let password = Array(master.utf8)
        var db: OpaquePointer?
        let opened = password.withUnsafeBufferPointer { pw in
            var key = kedge_key(password: pw.baseAddress, password_length: Int64(pw.count), has_password: 1,
                                key_file: nil, key_file_length: 0)
            return file.withUnsafeBytes {
                kedge_db_open($0.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64($0.count), &key, &db, nil)
            }
        }
        try #require(opened == Int32(KEDGE_OK.rawValue))
        let handle = try #require(db)
        defer { kedge_db_close(handle) }

        let png = Data(secret.utf8).base64EncodedString()
        let commands = [
            #"{"op":"updateEntry","uuid":"ENTRY","changes":{"fields":{"Password":{"value":"SECRET","protected":"yes"}}}}"#,
            #"{"op":"updateEntry","uuid":"ENTRY","changes":{"fields":{"Password":{"value":"SECRET" x}}}}"#,
            // System.Text.Json quotes the rest of a bad literal in its message.
            #"{"op":"updateEntry","uuid":"ENTRY","changes":{"fields":{"Password":{"value":tSECRET}}}}"#,
            #"{"op":"updateEntry","uuid":"ENTRY","changes":{"fields":{"Password":{"value":"SECRET","unknown":1}}}}"#,
            #"{"op":"updateEntry","uuid":"ENTRY","changes":{"fields":{"Password":{"value":"SECRET"}},"icon":1000}}"#,
            #"{"op":"updateEntry","uuid":"00000000000000000000000000000000","changes":{"fields":{"Password":{"value":"SECRET"}}}}"#,
            #"{"op":"steal","value":"SECRET"}"#,
            #"{"op":"updateEntry","uuid":"ENTRY","changes":{"customIconPng":"PNG"}}"#,
        ].map { $0.replacingOccurrences(of: "ENTRY", with: entry).replacingOccurrences(of: "SECRET", with: secret)
                  .replacingOccurrences(of: "PNG", with: png) }

        for (index, command) in commands.enumerated() {
            let bytes = Array(command.utf8)
            var out = kedge_buffer(data: nil, length: 0)
            var err = kedge_buffer(data: nil, length: 0)
            defer { kedge_buffer_free(&out); kedge_buffer_free(&err) }
            let status = kedge_db_apply(handle, bytes, Int64(bytes.count), &out, &err)
            #expect(status != Int32(KEDGE_OK.rawValue), "command \(index) fails")
            let json = Data(bytes: try #require(err.data), count: Int(err.length))
            let message = try JSONDecoder().decode(ErrorPayload.self, from: json).message
            for value in [master, secret, png] {
                #expect(json.range(of: Data(value.utf8)) == nil, "command \(index): the error JSON echoes a secret")
                #expect(!message.contains(value), "command \(index): the error message echoes a secret")
            }
        }

        // And through DatabaseSession: a merge of a version with another key.
        let other = try await DatabaseSession.create(
            key: CompositeKey(password: secret), options: CreateOptions(kdf: .aes, aesRounds: 1000)).save()
        do {
            try await session.merge(other)
            Issue.record("expected an error")
        } catch {
            let text = "\(error) \(error.localizedDescription)"
            #expect(!text.contains(master) && !text.contains(secret))
        }
    }
}
