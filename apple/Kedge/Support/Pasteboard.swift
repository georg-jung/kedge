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

    static func copy(_ string: String, secret: Bool) {
        let pb = NSPasteboard.general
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
        guard secret else { return }
        let change = pb.changeCount
        // A one-shot timer is justified here: clearing is the whole point.
        Task { @MainActor in
            try? await Task.sleep(for: clearAfter)
            if pb.changeCount == change { pb.clearContents() }
        }
    }
}
