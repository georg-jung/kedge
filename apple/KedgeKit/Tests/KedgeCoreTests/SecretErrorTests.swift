// SPDX-License-Identifier: GPL-2.0-or-later
//
// Errors cross the C ABI as JSON the engine builds itself (Exports.Fail). A
// secret in a failing command must not come back in it (InvariantTests checks
// the engine's messages).
import Foundation
import Testing
import KedgeEngineC
@testable import KedgeCore

@Suite struct SecretErrorTests {
    @Test func errorJsonDoesNotEchoSecrets() throws {
        let secret = "kedge-secret-\(UUID().uuidString)"
        var key = kedge_key(password: nil, password_length: 0, has_password: 1, key_file: nil, key_file_length: 0)
        var db: OpaquePointer?
        try #require(kedge_db_create(&key, nil, 0, &db, nil) == Int32(KEDGE_OK.rawValue))
        let handle = try #require(db)
        defer { kedge_db_close(handle) }

        // System.Text.Json quotes the rest of a bad literal in its message.
        let command = Array(#"{"op":"steal","value":t\#(secret)}"#.utf8)
        var out = kedge_buffer(data: nil, length: 0)
        var err = kedge_buffer(data: nil, length: 0)
        defer { kedge_buffer_free(&out); kedge_buffer_free(&err) }
        #expect(kedge_db_apply(handle, command, Int64(command.count), &out, &err) != Int32(KEDGE_OK.rawValue))
        let json = Data(bytes: try #require(err.data), count: Int(err.length))
        #expect(json.range(of: Data(secret.utf8)) == nil, "the error JSON echoes a secret")
    }
}
