// SPDX-License-Identifier: GPL-2.0-or-later
//
// The browser's logic, separate from its SwiftUI views so it can be unit
// tested (KedgeTests/BrowserLogicTests.swift): what the sidebar and the entry
// table show, how search works, where new entries go, and which deletes are
// permanent.
import AppKit
import Foundation
import KedgeCore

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

/// Pure functions behind the browser views.
enum BrowserLogic {
    static func isSearching(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The selected group, if any (nil for All Entries).
    static func selectedGroup(_ selection: SidebarItem?) -> ItemID? {
        if case .group(let id) = selection { id } else { nil }
    }

    /// Browsing: a group shows its own entries (as in KeePass); All Entries
    /// shows everything outside the recycle bin.
    /// Searching covers the whole database outside the recycle bin; with a
    /// group selected, matches in that group (and its subgroups) come first,
    /// as "In ‹group›", then "Elsewhere".
    static func sections(index: SnapshotIndex, search: String, selection: SidebarItem?,
                         sortOrder: [KeyPathComparator<EntryRow>]) -> [EntrySection] {
        let query = search.trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let selected = selectedGroup(selection)
        func sorted(_ rows: [EntryRow]) -> [EntryRow] { rows.sorted(using: sortOrder) }

        guard !query.isEmpty else {
            let rows = selected.map { index.rowsByGroup[$0] ?? [] } ?? index.allRows
            return [EntrySection(id: "all", title: nil, rows: sorted(rows))]
        }
        let matches = { (rows: [EntryRow]) in rows.filter { $0.searchKey.contains(query) } }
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

    /// Where New Entry puts the entry: the selected group, but never the
    /// recycle bin or a group inside it, and never a group that's gone;
    /// otherwise the root.
    static func targetGroupForNewEntry(index: SnapshotIndex, selection: SidebarItem?) -> ItemID? {
        if let id = selectedGroup(selection), index.groups[id] != nil, !index.isInRecycleBin(id) { return id }
        return index.rootGroup
    }
}
