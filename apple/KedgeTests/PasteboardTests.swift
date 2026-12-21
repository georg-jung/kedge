// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import Testing
@testable import Kedge

/// Copied secrets must not linger or leak into clipboard history. Each test
/// uses its own named pasteboard, never the user's.
@MainActor @Suite struct PasteboardTests {
    /// The marker names clipboard managers look for (nspasteboard.org), spelled
    /// out here so a typo in the app's constants fails the test.
    private let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private func scratch() -> NSPasteboard { NSPasteboard(name: .init("app.kedge.tests.\(UUID().uuidString)")) }

    @Test func secretsAreMarkedConcealedAndTransient() async {
        let pb = scratch()
        defer { pb.releaseGlobally() }
        let clearing = Pasteboard.copy("s3cret", secret: true, to: pb, clearAfter: .zero)
        let items = pb.pasteboardItems ?? []
        // One item: the value never appears without its markers.
        #expect(items.count == 1)
        #expect(items.first?.string(forType: .string) == "s3cret")
        #expect(items.first?.types.contains(concealed) == true)
        #expect(items.first?.types.contains(transient) == true)
        await clearing?.value
    }

    /// Universal Clipboard would put them on the user's other devices, where
    /// nothing clears them.
    @Test func secretsStayOnThisMac() {
        #expect(Pasteboard.contentsOptions(secret: true) == .currentHostOnly)
        #expect(Pasteboard.contentsOptions(secret: false).isEmpty)
    }

    @Test func plainValuesAreNotMarkedOrCleared() {
        let pb = scratch()
        defer { pb.releaseGlobally() }
        let clearing = Pasteboard.copy("octocat", secret: false, to: pb)
        #expect(clearing == nil)
        #expect(pb.string(forType: .string) == "octocat")
        #expect(pb.types?.contains(concealed) == false)
        #expect(pb.types?.contains(transient) == false)
    }

    @Test func secretsAreClearedAfterTheTimeout() async {
        let pb = scratch()
        defer { pb.releaseGlobally() }
        let clearing = Pasteboard.copy("s3cret", secret: true, to: pb, clearAfter: .milliseconds(10))
        #expect(clearing != nil)
        await clearing?.value
        #expect(pb.string(forType: .string) == nil)
    }

    /// Locking clears a copied secret at once, but nothing copied after it.
    @Test func lockClearsTheSecretNow() {
        let pb = scratch()
        defer { pb.releaseGlobally() }
        Pasteboard.copy("s3cret", secret: true, to: pb, clearAfter: .seconds(60))?.cancel()
        Pasteboard.clearSecret(from: pb)
        #expect(pb.string(forType: .string) == nil)

        Pasteboard.copy("s3cret", secret: true, to: pb, clearAfter: .seconds(60))?.cancel()
        pb.clearContents()
        pb.setString("mine", forType: .string)
        Pasteboard.clearSecret(from: pb)
        #expect(pb.string(forType: .string) == "mine")
    }

    /// Something copied after the secret belongs to the user and stays.
    @Test func laterCopiesAreNotCleared() async {
        let pb = scratch()
        defer { pb.releaseGlobally() }
        let clearing = Pasteboard.copy("s3cret", secret: true, to: pb, clearAfter: .milliseconds(10))
        pb.clearContents()
        pb.setString("mine", forType: .string)
        await clearing?.value
        #expect(pb.string(forType: .string) == "mine")
    }
}
