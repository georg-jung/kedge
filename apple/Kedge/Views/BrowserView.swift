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
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(summary)
                .accessibilityIdentifier("search.summary")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(action: clear) {
                Label("Clear Search", systemImage: "xmark.circle.fill")
            }
            .labelStyle(.iconOnly)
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
    @State private var sections: [EntrySection] = []
    /// The list `sections` holds, and the entry table's identity: a new list
    /// gets a new table (see ListQuery). Set together with `sections`, so
    /// that a new table starts with its own rows.
    @State private var listed: ListQuery?
    @State private var sidebarSelection: SidebarItem? = .allEntries
    @State private var entrySelection: ItemID?
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var sortOrder = BrowserLogic.titleOrder
    @State private var recentSortOrder = BrowserLogic.recentlyModifiedOrder
    /// Which columns the entry table shows, kept with the window: the
    /// Modified column is hidden at first, except in Recently Modified,
    /// which has its own.
    @SceneStorage("entryColumns") private var columnCustomization: TableColumnCustomization<EntryRow>
    @SceneStorage("recentEntryColumns") private var recentColumnCustomization: TableColumnCustomization<EntryRow>
    /// The entry editor, the group name prompt or an entry's history; one at a time.
    @State private var sheet: BrowserSheet?
    @State private var confirmDeletion: BrowserItem?

    var body: some View {
        NavigationSplitView {
            SidebarView(index: index, selection: $sidebarSelection, actions: actions)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } content: {
            VStack(spacing: 0) {
                if isSearching {
                    SearchHeader(query: searchText.trimmingCharacters(in: .whitespacesAndNewlines), sections: sections,
                                 groupName: searchGroupName) {
                        searchText = ""
                    }
                    Divider()
                }
                let listedRecent = listed?.selection == .recentlyModified
                EntryTable(sections: sections, index: index, selection: $entrySelection,
                           sortOrder: listedRecent ? $recentSortOrder : $sortOrder,
                           columnCustomization: listedRecent ? $recentColumnCustomization : $columnCustomization,
                           showsModified: listedRecent, document: document, actions: actions, onOpen: edit)
                // This also gives Recently Modified a table of its own: the
                // table takes its columns' default visibility only when it
                // is made.
                .id(listed)
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 320)
            // Not on the same view as the editor sheet: stacked sheet-style
            // presentations on one view confuse SwiftUI's dismissal.
            .confirmationDialog(
                Text("Delete “\(confirmDeletion.map(index.name) ?? "")” permanently?"),
                isPresented: Binding(get: { confirmDeletion != nil }, set: { if !$0 { confirmDeletion = nil } }),
                presenting: confirmDeletion
            ) { target in
                Button("Delete", role: .destructive) { perform(target, permanently: true) }
            } message: { _ in
                Text("This can't be undone.")
            }
        } detail: {
            if let id = entrySelection, let entry = index.entries[id] {
                EntryDetailView(document: document, entry: entry, index: index,
                                onEdit: { edit(id) },
                                onShowHistory: { present(.history(entry.uuid)) })
            } else {
                ContentUnavailableView("No Entry Selected", systemImage: "key")
            }
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: Text("Search"))
        .searchFocused($searchFocused)
        .toolbar {
            ToolbarItemGroup {
                Button { newGroup() } label: { Label("New Group", systemImage: "folder.badge.plus") }
                    .help("New Group (⇧⌘N)")
                Button { newEntry() } label: { Label("New Entry", systemImage: "plus") }
                    .help("New Entry (⌘N)")
                if document.isSaving {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .editor(let request):
                EntryEditorView(document: document, request: request, index: index) { created in
                    if let created { entrySelection = created }
                }
            case .groupName(let prompt):
                GroupNameSheet(prompt: prompt) { name in commit(prompt, name: name) }
            case .history(let id):
                HistorySheet(document: document, entryID: id, index: index)
            case .masterKey:
                MasterKeySheet(document: document)
            }
        }
        // Rows are derived only when their inputs change, not on every
        // body evaluation (e.g. selecting an entry).
        .onChange(of: document.snapshotVersion, initial: true) {
            index = document.snapshot.map(SnapshotIndex.init) ?? SnapshotIndex()
            if let id = entrySelection, index.entries[id] == nil { entrySelection = nil }
            // A selected group can disappear (deleted, or removed by a merge).
            if case .group(let id) = sidebarSelection, index.groups[id] == nil { sidebarSelection = .allEntries }
            updateSections()
        }
        .onChange(of: listQuery) { updateSections() }
        .onChange(of: document.newEntryRequests) { newEntry() }
        .onChange(of: document.newGroupRequests) { newGroup() }
        .onChange(of: document.searchRequests) { if sheet == nil { searchFocused = true } }
        .onChange(of: sheet != nil) { _, open in document.hasSheet = open }
        // An edit in a database unlocked with Touch ID waits for the master
        // key. It can come from the history sheet (Restore), which gives way.
        .onChange(of: document.needsMasterKey) { _, needed in
            if needed {
                sheet = .masterKey
            } else if case .masterKey = sheet {
                sheet = nil
            }
        }
        .onDisappear { document.hasSheet = false }
    }

    private var actions: BrowserActions {
        BrowserActions(
            database: document.dragID,
            delete: delete,
            move: { item, group in Task { await document.apply(BrowserLogic.moveCommand(item, to: group)) } },
            drop: drop,
            newGroup: { parent in present(.groupName(.new(parent: parent))) },
            rename: { id in present(.groupName(.rename(id, name: index.groups[id]?.name ?? ""))) })
    }

    /// A menu command can arrive while a sheet is up; it must not replace it
    /// (and lose what's typed there). An editor or a group name prompt in a
    /// database unlocked with Touch ID asks for the master key first.
    private func present(_ request: BrowserSheet) {
        guard sheet == nil else { return }
        guard request.edits, document.isReadOnly else {
            sheet = request
            return
        }
        Task {
            guard await document.requestWritable() else { return }
            switch sheet {
            case nil, .masterKey?: sheet = request
            default: break
            }
        }
    }

    /// Looks the entry up when asked, not when the button was made: the
    /// toolbar's Edit button can keep an old action, and the entry in it
    /// from before the last save.
    private func edit(_ id: ItemID) {
        if let entry = index.entries[id], !index.isRecycled(entry) { present(.editor(.edit(entry))) }
    }

    private func drop(_ items: [DraggedItem], onto group: ItemID) -> Bool {
        let commands = BrowserLogic.dropCommands(items, onto: group, database: document.dragID, index: index)
        guard !commands.isEmpty else { return false }
        Task { await document.apply(commands) }
        return true
    }

    private func newGroup() {
        guard let parent = targetGroupForNewItem else { return }
        present(.groupName(.new(parent: parent)))
    }

    private func commit(_ prompt: GroupPrompt, name: String) {
        Task {
            switch prompt {
            case .new(let parent):
                // Select the new group, unless the user picked another one
                // while it was being saved.
                let selection = sidebarSelection
                if let created = await document.apply(.addGroup(parent: parent, name: name))?.created,
                   sidebarSelection == selection {
                    sidebarSelection = .group(created)
                }
            case .rename(let id, _):
                await document.apply(.renameGroup(id, name: name))
            }
        }
    }

    /// Moving to the recycle bin needs no confirmation (like the Trash);
    /// permanent deletion does. The engine decides on its current state:
    /// confirmed, it deletes for good; unconfirmed, never (a second press or
    /// a reload may have put the item in the bin since this snapshot).
    private func delete(_ target: BrowserItem) {
        if index.deletesPermanently(target) { confirmDeletion = target } else { perform(target) }
    }

    private func perform(_ target: BrowserItem, permanently: Bool = false) {
        Task {
            switch target {
            case .entry(let id): await document.apply(.deleteEntry(id, permanently: permanently))
            case .group(let id): await document.apply(.deleteGroup(id, permanently: permanently))
            }
        }
    }

    private var targetGroupForNewItem: ItemID? {
        BrowserLogic.targetGroupForNewItem(index: index, selection: sidebarSelection)
    }

    private func newEntry() {
        guard let group = targetGroupForNewItem else { return }
        present(.editor(.new(group: group)))
    }

    private var isSearching: Bool { BrowserLogic.isSearching(searchText) }

    /// The group whose matches are listed first, if any.
    private var searchGroupName: String? {
        BrowserLogic.searchGroupName(index: index, selection: sidebarSelection)
    }

    /// What the entry table lists, apart from the data itself.
    ///
    /// A new list gets a new table, instead of the table being updated row
    /// by row: SwiftUI's row-by-row update of a large table (from a group
    /// to All Entries, or sorting with an entry selected) can block the
    /// window for seconds, while a new table costs about as much as showing
    /// the list the first time. A new snapshot (an edit, a save, a merge)
    /// isn't a new list, so the table keeps its scroll position then.
    private struct ListQuery: Hashable {
        var search: [Substring]
        var selection: SidebarItem?
        var sortOrder: [KeyPathComparator<EntryRow>]
    }

    private var listQuery: ListQuery {
        // Recently Modified has an order of its own, so that re-sorting
        // there leaves the other views alone.
        ListQuery(search: BrowserLogic.searchTerms(searchText), selection: sidebarSelection,
                  sortOrder: sidebarSelection == .recentlyModified ? recentSortOrder : sortOrder)
    }

    private func updateSections() {
        let query = listQuery
        sections = BrowserLogic.sections(index: index, search: searchText, selection: query.selection,
                                         sortOrder: query.sortOrder)
        listed = query
    }
}

/// What the sidebar and the entry table can ask the browser to do.
private struct BrowserActions {
    /// Identifies this window's database in drags.
    var database: UUID
    var delete: (BrowserItem) -> Void
    var move: (BrowserItem, ItemID) -> Void
    /// Returns whether the drop was taken.
    var drop: ([DraggedItem], ItemID) -> Bool
    /// Asks for the name of a new group in this parent.
    var newGroup: (ItemID) -> Void
    var rename: (ItemID) -> Void
}

private enum BrowserSheet: Identifiable {
    case editor(EditorRequest)
    case groupName(GroupPrompt)
    case history(ItemID)
    /// The master key, for an edit in a database unlocked with Touch ID.
    case masterKey

    var id: String {
        switch self {
        case .editor(let request): "editor-\(request.id)"
        case .groupName(.new(let parent)): "new-group-\(parent)"
        case .groupName(.rename(let id, _)): "rename-\(id)"
        case .history(let id): "history-\(id)"
        case .masterKey: "master-key"
        }
    }

    /// Opens to change the database.
    var edits: Bool {
        switch self {
        case .editor, .groupName: true
        case .history, .masterKey: false
        }
    }
}

private enum GroupPrompt: Hashable {
    case new(parent: ItemID)
    case rename(ItemID, name: String)
}

/// Asks for a group's name, new or renamed.
private struct GroupNameSheet: View {
    let prompt: GroupPrompt
    let commit: (String) -> Void
    @State private var name: String
    @State private var submitted = false
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(prompt: GroupPrompt, commit: @escaping (String) -> Void) {
        self.prompt = prompt
        self.commit = commit
        let current = if case .rename(_, let name) = prompt { name } else { "" }
        _name = State(initialValue: current)
    }

    private var isNew: Bool { if case .new = prompt { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "New Group" : "Rename Group").font(.headline)
            // Return goes to the default button, not to onSubmit too.
            TextField("Name", text: $name)
                .focused($focused)
                .accessibilityIdentifier("group.name")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Create" : "Rename", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(BrowserLogic.groupName(name) == nil)
                    .accessibilityIdentifier("group.commit")
            }
        }
        .padding()
        .frame(width: 320)
        .onAppear { focused = true }
    }

    private func submit() {
        guard !submitted, let name = BrowserLogic.groupName(name) else { return }
        submitted = true
        commit(name)
        dismiss()
    }
}

/// "Move To" (or "Restore To" from the recycle bin) with every group the
/// item can go to, indented as in the sidebar.
private struct MoveMenu: View {
    let item: BrowserItem
    let index: SnapshotIndex
    let move: (BrowserItem, ItemID) -> Void

    var body: some View {
        let destinations = BrowserLogic.moveDestinations(for: item, index: index)
        Menu(BrowserLogic.moveMenuTitle(for: item, index: index)) {
            ForEach(destinations) { destination in
                Button(String(repeating: "    ", count: destination.depth) + destination.name) {
                    move(item, destination.id)
                }
            }
        }
        .disabled(destinations.isEmpty)
    }
}

/// Drag and drop for a sidebar row, over the whole row, not just its text:
/// the row drags `dragged` if set, and if it takes drops it is highlighted
/// while something is dragged over it and hands the drop to the browser.
private struct SidebarDragAndDrop: ViewModifier {
    let group: ItemID
    var dragged: DraggedItem?
    var takesDrops = true
    let drop: ([DraggedItem], ItemID) -> Bool
    @State private var isTargeted = false

    @ViewBuilder func body(content: Content) -> some View {
        let row = content.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        if let dragged { droppable(row.draggable(dragged)) } else { droppable(row) }
    }

    @ViewBuilder private func droppable(_ row: some View) -> some View {
        if takesDrops {
            row.dropDestination(for: DraggedItem.self) { items, _ in drop(items, group) } isTargeted: { isTargeted = $0 }
                .background(isTargeted ? Color.accentColor.opacity(0.25) : .clear, in: .rect(cornerRadius: 4))
        } else {
            row
        }
    }
}

private struct SidebarView: View {
    let index: SnapshotIndex
    @Binding var selection: SidebarItem?
    let actions: BrowserActions
    /// Expansion is UI state. It starts from KeePass's stored IsExpanded but
    /// toggling doesn't modify the database.
    @State private var expanded: Set<ItemID> = []
    @State private var initialized: Set<ItemID> = []

    var body: some View {
        List(selection: $selection) {
            Section {
                Label("All Entries", systemImage: "tray.full")
                    .tag(SidebarItem.allEntries)
                Label("Recently Modified", systemImage: "clock")
                    .tag(SidebarItem.recentlyModified)
                if let root = index.rootGroup, !(index.rowsByGroup[root] ?? []).isEmpty {
                    // Entries directly in the root group (the database itself).
                    Label(index.groups[root]?.name.nonEmpty ?? String(localized: "Top Level"), systemImage: "tray")
                        .tag(SidebarItem.group(root))
                        .modifier(SidebarDragAndDrop(group: root, drop: actions.drop))
                }
            }
            Section {
                ForEach(index.topLevelGroups) { node in
                    GroupRow(node: node, index: index, expanded: $expanded, actions: actions)
                }
            } header: {
                // Dropping here moves to the top level.
                Text(index.groups[index.rootGroup ?? ""]?.name ?? String(localized: "Groups"))
                    .modifier(SidebarDragAndDrop(group: index.rootGroup ?? "", drop: actions.drop))
            }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("sidebar")
        .onChange(of: index.groups.count, initial: true) { applyStoredExpansion() }
        // A selected group is always visible: after New Group, or a move.
        .onChange(of: selectedAncestors, initial: true) { expanded.formUnion(selectedAncestors) }
    }

    private var selectedAncestors: [ItemID] {
        BrowserLogic.selectedGroup(selection).map(index.ancestors(of:)) ?? []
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
    let actions: BrowserActions

    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: Binding(
                get: { expanded.contains(node.id) },
                set: { if $0 { expanded.insert(node.id) } else { expanded.remove(node.id) } }
            )) {
                ForEach(children) { child in
                    // AnyView breaks the recursive opaque type.
                    AnyView(GroupRow(node: child, index: index, expanded: $expanded, actions: actions))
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
        // The recycle bin stays put, and nothing is dropped into it.
        .modifier(SidebarDragAndDrop(
            group: node.id,
            dragged: node.id == index.recycleBin ? nil : DraggedItem(database: actions.database, item: .group(node.id)),
            takesDrops: !index.isInRecycleBin(node.id),
            drop: actions.drop))
        .contextMenu {
            Button("New Group…") { actions.newGroup(node.id) }
                .disabled(index.isInRecycleBin(node.id))
            Button("Rename…") { actions.rename(node.id) }
            MoveMenu(item: .group(node.id), index: index, move: actions.move)
            Divider()
            Button(index.deletesPermanently(.group(node.id)) ? "Delete Permanently…" : "Move to Recycle Bin",
                   role: .destructive) {
                actions.delete(.group(node.id))
            }
        }
    }
}

private struct EntryTable: View {
    let sections: [EntrySection]
    let index: SnapshotIndex
    @Binding var selection: ItemID?
    @Binding var sortOrder: [KeyPathComparator<EntryRow>]
    @Binding var columnCustomization: TableColumnCustomization<EntryRow>
    /// Whether the Modified column shows until the user hides it.
    let showsModified: Bool
    let document: DatabaseDocument
    let actions: BrowserActions
    let onOpen: (ItemID) -> Void

    var body: some View {
        table
            .contextMenu(forSelectionType: ItemID.self) { ids in
                if let id = ids.first, let entry = index.entries[id] {
                    EntryActions(document: document, entry: entry, index: index, actions: actions)
                }
            } primaryAction: { ids in
                if let id = ids.first { onOpen(id) }
            }
            .overlay {
                if sections.allSatisfy(\.rows.isEmpty) { ContentUnavailableView("No Entries", systemImage: "key") }
            }
            .onDeleteCommand {
                if let id = selection { actions.delete(.entry(id)) }
            }
            .accessibilityLabel("Entries")
            .accessibilityIdentifier("entries")
    }

    private var table: some View {
        Table(of: EntryRow.self, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columnCustomization) {
            columns
        } rows: {
            if sections.count == 1, sections[0].title == nil {
                ForEach(sections[0].rows) { row($0) }
            } else {
                ForEach(sections) { section in
                    Section(section.title ?? "") {
                        ForEach(section.rows) { row($0) }
                    }
                }
            }
        }
    }

    /// Rows drag into sidebar groups.
    private func row(_ row: EntryRow) -> some TableRowContent<EntryRow> {
        TableRow(row).draggable(DraggedItem(database: actions.database, item: .entry(row.id)))
    }

    @TableColumnBuilder<EntryRow, KeyPathComparator<EntryRow>>
    private var columns: some TableColumnContent<EntryRow, KeyPathComparator<EntryRow>> {
        TableColumn("Title", value: \.title, comparator: .localizedStandard) { row in
            Label {
                Text(row.title.nonEmpty ?? String(localized: "Untitled"))
                    .strikethrough(row.times.isExpired(at: .now))
            } icon: {
                if let image = row.image {
                    Image(nsImage: image).resizable().frame(width: 16, height: 16)
                } else {
                    Image(systemName: KeePassIcon.symbol(row.icon))
                }
            }
        }
        .customizationID("title")
        .disabledCustomizationBehavior(.visibility)
        TableColumn("User Name", value: \.userName, comparator: .localizedStandard) { row in
            Text(row.userName).foregroundStyle(.secondary)
        }
        .customizationID("userName")
        TableColumn("Modified", value: \.times.modified) { row in
            Text(row.times.modified, format: .dateTime.year().month().day().hour().minute())
                .foregroundStyle(.secondary)
        }
        .customizationID("modified")
        .defaultVisibility(showsModified ? .visible : .hidden)
    }
}

/// Copy, move and delete actions for an entry's context menu.
private struct EntryActions: View {
    let document: DatabaseDocument
    let entry: EntryRecord
    let index: SnapshotIndex
    let actions: BrowserActions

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
        MoveMenu(item: .entry(entry.uuid), index: index, move: actions.move)
        Button(index.deletesPermanently(.entry(entry.uuid)) ? "Delete Permanently…" : "Move to Recycle Bin",
               role: .destructive) {
            actions.delete(.entry(entry.uuid))
        }
    }
}
