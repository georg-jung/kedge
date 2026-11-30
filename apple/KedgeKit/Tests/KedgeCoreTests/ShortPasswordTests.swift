// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Testing
@testable import KedgeCore

/// Short strings are stored inline in Swift; their UTF-8 must still reach the engine intact.
@Suite struct ShortPasswordTests {
    @Test(arguments: ["a", "", "abc", "fifteen chars!!", "sixteen chars!!!", "ä€"])
    func secureBytesFromString(_ s: String) {
        #expect(SecureBytes(s).utf8String() == s)
        #expect(SecureBytes(bytes: Array(s.utf8)).utf8String() == s)
    }

    @Test func shortPasswordRoundTrip() async throws {
        let options = CreateOptions(name: "Short", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)
        let db = try await DatabaseSession.create(key: CompositeKey(password: "a"), options: options)
        let data = try await db.save()
        _ = try await DatabaseSession.open(data, key: CompositeKey(password: "a"))
    }
}
