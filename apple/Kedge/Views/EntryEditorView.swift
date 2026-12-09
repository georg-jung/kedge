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

    @State private var form = EditorForm()
    @State private var showPassword = false
    @State private var showGenerator = false
    @State private var loaded = false
    @State private var committing = false


    private var isNew: Bool { if case .new = request { true } else { false } }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Title", text: $form.title)
                        .accessibilityIdentifier("editor.title")
                    TextField("User Name", text: $form.userName)
                        .accessibilityIdentifier("editor.userName")
                    HStack {
                        if showPassword {
                            // Monospace only the value: the label takes the field's font.
                            TextField(text: $form.password) { Text("Password").font(.body) }
                                .font(.body.monospaced())
                                .accessibilityIdentifier("editor.password")
                        } else {
                            SecureField("Password", text: $form.password)
                                .accessibilityIdentifier("editor.password")
                        }
                        Button { showPassword.toggle() } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("editor.showPassword")
                        Button { showGenerator = true } label: { Image(systemName: "wand.and.stars") }
                        .buttonStyle(.borderless)
                        .help("Generate Password")
                        .accessibilityIdentifier("editor.generate")
                        .popover(isPresented: $showGenerator) {
                            PasswordGeneratorView { password in
                                form.password = password
                                showGenerator = false
                            }
                        }
                    }
                    TextField("URL", text: $form.url)
                    TextField("Tags", text: $form.tags, prompt: Text("comma-separated"))
                    Toggle("Expires", isOn: $form.expires)
                    if form.expires {
                        DatePicker("Expiry", selection: $form.expiry)
                    }
                }
                Section("Notes") {
                    TextEditor(text: $form.notes)
                        .font(.body)
                        .frame(minHeight: 80)
                }
                Section("Custom Fields") {
                    ForEach($form.custom) { $field in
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
                            Button { form.custom.removeAll { $0.id == field.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("Add Field") { form.custom.append(EditorForm.CustomField(key: "", value: "", isProtected: false)) }
                }
            }
            .formStyle(.grouped)
            .disabled(!loaded)

            HStack {
                Spacer()
                // Escape and Return can reach the sheet while the generator
                // popover is open: Escape then closes only the popover, and
                // Return doesn't save.
                Button("Cancel", role: .cancel) {
                    if showGenerator { showGenerator = false } else { dismiss() }
                }
                    .accessibilityIdentifier("editor.cancel")
                    .keyboardShortcut(.cancelAction)
                if committing { ProgressView().controlSize(.small) }
                // Disabled while saving (KDF + write can take seconds), so a
                // second click or Return can't add the entry twice.
                Button(isNew ? "Add" : "Save") { Task { await commit() } }
                    .keyboardShortcut(showGenerator ? nil : .defaultAction)
                    .disabled(!loaded || !form.customKeysValid || committing)
                    .accessibilityIdentifier("editor.commit")
            }
            .padding()
        }
        .frame(minWidth: 480, minHeight: 520)
        .task { await load() }
        .onAppear { document.editorOpened() }
        .onDisappear { document.editorClosed() }
    }

    private func load() async {
        guard case .edit(let entry) = request else {
            form = .new(defaultUserName: document.snapshot?.database.defaultUserName ?? "")
            loaded = true
            return
        }
        var values: [String: String] = [:]
        for field in entry.fields where field.protected {
            // Any field can be protected, standard ones included. If a value
            // can't be fetched, don't open the editor: saving would blank it.
            guard let secret = await document.secret(field.key, of: entry.uuid) else {
                dismiss()
                return
            }
            values[field.key] = secret.utf8String()
        }
        form = .edit(fields: entry.fields, values: values, tags: entry.tags,
                     expires: entry.times.expires, expiry: entry.times.expiry)
        loaded = true
    }

    private func commit() async {
        guard !committing else { return }
        committing = true
        defer { committing = false }
        let changes = form.changes
        switch request {
        case .new(let group):
            if let result = await document.apply(.addEntry(group: group, changes: changes)) {
                onDone(result.created)
                dismiss()
            }
        case .edit(let entry):
            if changes.isEmpty { dismiss(); return }
            if await document.apply(.updateEntry(entry.uuid, changes: changes)) != nil {
                onDone(nil)
                dismiss()
            }
        }
    }
}
