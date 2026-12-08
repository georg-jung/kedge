// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit

/// Copies secrets the way password managers on the Mac are expected to:
/// marked concealed and transient (clipboard managers skip them) and cleared
/// after a timeout if nothing else was copied in the meantime.
@MainActor
enum Pasteboard {
    static let clearAfter: Duration = .seconds(30)

    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// `pasteboard` and `delay` are for tests, which can also await the
    /// returned clearing task (nil for non-secrets).
    @discardableResult
    static func copy(_ string: String, secret: Bool, to pb: NSPasteboard = .general,
                     clearAfter delay: Duration = clearAfter) -> Task<Void, Never>? {
        // One item with the value and its markers, published atomically:
        // clipboard managers never see the secret without the concealed flag.
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        if secret {
            item.setString("", forType: concealed)
            item.setString("", forType: transient)
        }
        pb.clearContents()
        pb.writeObjects([item])
        guard secret else { return nil }
        let change = pb.changeCount
        lastSecret = (ObjectIdentifier(pb), change)
        // A one-shot timer is justified here: clearing is the whole point.
        return Task { @MainActor in
            try? await Task.sleep(for: delay)
            if pb.changeCount == change { pb.clearContents() }
        }
    }

    private static var lastSecret: (pasteboard: ObjectIdentifier, change: Int)?

    /// Clears a copied secret now if it's still on the pasteboard (on lock).
    static func clearSecret(from pb: NSPasteboard = .general) {
        guard let lastSecret, lastSecret.pasteboard == ObjectIdentifier(pb) else { return }
        if pb.changeCount == lastSecret.change { pb.clearContents() }
        self.lastSecret = nil
    }
}
