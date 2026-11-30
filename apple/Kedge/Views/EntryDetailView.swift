// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI

struct EntryDetailView: View {
    let document: DatabaseDocument
    let entry: EntryRecord
    let index: SnapshotIndex
    let onEdit: () -> Void

    /// Revealed protected values, by field name. Cleared when the entry changes.
    @State private var revealed: [String: String] = [:]

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    ItemIcon(icon: entry.icon, customIcon: entry.customIcon, customIcons: index.customIcons)
                        .font(.title)
                        .frame(width: 32, height: 32)
                    VStack(alignment: .leading) {
                        Text(entry.title.nonEmpty ?? String(localized: "Untitled"))
                            .font(.title2.bold())
                            .textSelection(.enabled)
                        if let group = index.groups[entry.group] {
                            Text(group.name).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                ForEach(entry.fields.filter { $0.key != StandardField.title && $0.key != StandardField.notes }) { field in
                    if !(field.value?.isEmpty ?? (field.length == 0)) {
                        FieldRow(field: field, revealedValue: revealed[field.key]) {
                            await toggleReveal(field)
                        } copy: {
                            await copy(field)
                        }
                    }
                }
            }

            if let notes = entry.field(StandardField.notes), notes.length > 0 {
                Section("Notes") {
                    if notes.protected {
                        // "Protect notes in memory": masked until revealed, like a password.
                        FieldRow(field: notes, revealedValue: revealed[notes.key]) {
                            await toggleReveal(notes)
                        } copy: {
                            await copy(notes)
                        }
                    } else {
                        Text(notes.value ?? "")
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            if !entry.tags.isEmpty {
                Section("Tags") {
                    Text(entry.tags.joined(separator: ", "))
                }
            }

            if !entry.attachments.isEmpty {
                Section("Attachments") {
                    ForEach(entry.attachments) { a in
                        LabeledContent(a.name, value: Int64(a.size).formatted(.byteCount(style: .file)))
                    }
                }
            }

            Section {
                if entry.times.expires {
                    LabeledContent("Expires", value: entry.times.expiry.formatted(date: .abbreviated, time: .shortened))
                }
                LabeledContent("Modified", value: entry.times.modified.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Created", value: entry.times.created.formatted(date: .abbreviated, time: .shortened))
                if entry.historyCount > 0 {
                    LabeledContent("History", value: String(localized: "\(entry.historyCount) versions"))
                }
            }
            .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem {
                Button("Edit", action: onEdit)
                    .keyboardShortcut("e")
                    .disabled(index.isRecycled(entry))
            }
        }
        // Hide revealed values when the entry changes, including edits and
        // merges of the same entry, so nothing stale stays on screen.
        .onChange(of: entry.uuid) { revealed = [:] }
        .onChange(of: document.snapshotVersion) { revealed = [:] }
        .onDisappear { revealed = [:] }
    }

    private func toggleReveal(_ field: FieldRecord) async {
        if revealed[field.key] != nil {
            revealed[field.key] = nil
        } else if let value = await document.secret(field.key, of: entry.uuid) {
            revealed[field.key] = value.utf8String()
        }
    }

    private func copy(_ field: FieldRecord) async {
        if field.protected {
            if let value = await document.secret(field.key, of: entry.uuid) {
                Pasteboard.copy(value.utf8String(), secret: true)
            }
        } else {
            Pasteboard.copy(field.value ?? "", secret: false)
        }
    }
}

private struct FieldRow: View {
    let field: FieldRecord
    let revealedValue: String?
    let reveal: () async -> Void
    let copy: () async -> Void

    private var label: String {
        switch field.key {
        case StandardField.userName: String(localized: "User Name")
        case StandardField.password: String(localized: "Password")
        case StandardField.url: String(localized: "URL")
        default: field.key
        }
    }

    var body: some View {
        LabeledContent(label) {
            HStack {
                valueView
                Spacer()
                if field.protected {
                    Button { Task { await reveal() } } label: {
                        Image(systemName: revealedValue == nil ? "eye" : "eye.slash")
                    }
                    .buttonStyle(.borderless)
                    .help(revealedValue == nil ? "Reveal" : "Hide")
                }
                Button { Task { await copy() } } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help("Copy")
            }
        }
    }

    @ViewBuilder private var valueView: some View {
        if field.protected {
            if let revealedValue {
                Text(revealedValue).font(.body.monospaced()).textSelection(.enabled)
            } else {
                Text(String(repeating: "•", count: min(max(field.length, 6), 16)))
                    .foregroundStyle(.secondary)
            }
        } else if field.key == StandardField.url, let url = URL(string: field.value ?? ""), url.scheme != nil {
            Link(field.value ?? "", destination: url).lineLimit(1)
        } else {
            Text(field.value ?? "").textSelection(.enabled)
        }
    }
}
