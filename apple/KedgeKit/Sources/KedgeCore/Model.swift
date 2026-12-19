// SPDX-License-Identifier: GPL-2.0-or-later
//
// Mirrors engine/src/Kedge.Engine/Model.cs. Changing a name or shape here is
// an ABI change: keep both sides and KEDGE_ABI_VERSION in sync.
import Foundation

/// KeePass UUID of a group, entry or custom icon, in hex (32 characters).
public typealias ItemID = String

/// Standard KeePass field names.
public enum StandardField {
    public static let title = "Title"
    public static let userName = "UserName"
    public static let password = "Password"
    public static let url = "URL"
    public static let notes = "Notes"
    public static let all = [title, userName, password, url, notes]
}

// MARK: - Snapshot

/// Full non-secret view of an open database (kedge_db_snapshot).
public struct Snapshot: Codable, Sendable, Equatable {
    public var database: DatabaseInfo
    public var rootGroup: ItemID
    /// All groups in tree pre-order, root first.
    public var groups: [GroupRecord]
    public var entries: [EntryRecord]
    public var customIcons: [CustomIconRecord]
}

public struct DatabaseInfo: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var defaultUserName: String
    /// Modified in memory, e.g. duplicate UUIDs repaired on open.
    public var modified: Bool
    public var recycleBinEnabled: Bool
    public var recycleBinGroup: ItemID?
    public var cipher: String
    public var kdf: KdfInfo
}

public struct KdfInfo: Codable, Sendable, Equatable {
    /// "aes", "argon2d", "argon2id", or the UUID of an unknown KDF.
    public var kind: String
    public var rounds: UInt64?
    public var iterations: UInt64?
    public var memory: UInt64?
    public var parallelism: UInt32?
}

public struct Times: Codable, Sendable, Equatable {
    public var created: Date
    public var modified: Date
    public var expires: Bool
    public var expiry: Date
}

public struct GroupRecord: Codable, Sendable, Equatable, Identifiable {
    public var uuid: ItemID
    public var parent: ItemID?
    public var name: String
    /// KeePass standard icon index (PwIcon).
    public var icon: Int
    public var customIcon: ItemID?
    /// KeePass's stored expansion state in its group tree.
    public var isExpanded: Bool
    /// Child groups, in order.
    public var groups: [ItemID]
    /// Entries directly in this group, in order.
    public var entries: [ItemID]

    public var id: ItemID { uuid }
}

public struct EntryRecord: Codable, Sendable, Equatable, Identifiable {
    public var uuid: ItemID
    public var group: ItemID
    public var icon: Int
    public var customIcon: ItemID?
    public var tags: [String]
    public var times: Times
    /// Standard fields first (Title, UserName, Password, URL, Notes), then custom fields by name.
    public var fields: [FieldRecord]
    public var attachments: [AttachmentRecord]
    public var historyCount: Int

    public var id: ItemID { uuid }

    public func field(_ key: String) -> FieldRecord? { fields.first { $0.key == key } }
    /// Value of an unprotected field; nil for protected or missing fields.
    public func value(_ key: String) -> String? { field(key)?.value }

    public var title: String { value(StandardField.title) ?? "" }
    public var userName: String { value(StandardField.userName) ?? "" }
    public var url: String { value(StandardField.url) ?? "" }
    public var notes: String { value(StandardField.notes) ?? "" }
    public var customFields: [FieldRecord] { fields.filter { !StandardField.all.contains($0.key) } }
}

public struct FieldRecord: Codable, Sendable, Equatable, Identifiable {
    public var key: String
    public var `protected`: Bool
    /// nil for protected fields; fetch with `DatabaseSession.field(_:of:)`.
    public var value: String?
    /// Length in characters, so the UI can show a mask without the value.
    public var length: Int

    public var id: String { key }
}

public struct AttachmentRecord: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var size: Int64
    public var id: String { name }
}

public struct CustomIconRecord: Codable, Sendable, Equatable, Identifiable {
    public var uuid: ItemID
    public var name: String
    public var png: Data
    public var id: ItemID { uuid }
}

// MARK: - Commands

/// A field value to set. `protected: nil` keeps the field's current
/// protection, or uses the database default for new fields.
public struct FieldValue: Codable, Sendable, Equatable {
    public var value: String
    public var `protected`: Bool?

    public init(_ value: String, protected: Bool? = nil) {
        self.value = value
        self.protected = `protected`
    }
}

/// Changes to an entry. nil members stay unchanged.
public struct EntryChanges: Codable, Sendable, Equatable {
    public var fields: [String: FieldValue]?
    /// Custom fields to remove. Standard fields can only be emptied.
    public var removeFields: [String]?
    public var tags: [String]?
    /// Attachments to add; one with an existing name replaces it.
    public var attachments: [String: Data]?
    public var removeAttachments: [String]?
    public var expires: Bool?
    /// Whole seconds, as KDBX stores it. Kept while `expires` is off, as in KeePass.
    public var expiry: Date?
    /// The custom icon to show: one in the database, or "" for none (the
    /// standard icon shows again).
    public var customIcon: ItemID?
    /// A new custom icon (PNG). One in the database with the same bytes is
    /// used instead. Not with `customIcon`.
    public var customIconPng: Data?
    /// The standard icon (PwIcon, 0 to 68). It shows while there's no custom icon.
    public var icon: Int?

    public init(fields: [String: FieldValue]? = nil, removeFields: [String]? = nil, tags: [String]? = nil,
                attachments: [String: Data]? = nil, removeAttachments: [String]? = nil,
                expires: Bool? = nil, expiry: Date? = nil, customIcon: ItemID? = nil, customIconPng: Data? = nil,
                icon: Int? = nil) {
        self.fields = fields
        self.removeFields = removeFields
        self.tags = tags
        self.attachments = attachments
        self.removeAttachments = removeAttachments
        self.expires = expires
        self.expiry = expiry
        self.customIcon = customIcon
        self.customIconPng = customIconPng
        self.icon = icon
    }

    public var isEmpty: Bool { self == EntryChanges() }
}

/// One mutation for `DatabaseSession.apply(_:)`. The engine applies KeePass
/// semantics: history backup and touch on edit; delete moves to the recycle
/// bin, or deletes permanently (recorded for sync) if the recycle bin is
/// disabled or the item is already in it, but only with `permanently` (the
/// user confirmed it): otherwise such a delete changes nothing, as the
/// confirmation was decided from an outdated snapshot; a move keeps the item's times
/// except the location change, and moving out of the recycle bin restores.
public enum DatabaseCommand: Encodable, Sendable, Equatable {
    case addEntry(group: ItemID, changes: EntryChanges = EntryChanges())
    case updateEntry(ItemID, changes: EntryChanges)
    case deleteEntry(ItemID, permanently: Bool = false)
    case deleteGroup(ItemID, permanently: Bool = false)
    case moveEntry(ItemID, to: ItemID)
    case addGroup(parent: ItemID, name: String)
    case renameGroup(ItemID, name: String)
    /// Fails for the root group and for a target inside the group.
    case moveGroup(ItemID, to: ItemID)
    /// Reverts to a history version (an index into `history(of:)`); the
    /// current state goes into the history first.
    case restoreEntry(ItemID, version: Int)

    private enum Key: String, CodingKey {
        case op, uuid, group, changes, parent, name, version, permanently
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case let .addEntry(group, changes):
            try c.encode("addEntry", forKey: .op)
            try c.encode(group, forKey: .group)
            if !changes.isEmpty { try c.encode(changes, forKey: .changes) }
        case let .updateEntry(uuid, changes):
            try c.encode("updateEntry", forKey: .op)
            try c.encode(uuid, forKey: .uuid)
            try c.encode(changes, forKey: .changes)
        case let .deleteEntry(uuid, permanently):
            try c.encode("deleteEntry", forKey: .op)
            try c.encode(uuid, forKey: .uuid)
            if permanently { try c.encode(true, forKey: .permanently) }
        case let .deleteGroup(uuid, permanently):
            try c.encode("deleteGroup", forKey: .op)
            try c.encode(uuid, forKey: .uuid)
            if permanently { try c.encode(true, forKey: .permanently) }
        case let .moveEntry(uuid, group):
            try c.encode("moveEntry", forKey: .op)
            try c.encode(uuid, forKey: .uuid)
            try c.encode(group, forKey: .group)
        case let .addGroup(parent, name):
            try c.encode("addGroup", forKey: .op)
            try c.encode(parent, forKey: .parent)
            try c.encode(name, forKey: .name)
        case let .renameGroup(uuid, name):
            try c.encode("renameGroup", forKey: .op)
            try c.encode(uuid, forKey: .uuid)
            try c.encode(name, forKey: .name)
        case let .moveGroup(uuid, parent):
            try c.encode("moveGroup", forKey: .op)
            try c.encode(uuid, forKey: .uuid)
            try c.encode(parent, forKey: .parent)
        case let .restoreEntry(uuid, version):
            try c.encode("restoreEntry", forKey: .op)
            try c.encode(uuid, forKey: .uuid)
            try c.encode(version, forKey: .version)
        }
    }
}

public struct CommandResult: Codable, Sendable, Equatable {
    /// UUID of the created entry or group (addEntry, addGroup), otherwise nil.
    public var created: ItemID?
    /// False when the command was a no-op (e.g. an edit that changes nothing).
    public var changed: Bool
}

/// Options for `DatabaseSession.create`. nil members use KeePass defaults.
public struct CreateOptions: Codable, Sendable, Equatable {
    public enum Kdf: String, Codable, Sendable { case aes, argon2d, argon2id }

    public var name: String?
    public var kdf: Kdf?
    public var argon2Memory: UInt64?
    public var argon2Iterations: UInt64?
    public var argon2Parallelism: UInt32?
    public var aesRounds: UInt64?

    public init(name: String? = nil, kdf: Kdf? = nil, argon2Memory: UInt64? = nil, argon2Iterations: UInt64? = nil,
                argon2Parallelism: UInt32? = nil, aesRounds: UInt64? = nil) {
        self.name = name
        self.kdf = kdf
        self.argon2Memory = argon2Memory
        self.argon2Iterations = argon2Iterations
        self.argon2Parallelism = argon2Parallelism
        self.aesRounds = aesRounds
    }
}

struct ErrorPayload: Decodable {
    var code: Int32
    var message: String
}
