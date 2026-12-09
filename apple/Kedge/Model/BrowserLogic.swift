// SPDX-License-Identifier: GPL-2.0-or-later
//
// The browser's logic, separate from its SwiftUI views so it can be unit
// tested (KedgeTests/BrowserLogicTests.swift): what the sidebar and the entry
// table show, how search works, where new entries and groups go, which
// deletes are permanent, where an item can be moved, and what added
// attachments are called.
import AppKit
import CoreTransferable
import Foundation
import KedgeCore
import UniformTypeIdentifiers

/// Everything the browser shows, derived once per snapshot so that views
/// only do lookups.
struct SnapshotIndex {
    var groups: [ItemID: GroupRecord] = [:]
    var entries: [ItemID: EntryRecord] = [:]
    var customIcons: [ItemID: NSImage] = [:]
    /// The custom icons in `customIcons`, in the database's order.
    var customIconOrder: [ItemID] = []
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
            if let image = NSImage(data: icon.png) {
                customIcons[icon.uuid] = image
                customIconOrder.append(icon.uuid)
            }
        }
        recycleBin = s.database.recycleBinGroup
        recycleBinEnabled = s.database.recycleBinEnabled
        rootGroup = s.rootGroup
        if let root = groups[s.rootGroup] {
            topLevelGroups = root.groups.compactMap { groups[$0] }.map(node)
        }
        if let recycleBin { recycled = descendants(of: recycleBin) }

        for entry in s.entries {
            let groupNames = ([entry.group] + ancestors(of: entry.group))
                .filter { $0 != s.rootGroup }
                .compactMap { groups[$0]?.name }
            let row = EntryRow(entry, groupNames: groupNames, icon: entry.customIcon.flatMap { customIcons[$0] })
            rowsByGroup[entry.group, default: []].append(row)
            if !recycled.contains(entry.group) { allRows.append(row) }
        }
    }

    func isRecycled(_ entry: EntryRecord) -> Bool { recycled.contains(entry.group) }
    func isInRecycleBin(_ group: ItemID) -> Bool { recycled.contains(group) }

    /// Mirrors the engine's (KeePass's) rule: delete permanently if the
    /// recycle bin is off, or the item is in it (or contains it).
    func deletesPermanently(_ target: BrowserItem) -> Bool {
        guard recycleBinEnabled else { return true }
        switch target {
        case .entry(let id): return entries[id].map(isRecycled) ?? false
        case .group(let id): return recycled.contains(id) || (recycleBin.map { isInSubtree($0, of: id) } ?? false)
        }
    }

    /// Rows of the entries in a group and all its subgroups.
    func rowsInSubtree(_ id: ItemID) -> [EntryRow] {
        descendants(of: id).flatMap { rowsByGroup[$0] ?? [] }
    }

    /// The group's parents, nearest first, up to and including the root.
    func ancestors(of id: ItemID) -> [ItemID] {
        var result: [ItemID] = []
        var current = groups[id]?.parent
        while let parent = current, !result.contains(parent) {
            result.append(parent)
            current = groups[parent]?.parent
        }
        return result
    }

    /// Whether `group` is `id` or below it.
    func isInSubtree(_ group: ItemID, of id: ItemID) -> Bool {
        group == id || ancestors(of: group).contains(id)
    }

    func name(of target: BrowserItem) -> String {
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
    let times: Times
    /// Non-secret fields, tags, attachment names and group names, case- and
    /// diacritic-folded, for quick search.
    let searchKey: String

    init(_ e: EntryRecord, groupNames: [String] = [], icon image: NSImage?) {
        id = e.uuid
        title = e.title
        userName = e.userName
        icon = e.icon
        self.image = image
        times = e.times
        searchKey = (e.fields.compactMap(\.value) + e.tags + e.attachments.map(\.name) + groupNames)
            .joined(separator: "\n")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

extension Times {
    /// KeePass's rule. Checked when a view draws, not on a timer: an entry
    /// that expires while shown is marked on the next change.
    func isExpired(at now: Date) -> Bool { expires && expiry <= now }
}

struct GroupNode: Identifiable {
    let id: ItemID
    let name: String
    let icon: Int
    let image: NSImage?
    let initiallyExpanded: Bool
    var children: [GroupNode]?
}

/// A block of rows in the entry table; `title` nil means no header.
struct EntrySection: Identifiable {
    let id: String
    let title: String?
    let rows: [EntryRow]
}

/// An entry or a group: what is deleted, moved or dragged.
enum BrowserItem: Hashable, Identifiable, Codable, Sendable {
    case entry(ItemID)
    case group(ItemID)
    var id: Self { self }
}

/// A group in the "Move To" menu, indented by its depth in the tree.
struct MoveDestination: Identifiable, Equatable {
    let id: ItemID
    let name: String
    let depth: Int
}

/// What a drag carries: the item, and the window's database it comes from.
/// UUIDs are only unique within a database, and two windows can show copies
/// of the same one, so a drop into another window is ignored.
struct DraggedItem: Codable, Transferable, Equatable, Sendable {
    let database: UUID
    let item: BrowserItem

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .kedgeItem)
    }
}

extension UTType {
    /// Declared in the app's Info.plist (project.yml), with the bundle ID as
    /// its prefix.
    static let kedgeItem = UTType(exportedAs: (Bundle.main.bundleIdentifier ?? "app.kedge.Kedge") + ".item")
}

enum SidebarItem: Hashable {
    case allEntries
    /// All entries outside the recycle bin, the last modified first.
    case recentlyModified
    case group(ItemID)
}

/// What the entry table lists, apart from the data itself.
///
/// The table is rebuilt when this changes, instead of being updated row by
/// row: SwiftUI's row-by-row update of a large table (from a group to All
/// Entries, or sorting with an entry selected) can block the window for
/// seconds, while a rebuild costs about as much as showing the list the
/// first time. A new snapshot (an edit, a save, a merge) isn't part of it,
/// so the table keeps its scroll position then.
struct EntryListQuery: Hashable {
    var search: String
    var selection: SidebarItem?
    var sortOrder: [KeyPathComparator<EntryRow>]
}

/// Pure functions behind the browser views.
enum BrowserLogic {
    static func searchTerms(_ text: String) -> [Substring] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace)
    }

    static func isSearching(_ text: String) -> Bool {
        !searchTerms(text).isEmpty
    }

    static let titleOrder = [KeyPathComparator(\EntryRow.title, comparator: .localizedStandard)]
    /// Recently Modified's own order, so that sorting there doesn't change
    /// the other views' and the other way round.
    static let recentlyModifiedOrder = [KeyPathComparator(\EntryRow.times.modified, order: .reverse)]

    /// The selected group, if any (nil for All Entries and Recently Modified).
    static func selectedGroup(_ selection: SidebarItem?) -> ItemID? {
        if case .group(let id) = selection { id } else { nil }
    }

    /// Browsing: a group shows its own entries (as in KeePass); All Entries
    /// and Recently Modified show everything outside the recycle bin.
    /// Searching covers the whole database outside the recycle bin; with a
    /// group selected, matches in that group (and its subgroups) come first,
    /// as "In ‹group›", then "Elsewhere".
    static func sections(index: SnapshotIndex, search: String, selection: SidebarItem?,
                         sortOrder: [KeyPathComparator<EntryRow>]) -> [EntrySection] {
        let terms = searchTerms(search)
        let selected = selectedGroup(selection)
        func sorted(_ rows: [EntryRow]) -> [EntryRow] { rows.sorted(using: sortOrder) }

        guard !terms.isEmpty else {
            let rows = selected.map { index.rowsByGroup[$0] ?? [] } ?? index.allRows
            return [EntrySection(id: "all", title: nil, rows: sorted(rows))]
        }
        let matches = { (rows: [EntryRow]) in rows.filter { row in terms.allSatisfy { row.searchKey.contains($0) } } }
        guard let group = selected, group != index.rootGroup else {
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

    /// The group whose search matches are listed first, if any.
    static func searchGroupName(index: SnapshotIndex, selection: SidebarItem?) -> String? {
        guard let id = selectedGroup(selection), id != index.rootGroup else { return nil }
        return index.groups[id]?.name
    }

    /// The search header's text. With a group selected it says how the
    /// results split, so switching groups visibly changes something.
    static func searchSummary(query: String, sections: [EntrySection], groupName: String?) -> String {
        func count(_ id: String) -> Int { sections.first { $0.id == id }?.rows.count ?? 0 }
        if let groupName {
            return String(localized: "“\(query)”: \(count("group")) in \(groupName), \(count("elsewhere")) elsewhere")
        }
        let total = sections.reduce(0) { $0 + $1.rows.count }
        return total == 1 ? String(localized: "1 result for “\(query)”") : String(localized: "\(total) results for “\(query)”")
    }

    /// Where New Entry and New Group put the new item: the selected group,
    /// but never the recycle bin or a group inside it, and never a group
    /// that's gone; otherwise the root.
    static func targetGroupForNewItem(index: SnapshotIndex, selection: SidebarItem?) -> ItemID? {
        if let id = selectedGroup(selection), index.groups[id] != nil, !index.isInRecycleBin(id) { return id }
        return index.rootGroup
    }

    /// Adds files as attachments under their own names, numbered like
    /// Finder ("scan 2.pdf") where a name is taken: adding never replaces
    /// an attachment.
    static func addAttachments(_ files: [(name: String, data: Data)], existing: [String]) -> EntryChanges {
        var taken = Set(existing)
        var added: [String: Data] = [:]
        for file in files {
            let name = uniqueName(file.name, taken: taken)
            taken.insert(name)
            added[name] = file.data
        }
        return EntryChanges(attachments: added)
    }

    private static func uniqueName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var number = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            if !taken.contains(candidate) { return candidate }
            number += 1
        }
    }

    /// A group name as entered, or nil if there is nothing to use.
    static func groupName(_ input: String) -> String? {
        input.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    /// Whether `item` can be moved into `group`: not where it is already,
    /// not into the recycle bin (that's what Delete is for), and a group
    /// not into itself or below itself. Out of the recycle bin is fine: it
    /// restores the item, as in KeePass. The recycle bin itself and the root
    /// stay where they are.
    static func canMove(_ item: BrowserItem, to group: ItemID, index: SnapshotIndex) -> Bool {
        guard index.groups[group] != nil, !index.isInRecycleBin(group) else { return false }
        switch item {
        case .entry(let id):
            guard let entry = index.entries[id] else { return false }
            return entry.group != group
        case .group(let id):
            guard id != index.recycleBin, let moved = index.groups[id], let parent = moved.parent else { return false }
            return parent != group && !index.isInSubtree(group, of: id)
        }
    }

    /// The groups `item` can be moved into, in tree order, the root first.
    static func moveDestinations(for item: BrowserItem, index: SnapshotIndex) -> [MoveDestination] {
        guard let root = index.rootGroup else { return [] }
        var result: [MoveDestination] = []
        func visit(_ id: ItemID, depth: Int) {
            guard let group = index.groups[id] else { return }
            if canMove(item, to: id, index: index) {
                let name = id == root ? (group.name.nonEmpty ?? String(localized: "Top Level")) : group.name
                result.append(MoveDestination(id: id, name: name, depth: depth))
            }
            for child in group.groups { visit(child, depth: depth + 1) }
        }
        visit(root, depth: 0)
        return result
    }

    /// "Restore To" for what is in the recycle bin, otherwise "Move To".
    static func moveMenuTitle(for item: BrowserItem, index: SnapshotIndex) -> String {
        let recycled = switch item {
        case .entry(let id): index.entries[id].map(index.isRecycled) ?? false
        case .group(let id): id != index.recycleBin && index.isInRecycleBin(id)
        }
        return recycled ? String(localized: "Restore To") : String(localized: "Move To")
    }

    static func moveCommand(_ item: BrowserItem, to group: ItemID) -> DatabaseCommand {
        switch item {
        case .entry(let id): .moveEntry(id, to: group)
        case .group(let id): .moveGroup(id, to: group)
        }
    }

    /// The moves for a drop onto `group`: only items from this window's
    /// database, and only moves `canMove` allows.
    static func dropCommands(_ items: [DraggedItem], onto group: ItemID, database: UUID,
                             index: SnapshotIndex) -> [DatabaseCommand] {
        items.filter { $0.database == database && canMove($0.item, to: group, index: index) }
            .map { moveCommand($0.item, to: group) }
    }
}
