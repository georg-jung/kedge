// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Testing
@testable import Kedge

/// Recent databases and the Open panel rely on security-scoped bookmarks.
/// CI runs these tests in an unsandboxed host, like the UI tests' app, so
/// this also checks that the bookmarks work there.
@Suite struct DatabaseLocationTests {
    @Test func bookmarkResolvesToTheSameFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Passwords.kdbx")
        try Data("kdbx".utf8).write(to: url)

        let location = try DatabaseLocation(url: url)
        #expect(location.name == "Passwords")
        let resolved = try location.resolve()
        #expect(resolved.url.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath())
        #expect(location.isSameFile(as: try DatabaseLocation(url: url)))
    }
}
