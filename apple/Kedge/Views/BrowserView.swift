// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import KedgeCore
import SwiftUI

/// Everything the browser shows, derived once per snapshot so that views
/// only do lookups.
struct SnapshotIndex {
    var groups: [ItemID: GroupRecord] = [:]
    var entries: [ItemID: EntryRecord] = [:]
    var customIcons: [ItemID: NSImage] = [:]
    /// Child groups of the root: the root group is the database itself.
    var topLevelGroups: [GroupNode] = []
    var recycleBin: ItemID?
    var recycleBinEnabled = true
    var rootGroup: ItemID?
    /// Rows for "All Entries" (everything outside the recycle bin).
    var allRows: [EntryRow] = []
    /// Rows of the entries directly in each group.
    var rowsByGroup: [ItemID: [EntryRow]] = [:]
    private var recycled: Set<ItemID> = []

    init() {}

    init(_ s: Snapshot) {
        groups = Dictionary(uniqueKeysWithValues: s.groups.map { ($0.uuid, $0) })
        entries = Dictionary(uniqueKeysWithValues: s.entries.map { ($0.uuid, $0) })
        for icon in s.customIcons {
            if let image = NSImage(data: icon.png) { customIcons[icon.uuid] = image }
        }
        recycleBin = s.database.recycleBinGroup
        recycleBinEnabled = s.database.recycleBinEnabled
        rootGroup = s.rootGroup
        if let root = groups[s.rootGroup] {
            topLevelGroups = root.groups.compactMap { groups[$0] }.map(node)
        }
        if let recycleBin { recycled = descendants(of: recycleBin) }

        for entry in s.entries {
            let row = EntryRow(entry, icon: entry.customIcon.flatMap { customIcons[$0] })
            rowsByGroup[entry.group, default: []].append(row)
            if !recycled.contains(entry.group) { allRows.append(row) }
        }
    }

    func isRecycled(_ entry: EntryRecord) -> Bool { recycled.contains(entry.group) }
    func isInRecycleBin(_ group: ItemID) -> Bool { recycled.contains(group) }

    /// Mirrors the engine's (KeePass's) rule: delete permanently if the
    /// recycle bin is off, or the item is in it (or contains it).
    func deletesPermanently(_ target: DeletionTarget) -> Bool {
        guard recycleBinEnabled else { return true }
        switch target {
        case .entry(let id): return entries[id].map(isRecycled) ?? false
        case .group(let id): return recycled.contains(id) || (recycleBin.map { descendants(of: id).contains($0) } ?? false)
        }
    }

    /// Rows of the entries in a group and all its subgroups.
    func rowsInSubtree(_ id: ItemID) -> [EntryRow] {
        descendants(of: id).flatMap { rowsByGroup[$0] ?? [] }
    }

    func name(of target: DeletionTarget) -> String {
        switch target {
        case .entry(let id): entries[id]?.title.nonEmpty ?? String(localized: "Untitled")
        case .group(let id): groups[id]?.name ?? ""
        }
    }

    private func node(_ g: GroupRecord) -> GroupNode {
        let children = g.groups.compactMap { groups[$0] }.map(node)
        return GroupNode(id: g.uuid, name: g.name, icon: g.icon,
                         image: g.customIcon.flatMap { customIcons[$0] },
                         initiallyExpanded: g.isExpanded,
                         children: children.isEmpty ? nil : children)
    }

    private func descendants(of id: ItemID) -> Set<ItemID> {
        var result: Set<ItemID> = [id]
        var stack = [id]
        while let current = stack.popLast() {
            for child in groups[current]?.groups ?? [] where result.insert(child).inserted {
                stack.append(child)
            }
        }
        return result
    }
}

/// One row of the entry table: only what the row shows, so diffing is cheap.
struct EntryRow: Identifiable {
    let id: ItemID
    let title: String
    let userName: String
    let icon: Int
    let image: NSImage?
    /// Non-secret fields and tags, case- and diacritic-folded, for quick search.
    let searchKey: String

    init(_ e: EntryRecord, icon image: NSImage?) {
        id = e.uuid
        title = e.title
        userName = e.userName
        icon = e.icon
        self.image = image
        searchKey = (e.fields.compactMap(\.value) + e.tags)
            .joined(separator: "\n")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

struct GroupNode: Identifiable {
    let id: ItemID
    let name: String
    let icon: Int
    let image: NSImage?
    let initiallyExpanded: Bool
    var children: [GroupNode]?
}

/// Makes the search state obvious: what is being searched, how many
/// results, and a way back to browsing.
private struct SearchHeader: View {
    let query: String
    let sections: [EntrySection]
    /// Set when a group is selected: its matches are listed first.
    let groupName: String?
    let clear: () -> Void

    private func count(_ id: String) -> Int { sections.first { $0.id == id }?.rows.count ?? 0 }

    /// The search covers the whole database; with a group selected, say how
    /// the results split, so switching groups visibly changes something.
    private var summary: String {
        if let groupName {
            let inGroup = count("group"), elsewhere = count("elsewhere")
            return String(localized: "“\(query)”: \(inGroup) in \(groupName), \(elsewhere) elsewhere")
        }
        let total = sections.reduce(0) { $0 + $1.rows.count }
        return total == 1 ? String(localized: "1 result for “\(query)”") : String(localized: "\(total) results for “\(query)”")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            Text(summary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(action: clear) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Clear Search")
            .keyboardShortcut(.cancelAction)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// A block of rows in the entry table; `title` nil means no header.
struct EntrySection: Identifiable {
    let id: String
    let title: String?
    let rows: [EntryRow]
}

enum DeletionTarget: Hashable, Identifiable {
    case entry(ItemID)
    case group(ItemID)
    var id: Self { self }
}

enum SidebarItem: Hashable {
    case allEntries
    case group(ItemID)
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
        // Never into the recycle bin or a group inside it.
        if case .group(let id) = sidebarSelection, index.groups[id] != nil, !index.isInRecycleBin(id) { return id }
        return index.rootGroup
    }

    private func newEntry() {
        guard let group = targetGroupForNewEntry else { return }
        editor = .new(group: group)
    }

    /// The selected group, if any (nil for All Entries).
    private var selectedGroup: ItemID? {
        if case .group(let id) = sidebarSelection { id } else { nil }
    }

    private var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The group whose matches are listed first, if any.
    private var searchGroupName: String? {
        guard let id = selectedGroup, id != index.rootGroup else { return nil }
        return index.groups[id]?.name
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

    /// Browsing: a group shows its own entries (as in KeePass).
    /// Searching covers the whole database outside the recycle bin; with a
    /// group selected, matches in that group (and its subgroups) come first.
    private func makeSections() -> [EntrySection] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        func sorted(_ rows: [EntryRow]) -> [EntryRow] { rows.sorted(using: sortOrder) }

        guard !query.isEmpty else {
            let rows = selectedGroup.map { index.rowsByGroup[$0] ?? [] } ?? index.allRows
            return [EntrySection(id: "all", title: nil, rows: sorted(rows))]
        }
        let matches = { (rows: [EntryRow]) in rows.filter { $0.searchKey.contains(query) } }
        guard let group = selectedGroup, group != index.rootGroup else {
            return [EntrySection(id: "all", title: nil, rows: sorted(matches(index.allRows)))]
        }
        let inGroup = matches(index.rowsInSubtree(group))
        let inGroupIDs = Set(inGroup.map(\.id))
        let elsewhere = matches(index.allRows).filter { !inGroupIDs.contains($0.id) }
        let name = index.groups[group]?.name ?? ""
        return [
            EntrySection(id: "group", title: String(localized: "In \(name)"), rows: sorted(inGroup)),
            EntrySection(id: "elsewhere", title: String(localized: "Elsewhere"), rows: sorted(elsewhere)),
        ].filter { !$0.rows.isEmpty }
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
