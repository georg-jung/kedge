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
        "note.text",                        // 7 Notepad
        "network",                          // 8 WorldSocket
        "person.text.rectangle",            // 9 Identity
        "doc.text",                         // 10 PaperReady
        "camera",                           // 11 Digicam
        "dot.radiowaves.left.and.right",    // 12 IRCommunication
        "key.2.on.ring",                    // 13 MultiKeys
        "bolt.fill",                        // 14 Energy
        "scanner",                          // 15 Scanner
        "star.circle",                      // 16 WorldStar
        "opticaldisc",                      // 17 CDRom
        "display",                          // 18 Monitor
        "envelope",                         // 19 EMail
        "gearshape",                        // 20 Configuration
        "list.clipboard",                   // 21 ClipboardReady
        "doc.badge.plus",                   // 22 PaperNew
        "desktopcomputer",                  // 23 Screen
        "bolt.trianglebadge.exclamationmark", // 24 EnergyCareful
        "tray",                             // 25 EMailBox
        "externaldrive",                    // 26 Disk
        "internaldrive",                    // 27 Drive
        "doc.questionmark",                 // 28 PaperQ
        "terminal.fill",                    // 29 TerminalEncrypted
        "terminal",                         // 30 Console
        "printer",                          // 31 Printer
        "square.grid.2x2",                  // 32 ProgramIcons
        "play.circle",                      // 33 Run
        "slider.horizontal.3",              // 34 Settings
        "laptopcomputer",                   // 35 WorldComputer
        "archivebox",                       // 36 Archive
        "building.columns",                 // 37 Homebanking
        "externaldrive.connected.to.line.below", // 38 DriveWindows
        "clock",                            // 39 Clock
        "envelope.badge",                   // 40 EMailSearch
        "flag",                             // 41 PaperFlag
        "memorychip",                       // 42 Memory
        "trash",                            // 43 TrashBin
        "note",                             // 44 Note
        "xmark.circle",                     // 45 Expired
        "info.circle",                      // 46 Info
        "shippingbox",                      // 47 Package
        "folder",                           // 48 Folder
        "folder",                           // 49 FolderOpen
        "folder.badge.plus",                // 50 FolderPackage
        "lock.open",                        // 51 LockOpen
        "lock.doc",                         // 52 PaperLocked
        "checkmark.circle",                 // 53 Checked
        "pencil",                           // 54 Pen
        "photo",                            // 55 Thumbnail
        "book",                             // 56 Book
        "list.bullet",                      // 57 List
        "person.badge.key",                 // 58 UserKey
        "wrench.and.screwdriver",           // 59 Tool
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
