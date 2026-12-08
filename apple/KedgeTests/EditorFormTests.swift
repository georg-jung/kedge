// SPDX-License-Identifier: GPL-2.0-or-later
//
// The editor sends only what the user changed.
import Foundation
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
                    expires: Bool = false) -> EditorForm {
    let fields = [field("Title", "Example"), field("UserName", "alice"), field("Password", nil, protected: true),
                  field("URL", "https://example.com"), field("Notes", "")] + custom
    var all = values
    all["Password"] = all["Password"] ?? "s3cret"
    return EditorForm.edit(fields: fields, values: all, tags: tags, expires: expires, expiry: storedExpiry)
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
        form.expiry = storedExpiry.addingTimeInterval(86_400.75)
        #expect(form.changes == EntryChanges(expires: true, expiry: storedExpiry.addingTimeInterval(86_400)))

        var expiring = loaded(expires: true)
        #expect(expiring.expiry == storedExpiry)
        #expect(expiring.changes.isEmpty)
        expiring.expiry = storedExpiry.addingTimeInterval(0.5) // same whole second
        #expect(expiring.changes.isEmpty)
        expiring.expiry = storedExpiry.addingTimeInterval(60)
        expiring.expires = false // switching off doesn't send the time
        #expect(expiring.changes == EntryChanges(expires: false))
    }

    @Test func newEntrySendsExpiryOnlyIfOn() {
        var form = EditorForm.new(defaultUserName: "")
        #expect(form.changes.expires == nil && form.changes.expiry == nil)
        form.expires = true
        #expect(form.expiry > Date().addingTimeInterval(300 * 86_400))
        #expect(form.changes.expiry == form.expiry)
        form.expiry = Date(timeIntervalSince1970: 2_000_000_000.9)
        #expect(form.changes.expires == true)
        #expect(form.changes.expiry == Date(timeIntervalSince1970: 2_000_000_000))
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
