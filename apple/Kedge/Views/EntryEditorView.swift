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
    /// The database's custom icons, for the icon popover.
    let index: SnapshotIndex
    let onDone: (ItemID?) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var form = EditorForm()
    @State private var showPassword = false
    @State private var showGenerator = false
    @State private var showIconPicker = false
    @State private var loaded = false
    @State private var committing = false


    private var isNew: Bool { if case .new = request { true } else { false } }

    /// A popover is open: Escape and Return are for it, not for the sheet.
    private var popoverOpen: Bool { showGenerator || showIconPicker }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack {
                        TextField("Title", text: $form.title)
                            .accessibilityIdentifier("editor.title")
                        Button { showIconPicker = true } label: {
                            Label {
                                Text("Change Icon")
                            } icon: {
                                EditorIcon(icon: form.icon, index: index)
                            }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Change Icon")
                        .accessibilityIdentifier("editor.icon")
                        .popover(isPresented: $showIconPicker) {
                            IconPicker(icon: $form.icon, index: index) { showIconPicker = false }
                        }
                    }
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
                            showPassword ? Label("Hide Password", systemImage: "eye.slash")
                                : Label("Show Password", systemImage: "eye")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help(showPassword ? Text("Hide Password") : Text("Show Password"))
                        .accessibilityIdentifier("editor.showPassword")
                        Button { showGenerator = true } label: { Label("Generate Password", systemImage: "wand.and.stars") }
                            .labelStyle(.iconOnly)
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
                        .accessibilityLabel("Notes")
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
                            Toggle(isOn: $field.isProtected) { Label("Protected", systemImage: "lock") }
                                .labelStyle(.iconOnly)
                                .toggleStyle(.button)
                                .help("Protect in memory and hide by default")
                            Button { form.custom.removeAll { $0.id == field.id } } label: { Label("Remove Field", systemImage: "minus.circle") }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .help("Remove Field")
                        }
                    }
                    Button("Add Field") { form.custom.append(EditorForm.CustomField(key: "", value: "", isProtected: false)) }
                }
            }
            .formStyle(.grouped)
            .disabled(!loaded)

            HStack {
                Spacer()
                // Escape and Return can reach the sheet while a popover is
                // open: Escape then closes only the popover, and Return
                // doesn't save.
                Button("Cancel", role: .cancel) {
                    if popoverOpen {
                        showGenerator = false
                        showIconPicker = false
                    } else {
                        dismiss()
                    }
                }
                    .accessibilityIdentifier("editor.cancel")
                    .layoutTag("editor.cancel")
                    .keyboardShortcut(.cancelAction)
                if committing { ProgressView().controlSize(.small) }
                // Disabled while saving (KDF + write can take seconds), so a
                // second click or Return can't add the entry twice.
                Button(isNew ? "Add" : "Save") { Task { await commit() } }
                    .keyboardShortcut(popoverOpen ? nil : .defaultAction)
                    .disabled(!loaded || !form.customKeysValid || committing)
                    .accessibilityIdentifier("editor.commit")
                    .layoutTag("editor.commit")
            }
            .padding()
        }
        .frame(minWidth: 480, minHeight: 520)
        .task { await load() }
        .onAppear { document.editorOpened() }
        .onDisappear { document.editorClosed() }
        .showsErrors(of: document)
    }

    private func load() async {
        let entry: EntryRecord
        switch request {
        case .new(let group):
            form = .new(defaultUserName: document.snapshot?.database.defaultUserName ?? "",
                        icon: KeePassIcon.newEntryIcon(groupIcon: index.groups[group]?.icon))
            loaded = true
            return
        case .edit(let edited): entry = edited
        }
        var values: [String: String] = [:]
        for field in entry.fields where field.protected {
            // Any field can be protected, standard ones included. If a value
            // can't be fetched, don't open the editor: saving would blank it.
            guard let secret = await document.secret(field.key, of: entry.uuid) else {
                document.errorsShownInSheet = false // the window says why: this sheet is closing
                dismiss()
                return
            }
            values[field.key] = secret.utf8String()
        }
        form = .edit(fields: entry.fields, values: values, tags: entry.tags,
                     expires: entry.times.expires, expiry: entry.times.expiry, icon: entry.icon,
                     customIcon: entry.customIcon)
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
