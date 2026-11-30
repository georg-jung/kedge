// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import SwiftUI

enum EditorRequest: Identifiable {
    case new(group: ItemID)
    case edit(EntryRecord)

    var id: String {
        switch self {
        case .new(let group): "new-\(group)"
        case .edit(let entry): entry.uuid
        }
    }
}

/// Add or edit an entry. Only changed fields are sent to the engine, which
/// creates the history backup and touches the entry like KeePass does.
struct EntryEditorView: View {
    let document: DatabaseDocument
    let request: EditorRequest
    let onDone: (ItemID?) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var userName = ""
    @State private var password = ""
    @State private var url = ""
    @State private var notes = ""
    @State private var tags = ""
    @State private var custom: [CustomField] = []
    @State private var showPassword = false
    @State private var original: [String: String] = [:]
    @State private var originalProtection: [String: Bool] = [:]
    @State private var loaded = false
    @State private var committing = false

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

    private var isNew: Bool { if case .new = request { true } else { false } }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("User Name", text: $userName)
                    HStack {
                        if showPassword {
                            TextField("Password", text: $password).font(.body.monospaced())
                        } else {
                            SecureField("Password", text: $password)
                        }
                        Button { showPassword.toggle() } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                    }
                    TextField("URL", text: $url)
                    TextField("Tags", text: $tags, prompt: Text("comma-separated"))
                }
                Section("Notes") {
                    TextEditor(text: $notes)
                        .font(.body)
                        .frame(minHeight: 80)
                }
                Section("Custom Fields") {
                    ForEach($custom) { $field in
                        HStack {
                            TextField("Name", text: $field.key).frame(maxWidth: 140)
                            if field.isProtected {
                                SecureField("Value", text: $field.value)
                            } else {
                                TextField("Value", text: $field.value)
                            }
                            Toggle(isOn: $field.isProtected) { Image(systemName: "lock") }
                                .toggleStyle(.button)
                                .help("Protect in memory and hide by default")
                            Button { custom.removeAll { $0.id == field.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("Add Field") { custom.append(CustomField(key: "", value: "", isProtected: false)) }
                }
            }
            .formStyle(.grouped)
            .disabled(!loaded)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if committing { ProgressView().controlSize(.small) }
                // Disabled while saving (KDF + write can take seconds), so a
                // second click or Return can't add the entry twice.
                Button(isNew ? "Add" : "Save") { Task { await commit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!loaded || !customKeysValid || committing)
            }
            .padding()
        }
        .frame(minWidth: 480, minHeight: 520)
        .task { await load() }
    }

    private var customKeysValid: Bool {
        let keys = custom.map(\.effectiveKey)
        return !keys.contains(where: { $0.isEmpty || StandardField.all.contains($0) }) && Set(keys).count == keys.count
    }

    private func load() async {
        guard case .edit(let entry) = request else {
            userName = document.snapshot?.database.defaultUserName ?? ""
            loaded = true
            return
        }
        tags = entry.tags.joined(separator: ", ")
        for field in entry.fields {
            var value = field.value ?? ""
            if field.protected {
                // Any field can be protected, standard ones included. If a value
                // can't be fetched, don't open the editor: saving would blank it.
                guard let secret = await document.secret(field.key, of: entry.uuid) else {
                    dismiss()
                    return
                }
                value = secret.utf8String()
            }
            original[field.key] = value
            originalProtection[field.key] = field.protected
        }
        title = original[StandardField.title] ?? ""
        userName = original[StandardField.userName] ?? ""
        password = original[StandardField.password] ?? ""
        url = original[StandardField.url] ?? ""
        notes = original[StandardField.notes] ?? ""
        custom = entry.customFields.map {
            CustomField(originalKey: $0.key, key: $0.key, value: original[$0.key] ?? "", isProtected: $0.protected)
        }
        loaded = true
    }

    private func commit() async {
        guard !committing else { return }
        committing = true
        defer { committing = false }
        var fields: [String: FieldValue] = [:]
        func set(_ key: String, _ value: String, protected: Bool? = nil) {
            if original[key] != value || (protected != nil && originalProtection[key] != protected) {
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

        let newTags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var changes = EntryChanges(fields: fields.isEmpty ? nil : fields,
                                   removeFields: removed.isEmpty ? nil : removed.sorted())
        switch request {
        case .new(let group):
            changes.tags = newTags.isEmpty ? nil : newTags
            if let result = await document.apply(.addEntry(group: group, changes: changes)) {
                onDone(result.created)
                dismiss()
            }
        case .edit(let entry):
            if newTags != entry.tags { changes.tags = newTags }
            if changes.isEmpty { dismiss(); return }
            if await document.apply(.updateEntry(entry.uuid, changes: changes)) != nil {
                onDone(nil)
                dismiss()
            }
        }
    }
}
