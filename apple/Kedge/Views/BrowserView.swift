// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI

/// Makes the search state obvious: what is being searched, how many
/// results, and a way back to browsing.
private struct SearchHeader: View {
    let query: String
    let sections: [EntrySection]
    /// Set when a group is selected: its matches are listed first.
    let groupName: String?
    let clear: () -> Void

    private var summary: String { BrowserLogic.searchSummary(query: query, sections: sections, groupName: groupName) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            Text(summary)
                .accessibilityIdentifier("search.summary")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(action: clear) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Clear Search")
            .accessibilityIdentifier("search.clear")
            .keyboardShortcut(.cancelAction)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

struct BrowserView: View {
    @Bindable var document: DatabaseDocument
    @State private var index = SnapshotIndex()
    @State private var indexVersion = -1
    @State private var sections: [EntrySection] = []
    @State private var sidebarSelection: SidebarItem? = .allEntries
    @State private var entrySelection: ItemID?
    @State private var searchText = ""
    @State private var sortOrder = [KeyPathComparator(\EntryRow.title, comparator: .localizedStandard)]
    @State private var editor: EditorRequest?
    @State private var confirmDeletion: DeletionTarget?

    var body: some View {
        NavigationSplitView {
            SidebarView(index: index, selection: $sidebarSelection, onDelete: delete)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } content: {
            VStack(spacing: 0) {
                if isSearching {
                    SearchHeader(query: searchText.trimmingCharacters(in: .whitespaces), sections: sections,
                                 groupName: searchGroupName) {
                        searchText = ""
                    }
                    Divider()
                }
                EntryTable(sections: sections, index: index, selection: $entrySelection,
                           sortOrder: $sortOrder, document: document, onDelete: delete) { id in
                    if let entry = index.entries[id], !index.isRecycled(entry) { editor = .edit(entry) }
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 320)
            // Not on the same view as the editor sheet: stacked sheet-style
            // presentations on one view confuse SwiftUI's dismissal.
            .confirmationDialog(
                Text("Delete “\(confirmDeletion.map(index.name) ?? "")” permanently?"),
                isPresented: Binding(get: { confirmDeletion != nil }, set: { if !$0 { confirmDeletion = nil } }),
                presenting: confirmDeletion
            ) { target in
                Button("Delete", role: .destructive) { perform(target) }
            } message: { _ in
                Text("This can't be undone.")
            }
        } detail: {
            if let id = entrySelection, let entry = index.entries[id] {
                EntryDetailView(document: document, entry: entry, index: index) {
                    editor = .edit(entry)
                }
            } else {
                ContentUnavailableView("No Entry Selected", systemImage: "key")
            }
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: Text("Search"))
        .toolbar {
            ToolbarItemGroup {
                Button { newEntry() } label: { Label("New Entry", systemImage: "plus") }
                    .help("New Entry (⌘N)")
                if document.isSaving {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .sheet(item: $editor) { request in
            EntryEditorView(document: document, request: request) { created in
                if let created { entrySelection = created }
            }
        }
        // Rows are derived only when their inputs change, not on every
        // body evaluation (e.g. selecting an entry).
        .onChange(of: rowQuery, initial: true) {
            if indexVersion != document.snapshotVersion {
                indexVersion = document.snapshotVersion
                index = document.snapshot.map(SnapshotIndex.init) ?? SnapshotIndex()
                if let id = entrySelection, index.entries[id] == nil { entrySelection = nil }
                // A selected group can disappear (deleted, or removed by a merge).
                if case .group(let id) = sidebarSelection, index.groups[id] == nil { sidebarSelection = .allEntries }
            }
            sections = makeSections()
        }
        .onChange(of: document.newEntryRequests) { newEntry() }
    }

    /// Moving to the recycle bin needs no confirmation (like the Trash);
    /// permanent deletion does.
    private func delete(_ target: DeletionTarget) {
        if index.deletesPermanently(target) { confirmDeletion = target } else { perform(target) }
    }

    private func perform(_ target: DeletionTarget) {
        Task {
            switch target {
            case .entry(let id): await document.apply(.deleteEntry(id))
            case .group(let id): await document.apply(.deleteGroup(id))
            }
        }
    }

    private var targetGroupForNewEntry: ItemID? {
        BrowserLogic.targetGroupForNewEntry(index: index, selection: sidebarSelection)
    }

    private func newEntry() {
        guard let group = targetGroupForNewEntry else { return }
        editor = .new(group: group)
    }

    private var isSearching: Bool { BrowserLogic.isSearching(searchText) }

    /// The group whose matches are listed first, if any.
    private var searchGroupName: String? {
        BrowserLogic.searchGroupName(index: index, selection: sidebarSelection)
    }

    private struct RowQuery: Equatable {
        var version: Int
        var search: String
        var selection: SidebarItem?
        var sortOrder: [KeyPathComparator<EntryRow>]
    }

    private var rowQuery: RowQuery {
        RowQuery(version: document.snapshotVersion, search: searchText, selection: sidebarSelection, sortOrder: sortOrder)
    }

    private func makeSections() -> [EntrySection] {
        BrowserLogic.sections(index: index, search: searchText, selection: sidebarSelection, sortOrder: sortOrder)
    }
}

struct SidebarView: View {
    let index: SnapshotIndex
    @Binding var selection: SidebarItem?
    let onDelete: (DeletionTarget) -> Void
    /// Expansion is UI state. It starts from KeePass's stored IsExpanded but
    /// toggling doesn't modify the database.
    @State private var expanded: Set<ItemID> = []
    @State private var initialized: Set<ItemID> = []

    var body: some View {
        List(selection: $selection) {
            Section {
                Label("All Entries", systemImage: "tray.full")
                    .tag(SidebarItem.allEntries)
                if let root = index.rootGroup, !(index.rowsByGroup[root] ?? []).isEmpty {
                    // Entries directly in the root group (the database itself).
                    Label(index.groups[root]?.name.nonEmpty ?? String(localized: "Top Level"), systemImage: "tray")
                        .tag(SidebarItem.group(root))
                }
            }
            Section(index.groups[index.rootGroup ?? ""]?.name ?? String(localized: "Groups")) {
                ForEach(index.topLevelGroups) { node in
                    GroupRow(node: node, index: index, expanded: $expanded, onDelete: onDelete)
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("sidebar")
        .onChange(of: index.groups.count, initial: true) { applyStoredExpansion() }
    }

    /// Adopt KeePass's IsExpanded for groups we haven't seen yet.
    private func applyStoredExpansion() {
        for (id, group) in index.groups where !initialized.contains(id) {
            initialized.insert(id)
            if group.isExpanded { expanded.insert(id) }
        }
    }
}

private struct GroupRow: View {
    let node: GroupNode
    let index: SnapshotIndex
    @Binding var expanded: Set<ItemID>
    let onDelete: (DeletionTarget) -> Void

    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: Binding(
                get: { expanded.contains(node.id) },
                set: { if $0 { expanded.insert(node.id) } else { expanded.remove(node.id) } }
            )) {
                ForEach(children) { child in
                    // AnyView breaks the recursive opaque type.
                    AnyView(GroupRow(node: child, index: index, expanded: $expanded, onDelete: onDelete))
                }
            } label: {
                label
            }
        } else {
            label
        }
    }

    private var label: some View {
        Label {
            Text(node.name)
        } icon: {
            if let image = node.image {
                Image(nsImage: image).resizable().frame(width: 16, height: 16)
            } else {
                Image(systemName: KeePassIcon.symbol(node.icon))
            }
        }
        .tag(SidebarItem.group(node.id))
        .contextMenu {
            Button(index.deletesPermanently(.group(node.id)) ? "Delete Permanently…" : "Move to Recycle Bin",
                   role: .destructive) {
                onDelete(.group(node.id))
            }
        }
    }
}

struct EntryTable: View {
    let sections: [EntrySection]
    let index: SnapshotIndex
    @Binding var selection: ItemID?
    @Binding var sortOrder: [KeyPathComparator<EntryRow>]
    let document: DatabaseDocument
    let onDelete: (DeletionTarget) -> Void
    let onOpen: (ItemID) -> Void

    var body: some View {
        table
            .contextMenu(forSelectionType: ItemID.self) { ids in
                if let id = ids.first, let entry = index.entries[id] {
                    EntryActions(document: document, entry: entry, index: index, onDelete: onDelete)
                }
            } primaryAction: { ids in
                if let id = ids.first { onOpen(id) }
            }
            .overlay {
                if sections.allSatisfy(\.rows.isEmpty) { ContentUnavailableView("No Entries", systemImage: "key") }
            }
            .onDeleteCommand {
                if let id = selection { onDelete(.entry(id)) }
            }
            .accessibilityIdentifier("entries")
    }

    @ViewBuilder private var table: some View {
        if sections.count == 1, sections[0].title == nil {
            Table(sections[0].rows, selection: $selection, sortOrder: $sortOrder) { columns }
        } else {
            Table(of: EntryRow.self, selection: $selection, sortOrder: $sortOrder) {
                columns
            } rows: {
                ForEach(sections) { section in
                    Section(section.title ?? "") {
                        ForEach(section.rows) { TableRow($0) }
                    }
                }
            }
        }
    }

    @TableColumnBuilder<EntryRow, KeyPathComparator<EntryRow>>
    private var columns: some TableColumnContent<EntryRow, KeyPathComparator<EntryRow>> {
        TableColumn("Title", value: \.title, comparator: .localizedStandard) { row in
            Label {
                Text(row.title.nonEmpty ?? String(localized: "Untitled"))
            } icon: {
                if let image = row.image {
                    Image(nsImage: image).resizable().frame(width: 16, height: 16)
                } else {
                    Image(systemName: KeePassIcon.symbol(row.icon))
                }
            }
        }
        TableColumn("User Name", value: \.userName, comparator: .localizedStandard) { row in
            Text(row.userName).foregroundStyle(.secondary)
        }
    }
}

/// Copy and delete actions for an entry's context menu.
struct EntryActions: View {
    let document: DatabaseDocument
    let entry: EntryRecord
    let index: SnapshotIndex
    let onDelete: (DeletionTarget) -> Void

    var body: some View {
        Button("Copy User Name") { Pasteboard.copy(entry.userName, secret: false) }
            .disabled(entry.userName.isEmpty)
        Button("Copy Password") {
            Task {
                if let pw = await document.secret(StandardField.password, of: entry.uuid) {
                    Pasteboard.copy(pw.utf8String(), secret: true)
                }
            }
        }
        if let url = URL(string: entry.url), url.scheme != nil {
            Button("Open URL") { NSWorkspace.shared.open(url) }
        }
        Divider()
        Button(index.deletesPermanently(.entry(entry.uuid)) ? "Delete Permanently…" : "Move to Recycle Bin",
               role: .destructive) {
            onDelete(.entry(entry.uuid))
        }
    }
}
