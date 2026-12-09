// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import SwiftUI

/// An entry's earlier versions, newest first. The selected one is shown
/// read-only (its secrets can be revealed and copied) and can be restored,
/// as in KeePass.
struct HistorySheet: View {
    let document: DatabaseDocument
    let entryID: ItemID
    let index: SnapshotIndex

    /// Oldest first, as the engine indexes them. Read again after every
    /// change: a save that merged another version can change the list.
    @State private var versions: [EntryRecord] = []
    @State private var selection: Int?
    @State private var restoring = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                List(Array(versions.indices.reversed()), id: \.self, selection: $selection) { i in
                    VStack(alignment: .leading) {
                        Text(versions[i].times.modified.formatted(date: .abbreviated, time: .shortened))
                        Text(versions[i].title.nonEmpty ?? String(localized: "Untitled"))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Versions")
                .frame(minWidth: 180, idealWidth: 220)
                Group {
                    if let selection, versions.indices.contains(selection) {
                        EntryDetailView(document: document, entry: versions[selection], index: index, version: selection)
                            .id(selection) // nothing revealed carries over to another version
                    } else {
                        ContentUnavailableView("No Version Selected", systemImage: "clock.arrow.circlepath")
                    }
                }
                .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Restore", action: restore)
                    // Also when a merge moved it to the recycle bin or removed it meanwhile.
                    .disabled(selection == nil || index.entries[entryID].map(index.isRecycled) ?? true)
                    .help("Make this version the current one; the current one is kept in the history.")
                    .accessibilityIdentifier("history.restore")
            }
            .padding()
        }
        .frame(minWidth: 600, minHeight: 420)
        .task(id: document.snapshotVersion) {
            // A merge removed the entry: nothing left to show.
            guard document.snapshot?.entries.contains(where: { $0.uuid == entryID }) == true else { return dismiss() }
            let read = await document.history(of: entryID)
            // Keep the selection unless the list changed (a merge).
            guard !Task.isCancelled, read != versions else { return }
            versions = read
            selection = versions.indices.last
        }
        .onAppear { document.errorsShownInSheet = true }
        .onDisappear { document.errorsShownInSheet = false }
        .alert("Kedge", isPresented: Binding(get: { document.error != nil && document.errorsShownInSheet }, set: { if !$0 { document.error = nil } })) {
            Button("OK") { document.error = nil }
        } message: {
            Text(document.error ?? "")
        }
    }

    private func restore() {
        guard let selection, !restoring else { return }
        restoring = true
        // An error from the restore goes to the window's alert: this sheet is closing.
        document.errorsShownInSheet = false
        dismiss()
        Task { await document.apply(.restoreEntry(entryID, version: selection)) }
    }
}
