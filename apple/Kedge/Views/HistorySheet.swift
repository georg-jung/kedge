// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import SwiftUI

/// An entry's earlier versions, newest first. The selected one is shown
/// read-only (its secrets can be revealed and copied) and can be restored,
/// as in KeePass.
struct HistorySheet: View {
    let document: DatabaseDocument
    let entry: EntryRecord
    let index: SnapshotIndex

    /// Oldest first, as the engine indexes them.
    @State private var versions: [EntryRecord] = []
    /// The snapshot the versions were read from: a save that merged
    /// another version may have changed the list since.
    @State private var loadedFrom = -1
    @State private var selection: Int?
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
                    .disabled(selection == nil || loadedFrom != document.snapshotVersion || index.isRecycled(entry))
                    .help("Make this version the current one; the current one is kept in the history.")
                    .accessibilityIdentifier("history.restore")
            }
            .padding()
        }
        .frame(minWidth: 600, minHeight: 420)
        .task(id: document.snapshotVersion) {
            let from = document.snapshotVersion
            let read = await document.history(of: entry.uuid)
            guard !Task.isCancelled else { return }
            versions = read
            loadedFrom = from
            selection = versions.indices.last
        }
    }

    private func restore() {
        guard let selection else { return }
        dismiss()
        Task { await document.apply(.restoreEntry(entry.uuid, version: selection)) }
    }
}
