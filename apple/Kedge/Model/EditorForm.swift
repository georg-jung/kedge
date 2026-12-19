// SPDX-License-Identifier: GPL-2.0-or-later
//
// The entry editor's state and the edit it produces, separate from the view
// so it can be unit tested (KedgeTests/EditorFormTests.swift). Only what the
// user actually changed is sent: the engine then creates the history entry
// and touches the entry like KeePass does.
import Foundation
import KedgeCore

struct EditorForm {
    /// The entry's icon: a standard one, or a custom one.
    enum Icon: Equatable {
        /// A standard icon (PwIcon), and no custom one.
        case standard(Int)
        /// One in the database.
        case custom(ItemID)
        /// A new image (`CustomIconImage`).
        case image(NewCustomIcon)
    }

    struct CustomField: Identifiable {
        let id = UUID()
        /// The name as stored, for fields loaded from the entry. Kept verbatim
        /// unless the user edits it: KeePass field references ({S:Name}) use
        /// the exact name, including any surrounding spaces.
        var originalKey: String? = nil
        var key: String
        var value: String
        var isProtected: Bool

        /// The name to save: untouched if unchanged, otherwise trimmed.
        var effectiveKey: String {
            key == originalKey ? key : key.trimmingCharacters(in: .whitespaces)
        }
    }

    var title = ""
    var userName = ""
    var password = ""
    var url = ""
    var notes = ""
    /// Comma-separated.
    var tags = ""
    var custom: [CustomField] = []
    var expires = false
    var expiry = EditorForm.defaultExpiry()
    var icon = Icon.standard(0)

    private var original: [String: String] = [:]
    private var originalProtection: [String: Bool] = [:]
    /// nil for a new entry.
    private var originalTags: [String]?
    private var originalExpires = false
    private var originalExpiry: Date?
    private var originalIcon = Icon.standard(0)

    init() {}

    /// A new entry: KeePass prefills the database's default user name, and
    /// the icon the engine gives it (`KeePassIcon.newEntryIcon`).
    static func new(defaultUserName: String, icon: Int = 0) -> EditorForm {
        var form = EditorForm()
        form.userName = defaultUserName
        form.icon = .standard(icon)
        form.originalIcon = form.icon
        return form
    }

    /// An existing entry. `values` holds every field's value, protected ones
    /// included (fetched by the caller).
    /// The date picker shows the stored expiry only if the entry expires; for
    /// one that doesn't, the stored time is meaningless (often its creation).
    static func edit(fields: [FieldRecord], values: [String: String], tags: [String],
                     expires: Bool, expiry: Date, icon: Int = 0, customIcon: ItemID? = nil) -> EditorForm {
        var form = EditorForm()
        for field in fields {
            form.original[field.key] = values[field.key] ?? field.value ?? ""
            form.originalProtection[field.key] = field.protected
        }
        form.title = form.original[StandardField.title] ?? ""
        form.userName = form.original[StandardField.userName] ?? ""
        form.password = form.original[StandardField.password] ?? ""
        form.url = form.original[StandardField.url] ?? ""
        form.notes = form.original[StandardField.notes] ?? ""
        form.custom = fields.filter { !StandardField.all.contains($0.key) }.map {
            CustomField(originalKey: $0.key, key: $0.key, value: form.original[$0.key] ?? "", isProtected: $0.protected)
        }
        form.tags = tags.joined(separator: ", ")
        form.originalTags = tags
        form.expires = expires
        if expires { form.expiry = expiry }
        form.originalExpires = expires
        form.originalExpiry = expiry
        form.icon = customIcon.map(Icon.custom) ?? .standard(icon)
        form.originalIcon = form.icon
        return form
    }

    /// Custom field names must be non-empty, unique, and not a standard name.
    var customKeysValid: Bool {
        let keys = custom.map(\.effectiveKey)
        return !keys.contains(where: { $0.isEmpty || StandardField.all.contains($0) }) && Set(keys).count == keys.count
    }

    var parsedTags: [String] {
        tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Only what differs from the loaded entry (for a new entry: everything set).
    var changes: EntryChanges {
        var fields: [String: FieldValue] = [:]
        func set(_ key: String, _ value: String, protected: Bool? = nil) {
            if original[key].map({ !$0.hasSameBytes(as: value) }) ?? true
                || (protected != nil && originalProtection[key] != protected) {
                fields[key] = FieldValue(value, protected: protected)
            }
        }
        set(StandardField.title, title)
        set(StandardField.userName, userName)
        set(StandardField.password, password)
        set(StandardField.url, url)
        set(StandardField.notes, notes)
        for field in custom {
            set(field.effectiveKey, field.value, protected: field.isProtected)
        }

        let keptKeys = Set(custom.map(\.effectiveKey))
        let removed = original.keys.filter { !StandardField.all.contains($0) && !keptKeys.contains($0) }

        var changes = EntryChanges(fields: fields.isEmpty ? nil : fields,
                                   removeFields: removed.isEmpty ? nil : removed.sorted())
        let newTags = parsedTags
        if let originalTags {
            if newTags != originalTags { changes.tags = newTags }
        } else if !newTags.isEmpty {
            changes.tags = newTags
        }
        if expires != originalExpires { changes.expires = expires }
        // The time only matters while expiry is on.
        if expires && expiry != originalExpiry { changes.expiry = expiry }
        if icon != originalIcon {
            switch icon {
            case .standard(let id): // as KeePass's dialog: a standard icon removes the custom one
                changes.icon = id
                changes.customIcon = ""
            case .custom(let id): changes.customIcon = id
            case .image(let new): changes.customIconPng = new.png
            }
        }
        return changes
    }

    /// Where the date picker starts when expiry is switched on: a year from today.
    private static func defaultExpiry() -> Date {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .year, value: 1, to: today) ?? today
    }
}

extension String {
    /// Byte for byte, as KeePass compares: `==` treats canonically equivalent
    /// strings as equal ("é" and "e" + combining accent), KeePass doesn't.
    func hasSameBytes(as other: String) -> Bool { utf8.elementsEqual(other.utf8) }
}
