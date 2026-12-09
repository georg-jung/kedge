// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import UniformTypeIdentifiers

/// Open/save panels. In the sandbox, these are how the user grants access.
@MainActor
enum FilePanels {
    static let kdbxType = UTType(filenameExtension: "kdbx", conformingTo: .data) ?? .data

    static func chooseDatabase() -> DatabaseLocation? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open KeePass Database")
        panel.allowedContentTypes = [kdbxType]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let location = try? DatabaseLocation(url: url) else { return nil }
        RecentDatabases.shared.note(location)
        return location
    }

    static func chooseKeyFile() -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Key File")
        panel.message = String(localized: "Any file can be a key file. The file itself is never modified.")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Files to attach, with their names.
    static func chooseAttachments() throws -> [(name: String, data: Data)] {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Add Attachments")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return [] }
        return try panel.urls.map { ($0.lastPathComponent, try Data(contentsOf: $0)) }
    }

    /// An image file for a custom icon.
    static func chooseImage() -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Icon Image")
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseAttachmentLocation(suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseNewDatabaseLocation(suggestedName: String, title: String = String(localized: "New KeePass Database")) -> URL? {
        let panel = NSSavePanel()
        panel.title = title
        panel.allowedContentTypes = [kdbxType]
        panel.nameFieldStringValue = suggestedName
        return panel.runModal() == .OK ? panel.url : nil
    }
}
