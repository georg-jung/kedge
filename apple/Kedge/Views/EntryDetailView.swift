// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import QuickLook
import SwiftUI

struct EntryDetailView: View {
    let document: DatabaseDocument
    let entry: EntryRecord
    let index: SnapshotIndex
    /// Set to show one of the entry's history versions, read-only.
    var version: Int?
    var onEdit: () -> Void = {}
    var onShowHistory: () -> Void = {}

    @State private var revealed = RevealedValues()
    /// A temporary copy of the attachment being previewed in Quick Look.
    @State private var preview: URL?
    /// An attachment shown by Kedge itself, from memory.
    @State private var inline: ShownAttachment?
    /// Only the last preview clicked is shown, whichever read finishes last.
    @State private var previewClicks = 0
    /// The attachment whose removal is being confirmed.
    @State private var removing: AttachmentRecord?

    private struct ShownAttachment: Identifiable {
        let id: String // the attachment's name
        let content: InlinePreview
    }

    /// The entry itself, not a history version, and not in the recycle bin.
    private var editable: Bool { version == nil && !index.isRecycled(entry) }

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
                        FieldRow(field: field, revealedValue: shown(field)) {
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
                        FieldRow(field: notes, revealedValue: shown(notes)) {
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

            if !entry.attachments.isEmpty || editable {
                Section("Attachments") {
                    ForEach(entry.attachments) { attachment in
                        // Not a LabeledContent: that makes the file name the size's
                        // accessibility label, dropping "Size", and macOS 27's audit
                        // calls a name like "recovery-codes.txt" not human-readable.
                        HStack {
                            Text(attachment.name)
                            Spacer()
                            let size = attachment.size.formatted(.byteCount(style: .file))
                            HStack {
                                Text(size)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Size")
                                    .accessibilityValue(size)
                                Button { Task { await showPreview(attachment) } } label: { Label("Preview", systemImage: "eye") }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .help("Preview")
                                    .accessibilityIdentifier("detail.preview")
                                    // Closing one popover must not close the next one. With
                                    // an item, a closing popover keeps its content.
                                    .popover(item: Binding(get: { inline?.id == attachment.name ? inline : nil },
                                                           set: { if $0 == nil, inline?.id == attachment.name { inline = nil } })) { shown in
                                        InlinePreviewView(preview: shown.content)
                                            .frame(width: 560, height: 440)
                                            // A container of its own, so the identifier isn't
                                            // passed on to the Copy button.
                                            .accessibilityElement(children: .contain)
                                            .accessibilityLabel(shown.id)
                                            .accessibilityIdentifier("detail.inlinePreview")
                                    }
                                Button { save(attachment) } label: { Label("Save As…", systemImage: "square.and.arrow.down") }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .help("Save As…")
                                if editable {
                                    Button { removing = attachment } label: { Label("Remove", systemImage: "trash") }
                                        .labelStyle(.iconOnly)
                                        .buttonStyle(.borderless)
                                        .help("Remove")
                                        .accessibilityIdentifier("detail.removeAttachment")
                                }
                            }
                        }
                        .contextMenu {
                            if editable { Button("Remove") { removing = attachment } }
                        }
                    }
                    if editable {
                        Button("Add Attachments…", action: add)
                            .accessibilityIdentifier("detail.addAttachments")
                    }
                }
            }

            Section {
                if entry.times.expires {
                    let expired = entry.times.isExpired(at: .now)
                    LabeledContent {
                        Text(entry.times.expiry.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(expired ? Color.red : Color.secondary)
                    } label: {
                        Text(expired ? "Expired" : "Expires")
                    }
                }
                LabeledContent("Modified", value: entry.times.modified.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Created", value: entry.times.created.formatted(date: .abbreviated, time: .shortened))
                if version == nil, entry.historyCount > 0 {
                    LabeledContent("History") {
                        Button(String(localized: "\(entry.historyCount) versions…"), action: onShowHistory)
                            .buttonStyle(.link)
                            .accessibilityIdentifier("detail.history")
                    }
                }
            }
            .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .confirmationDialog(
            Text("Remove “\(removing?.name ?? "")”?"),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { attachment in
            Button("Remove", role: .destructive) { remove(attachment) }
        } message: { _ in
            Text("It can usually be restored from the entry's history.")
        }
        .toolbar {
            if version == nil {
                ToolbarItem {
                    Button("Edit", action: onEdit)
                        .keyboardShortcut("e")
                        .disabled(index.isRecycled(entry))
                }
            }
        }
        .quickLookPreview($preview)
        // The copy is only for the preview. onChange doesn't run for a view
        // that is going away (lock, closing the window), so remove it there too.
        .onChange(of: preview) { old, _ in if let old { AttachmentFiles.removeTemporaryCopy(old) } }
        // Hiding also drops the strings and cancels reveals still in progress.
        .onChange(of: entry.uuid) {
            revealed.hideAll()
            preview = nil
            inline = nil
            removing = nil
        }
        .onChange(of: document.snapshotVersion) {
            revealed.hideAll()
            inline = nil
            removing = nil
        }
        .onDisappear {
            revealed.hideAll()
            if let preview { AttachmentFiles.removeTemporaryCopy(preview) }
            preview = nil
            inline = nil
            removing = nil
        }
    }

    private func showPreview(_ attachment: AttachmentRecord) async {
        // No copy on disk for a detail that changed or closed meanwhile.
        let request = revealed.request(attachment.name, entry: entry.uuid, version: document.snapshotVersion)
        previewClicks += 1
        let click = previewClicks
        guard let bytes = await document.attachment(attachment.name, of: entry.uuid, version: version),
              revealed.isCurrent(request), click == previewClicks else { return }
        // One viewer at a time. Two reads can finish before onChange sees the
        // first copy, so remove it here.
        if let preview { AttachmentFiles.removeTemporaryCopy(preview) }
        preview = nil
        inline = nil
        if let content = InlinePreview.make(name: attachment.name, bytes: bytes) {
            inline = ShownAttachment(id: attachment.name, content: content)
            return
        }
        do { preview = try AttachmentFiles.temporaryCopy(bytes, named: attachment.name) }
        catch {
            preview = nil
            document.error = error.localizedDescription
        }
    }

    /// The panel comes before the task: a modal panel inside one holds up
    /// every other task, such as a save that a lock is waiting for.
    private func save(_ attachment: AttachmentRecord) {
        guard let url = FilePanels.chooseAttachmentLocation(suggestedName: attachment.name) else { return }
        Task {
            guard let bytes = await document.attachment(attachment.name, of: entry.uuid, version: version) else { return }
            do { try AttachmentFiles.write(bytes, to: url) }
            catch { document.error = error.localizedDescription }
        }
    }

    /// A modal panel, like the app's other panels: no menu command can
    /// put a sheet on the window meanwhile.
    private func add() {
        do {
            let files = try FilePanels.chooseAttachments()
            guard !files.isEmpty else { return }
            let changes = BrowserLogic.addAttachments(files, existing: entry.attachments.map(\.name))
            Task { await document.apply(.updateEntry(entry.uuid, changes: changes)) }
        } catch {
            document.error = error.localizedDescription
        }
    }

    private func remove(_ attachment: AttachmentRecord) {
        Task { await document.apply(.updateEntry(entry.uuid, changes: EntryChanges(removeAttachments: [attachment.name]))) }
    }

    private func shown(_ field: FieldRecord) -> String? {
        revealed.value(field.key, entry: entry.uuid, version: document.snapshotVersion)
    }

    private func toggleReveal(_ field: FieldRecord) async {
        if shown(field) != nil {
            revealed.hide(field.key)
            return
        }
        // For what is shown now: a late answer after the detail changed is dropped.
        let request = revealed.request(field.key, entry: entry.uuid, version: document.snapshotVersion)
        if let value = await document.secret(field.key, of: entry.uuid, version: version) {
            revealed.reveal(value.utf8String(), for: request)
        }
    }

    private func copy(_ field: FieldRecord) async {
        if field.protected {
            if let value = await document.secret(field.key, of: entry.uuid, version: version) {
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
                        revealedValue == nil ? Label("Reveal", systemImage: "eye") : Label("Hide", systemImage: "eye.slash")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(revealedValue == nil ? "Reveal" : "Hide")
                }
                Button { Task { await copy() } } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Copy")
            }
        }
    }

    @ViewBuilder private var valueView: some View {
        if field.protected {
            if let revealedValue {
                // Not selectable: ⌘C would copy it like any text, not as the
                // Copy button does (marked, cleared after a while).
                Text(revealedValue).font(.body.monospaced())
            } else {
                Text(String(repeating: "•", count: min(max(field.length, 6), 16)))
                    .foregroundStyle(.secondary)
            }
        } else if field.key == StandardField.url, let url = BrowserLogic.webURL(field.value ?? "") {
            Link(field.value ?? "", destination: url).lineLimit(1)
        } else {
            Text(field.value ?? "").textSelection(.enabled)
        }
    }
}
