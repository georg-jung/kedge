// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI

/// KeePass's 69 standard icons (PwIcon), shown as SF Symbols.
enum KeePassIcon {
    static let symbols: [String] = [
        "key.fill",                         // 0 Key
        "globe",                            // 1 World
        "exclamationmark.triangle.fill",    // 2 Warning
        "server.rack",                      // 3 NetworkServer
        "folder.badge.gearshape",           // 4 MarkedDirectory
        "bubble.left.and.bubble.right",     // 5 UserCommunication
        "puzzlepiece",                      // 6 Parts
        "square.and.pencil",                // 7 Notepad: a pad and a pen
        "network",                          // 8 WorldSocket
        "person.text.rectangle",            // 9 Identity
        "doc.text",                         // 10 PaperReady
        "camera",                           // 11 Digicam
        "dot.radiowaves.left.and.right",    // 12 IRCommunication
        "key.2.on.ring",                    // 13 MultiKeys
        "powerplug",                        // 14 Energy: a plug
        "scanner",                          // 15 Scanner
        "star.circle",                      // 16 WorldStar
        "opticaldisc",                      // 17 CDRom
        "display",                          // 18 Monitor
        "envelope",                         // 19 EMail
        "gearshape",                        // 20 Configuration
        "list.clipboard",                   // 21 ClipboardReady
        "doc.badge.plus",                   // 22 PaperNew
        "macwindow",                        // 23 Screen: a window
        "bolt.trianglebadge.exclamationmark", // 24 EnergyCareful
        "tray",                             // 25 EMailBox
        "externaldrive",                    // 26 Disk
        "internaldrive",                    // 27 Drive
        "at",                               // 28 PaperQ: an @ on paper
        "terminal.fill",                    // 29 TerminalEncrypted
        "terminal",                         // 30 Console
        "printer",                          // 31 Printer
        "square.grid.2x2",                  // 32 ProgramIcons
        "play.circle",                      // 33 Run
        "wrench.adjustable",                // 34 Settings: a wrench
        "laptopcomputer",                   // 35 WorldComputer
        "archivebox",                       // 36 Archive
        "building.columns",                 // 37 Homebanking
        "pc",                               // 38 DriveWindows: a Windows PC
        "clock",                            // 39 Clock
        "mail.and.text.magnifyingglass",    // 40 EMailSearch
        "flag",                             // 41 PaperFlag
        "memorychip",                       // 42 Memory
        "trash",                            // 43 TrashBin
        "note.text",                        // 44 Note
        "xmark.circle",                     // 45 Expired
        "questionmark.circle",              // 46 Info: KeePass draws a question mark
        "shippingbox",                      // 47 Package
        "folder",                           // 48 Folder
        "folder.fill",                      // 49 FolderOpen
        "folder.badge.plus",                // 50 FolderPackage
        "lock.open",                        // 51 LockOpen
        "lock.doc",                         // 52 PaperLocked
        "checkmark.circle",                 // 53 Checked
        "pencil",                           // 54 Pen
        "photo",                            // 55 Thumbnail
        "book",                             // 56 Book
        "list.bullet",                      // 57 List
        "person.badge.key",                 // 58 UserKey
        "hammer",                           // 59 Tool: a hammer
        "house",                            // 60 Home
        "star",                             // 61 Star
        "pawprint",                         // 62 Tux
        "pencil.and.scribble",              // 63 Feather
        "apple.logo",                       // 64 Apple
        "character.book.closed",            // 65 Wiki
        "dollarsign.circle",                // 66 Money
        "checkmark.seal",                   // 67 Certificate
        "iphone",                           // 68 BlackBerry
    ]

    static func symbol(_ index: Int) -> String {
        symbols.indices.contains(index) ? symbols[index] : "key.fill"
    }

    /// The standard icon the engine gives a new entry, as KeePass's Add
    /// Entry does: its group's, unless that is a folder (48, 49, 50).
    static func newEntryIcon(groupIcon: Int?) -> Int {
        guard let groupIcon, !(48...50).contains(groupIcon) else { return 0 }
        return groupIcon
    }
}

/// An entry's or group's icon: the custom icon (PNG from the database) if
/// set, else the standard icon.
struct ItemIcon: View {
    let icon: Int
    let customIcon: ItemID?
    let customIcons: [ItemID: NSImage]

    var body: some View {
        if let customIcon, let image = customIcons[customIcon] {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: 16, height: 16)
        } else {
            Image(systemName: KeePassIcon.symbol(icon))
        }
    }
}
