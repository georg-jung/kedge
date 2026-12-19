// SPDX-License-Identifier: GPL-2.0-or-later
//
// The editor sends only what the user changed.
import AppKit
import KedgeCore
import Testing
@testable import Kedge

private func field(_ key: String, _ value: String?, protected: Bool = false) -> FieldRecord {
    let json: [String: Any] = value.map { ["key": key, "protected": protected, "value": $0, "length": $0.count] }
        ?? ["key": key, "protected": protected, "length": 0]
    return try! JSONDecoder().decode(FieldRecord.self, from: JSONSerialization.data(withJSONObject: json))
}

/// An entry as loaded: standard fields plus custom ones; protected values in `values`.
private let storedExpiry = Date(timeIntervalSince1970: 1_900_000_000)

private func loaded(custom: [FieldRecord] = [], values: [String: String] = [:], tags: [String] = [],
                    expires: Bool = false, icon: Int = 0, customIcon: ItemID? = nil) -> EditorForm {
    let fields = [field("Title", "Example"), field("UserName", "alice"), field("Password", nil, protected: true),
                  field("URL", "https://example.com"), field("Notes", "")] + custom
    var all = values
    all["Password"] = all["Password"] ?? "s3cret"
    return EditorForm.edit(fields: fields, values: all, tags: tags, expires: expires, expiry: storedExpiry,
                           icon: icon, customIcon: customIcon)
}

@Suite struct EditorFormTests {
    @Test func newEntryPrefillsTheDefaultUserNameAndSendsAllStandardFields() {
        var form = EditorForm.new(defaultUserName: "alice")
        #expect(form.userName == "alice")
        form.title = "New"
        let changes = form.changes
        #expect(Set(changes.fields.map { Array($0.keys) } ?? []) == Set(StandardField.all))
        #expect(changes.fields?["Title"]?.value == "New")
        #expect(changes.tags == nil)
        #expect(changes.expires == nil && changes.expiry == nil)
        form.expires = true
        #expect(form.expiry > Date().addingTimeInterval(300 * 86_400))
        #expect(form.changes.expires == true && form.changes.expiry == form.expiry)
        form.tags = "a, ,b"
        #expect(form.changes.tags == ["a", "b"])
    }

    @Test func unchangedEntryProducesNoChanges() {
        let form = loaded(custom: [field("PIN", nil, protected: true)], values: ["PIN": "1234"], tags: ["x"])
        #expect(form.password == "s3cret")
        #expect(form.changes.isEmpty)
    }

    @Test func onlyEditedFieldsAreSent() {
        var form = loaded()
        form.title = "Renamed"
        form.password = "new"
        let changes = form.changes
        #expect(Set(changes.fields.map { Array($0.keys) } ?? []) == ["Title", "Password"])
        #expect(changes.fields?["Password"]?.protected == nil) // keeps the field's protection
        #expect(changes.removeFields == nil)
        #expect(changes.tags == nil)
    }

    @Test func customFieldNamesAreKeptVerbatimUnlessRenamed() {
        // A name with surrounding spaces, as KeePass allows; {S: Name } references depend on it.
        var form = loaded(custom: [field(" Name ", "v")])
        form.title = "Other"
        #expect(form.changes.removeFields == nil)
        #expect(form.changes.fields?[" Name "] == nil)

        form.custom[0].key = " Renamed "
        let changes = form.changes
        #expect(changes.removeFields == [" Name "])
        #expect(changes.fields?["Renamed"]?.value == "v") // new names are trimmed
    }

    /// KeePass compares bytes: a canonically equivalent password ("é" as one
    /// code point instead of "e" + combining accent) is a change.
    @Test func canonicallyEquivalentValuesAreChanges() {
        var form = loaded(values: ["Password": "caf\u{65}\u{301}"])
        #expect(form.changes.isEmpty)
        form.password = "caf\u{e9}"
        #expect(form.password == "caf\u{65}\u{301}") // equal to Swift
        #expect(form.changes.fields?["Password"]?.value.hasSameBytes(as: "caf\u{e9}") == true)
    }

    @Test func protectionChangeAloneIsSent() {
        var form = loaded(custom: [field("Hint", "h")])
        form.custom[0].isProtected = true
        #expect(form.changes.fields?["Hint"] == FieldValue("h", protected: true))
    }

    @Test func removedCustomFieldsAreRemoved() {
        var form = loaded(custom: [field("A", "1"), field("B", "2")])
        form.custom.removeAll { $0.key == "A" }
        #expect(form.changes.removeFields == ["A"])
        #expect(form.changes.fields == nil)
    }

    @Test func tagChangesAreDetected() {
        var form = loaded(tags: ["work", "important"])
        #expect(form.tags == "work, important")
        form.tags = "work,important"
        #expect(form.changes.tags == nil)
        form.tags = "work"
        #expect(form.changes.tags == ["work"])
        form.tags = ""
        #expect(form.changes.tags == [])
    }

    @Test func expiryIsSentOnlyWhenChanged() {
        var form = loaded()
        // Not expiring: the stored time isn't offered, the picker starts a year ahead.
        #expect(form.expiry > Date().addingTimeInterval(300 * 86_400))
        form.expires = true
        #expect(form.changes == EntryChanges(expires: true, expiry: form.expiry))
        form.expiry = storedExpiry.addingTimeInterval(86_400)
        #expect(form.changes == EntryChanges(expires: true, expiry: storedExpiry.addingTimeInterval(86_400)))

        var expiring = loaded(expires: true)
        #expect(expiring.expiry == storedExpiry)
        #expect(expiring.changes.isEmpty)
        expiring.expiry = storedExpiry.addingTimeInterval(60)
        #expect(expiring.changes == EntryChanges(expiry: storedExpiry.addingTimeInterval(60)))
        expiring.expires = false // switching off doesn't send the time
        #expect(expiring.changes == EntryChanges(expires: false))
    }

    @Test func iconIsSentOnlyWhenChanged() {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let image = NewCustomIcon(png: png, image: NSImage())
        var plain = loaded(icon: 1)
        #expect(plain.icon == .standard(1))
        plain.icon = .custom("icon-1")
        #expect(plain.changes == EntryChanges(customIcon: "icon-1"))
        plain.icon = .image(image)
        #expect(plain.changes == EntryChanges(customIconPng: png))
        plain.icon = .standard(1)
        #expect(plain.changes.isEmpty)
        plain.icon = .standard(66)
        #expect(plain.changes == EntryChanges(customIcon: "", icon: 66))

        // A custom icon goes when a standard one is chosen, as in KeePass.
        var custom = loaded(icon: 1, customIcon: "icon-1")
        #expect(custom.icon == .custom("icon-1"))
        #expect(custom.changes.isEmpty)
        custom.icon = .standard(1)
        #expect(custom.changes == EntryChanges(customIcon: "", icon: 1))
        custom.icon = .standard(66)
        #expect(custom.changes == EntryChanges(customIcon: "", icon: 66))

        // A new entry shows the icon the engine will give it, and sends one only if chosen.
        var new = EditorForm.new(defaultUserName: "", icon: 1)
        #expect(new.icon == .standard(1))
        #expect(new.changes.customIcon == nil && new.changes.customIconPng == nil && new.changes.icon == nil)
        new.icon = .standard(0)
        #expect(new.changes.icon == 0 && new.changes.customIcon == "")
        new.icon = .image(image)
        #expect(new.changes.customIconPng == png)
    }

    @Test func customFieldNamesMustBeValid() {
        var form = loaded()
        form.custom = [.init(key: "A", value: "", isProtected: false)]
        #expect(form.customKeysValid)
        form.custom.append(.init(key: " A ", value: "", isProtected: false)) // duplicate after trimming
        #expect(!form.customKeysValid)
        form.custom = [.init(key: "  ", value: "", isProtected: false)]
        #expect(!form.customKeysValid)
        form.custom = [.init(key: "Password", value: "", isProtected: false)]
        #expect(!form.customKeysValid)
    }
}
