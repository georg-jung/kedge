// SPDX-License-Identifier: GPL-2.0-or-later
//
// What the browser shows: browsing, search sections, where new entries and
// groups go, which deletes are permanent, where items can be moved and what
// a drop does. Pure logic over a snapshot, no engine needed.
import AppKit
import Foundation
import KedgeCore
import Testing
@testable import Kedge

/// Builds snapshots through the JSON contract (Snapshot has no public init).
struct SnapshotBuilder {
    private var groups: [[String: Any]] = []
    private var entries: [[String: Any]] = []
    private var customIcons: [[String: Any]] = []
    private(set) var root = "R".padded
    var recycleBin: String?
    var recycleBinEnabled = true

    init() {
        groups.append(group(root, name: "Database", parent: nil))
    }

    private func group(_ id: String, name: String, parent: String?) -> [String: Any] {
        var g: [String: Any] = ["uuid": id, "name": name, "icon": 48, "isExpanded": true, "groups": [String](), "entries": [String]()]
        if let parent { g["parent"] = parent }
        return g
    }

    @discardableResult
    mutating func addGroup(_ name: String, in parent: String? = nil) -> String {
        let id = name.padded
        let parentID = parent ?? root
        groups.append(group(id, name: name, parent: parentID))
        let index = groups.firstIndex { $0["uuid"] as? String == parentID }!
        groups[index]["groups"] = (groups[index]["groups"] as! [String]) + [id]
        return id
    }

    @discardableResult
    mutating func addEntry(_ title: String, in group: String? = nil, userName: String = "", notes: String = "",
                           tags: [String] = [], attachments: [String] = [], password: String = "secret",
                           expires: Bool = false, expiry: String = "2026-01-01T00:00:00Z",
                           modified: String = "2026-01-01T00:00:00Z") -> String {
        let id = ("E" + title).padded
        let groupID = group ?? root
        let fields: [[String: Any]] = [
            ["key": "Title", "protected": false, "value": title, "length": title.count],
            ["key": "UserName", "protected": false, "value": userName, "length": userName.count],
            ["key": "Password", "protected": true, "length": password.count],
            ["key": "URL", "protected": false, "value": "", "length": 0],
            ["key": "Notes", "protected": false, "value": notes, "length": notes.count],
        ]
        let attachmentRecords: [[String: Any]] = attachments.map { ["name": $0, "size": 10] }
        let date = "2026-01-01T00:00:00Z"
        entries.append(["uuid": id, "group": groupID, "icon": 0, "tags": tags,
                        "times": ["created": date, "modified": modified, "expires": expires, "expiry": expiry],
                        "fields": fields, "attachments": attachmentRecords, "historyCount": 0])
        let index = groups.firstIndex { $0["uuid"] as? String == groupID }!
        groups[index]["entries"] = (groups[index]["entries"] as! [String]) + [id]
        return id
    }

    mutating func addCustomIcon(_ name: String, png: Data) -> String {
        let id = ("I" + name).padded
        customIcons.append(["uuid": id, "name": name, "png": png.base64EncodedString()])
        return id
    }

    func build() throws -> Snapshot {
        var database: [String: Any] = ["name": "Test", "description": "", "defaultUserName": "", "modified": false,
                                       "recycleBinEnabled": recycleBinEnabled, "cipher": "AES", "kdf": ["kind": "argon2d"]]
        if let recycleBin { database["recycleBinGroup"] = recycleBin }
        let json: [String: Any] = ["database": database, "rootGroup": root, "groups": groups,
                                   "entries": entries, "customIcons": customIcons]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: json))
    }
}

private extension String {
    /// A 32-character hex-like UUID derived from a name (stable, readable in failures).
    var padded: String {
        let hex = unicodeScalars.map { String(format: "%02x", $0.value & 0xff) }.joined()
        return String((hex + String(repeating: "0", count: 32)).prefix(32))
    }
}

private let byTitle = [KeyPathComparator(\EntryRow.title, comparator: .localizedStandard)]

/// Database: Root Mail
/// ├─ Internet: GitHub, Mail Login
/// │  └─ Social: Mastodon [social]
/// ├─ Banking: Bank ("mail me" in notes), Café
/// └─ Recycle Bin: Old Mail
///    └─ Trashed: Older Mail
private struct Fixture {
    let index: SnapshotIndex
    let internet, social, banking, recycleBin, trashed, root: String

    init(recycleBinEnabled: Bool = true) throws {
        var b = SnapshotBuilder()
        internet = b.addGroup("Internet")
        social = b.addGroup("Social", in: internet)
        banking = b.addGroup("Banking")
        recycleBin = b.addGroup("Recycle Bin")
        trashed = b.addGroup("Trashed", in: recycleBin)
        root = b.root
        b.recycleBin = recycleBin
        b.recycleBinEnabled = recycleBinEnabled
        b.addEntry("Root Mail")
        b.addEntry("GitHub", in: internet, userName: "alice")
        b.addEntry("Mail Login", in: internet)
        b.addEntry("Mastodon", in: social, tags: ["social"])
        b.addEntry("Bank", in: banking, notes: "mail me", attachments: ["recovery.pdf"])
        b.addEntry("Café", in: banking)
        b.addEntry("Old Mail", in: recycleBin)
        b.addEntry("Older Mail", in: trashed)
        index = SnapshotIndex(try b.build())
    }

    func titles(search: String = "", selection: SidebarItem? = .allEntries) -> [[String]] {
        BrowserLogic.sections(index: index, search: search, selection: selection, sortOrder: byTitle)
            .map { $0.rows.map(\.title) }
    }

    func sectionTitles(search: String, selection: SidebarItem?) -> [String?] {
        BrowserLogic.sections(index: index, search: search, selection: selection, sortOrder: byTitle).map(\.title)
    }
}

@Suite struct BrowserLogicTests {
    @Test func allEntriesExcludesTheRecycleBin() throws {
        let f = try Fixture()
        #expect(f.titles() == [["Bank", "Café", "GitHub", "Mail Login", "Mastodon", "Root Mail"]])
    }

    @Test func aGroupShowsOnlyItsOwnEntries() throws {
        let f = try Fixture()
        #expect(f.titles(selection: .group(f.internet)) == [["GitHub", "Mail Login"]])
        #expect(f.titles(selection: .group(f.recycleBin)) == [["Old Mail"]])
    }

    @Test func searchCoversEverythingOutsideTheRecycleBin() throws {
        let f = try Fixture()
        // Notes are searched too; the recycle bin is not.
        #expect(f.titles(search: "mail") == [["Bank", "Mail Login", "Root Mail"]])
        #expect(f.sectionTitles(search: "mail", selection: .allEntries) == [nil])
    }

    @Test func searchIsCaseAndDiacriticInsensitiveAndCoversTags() throws {
        let f = try Fixture()
        #expect(f.titles(search: "CAFE") == [["Café"]])
        #expect(f.titles(search: "social") == [["Mastodon"]])
        #expect(f.titles(search: "  alice  ") == [["GitHub"]])
    }

    @Test func searchMatchesMultipleWordsAcrossFieldsGroupAndAttachments() throws {
        let f = try Fixture()
        #expect(f.titles(search: "github alice") == [["GitHub"]])
        #expect(f.titles(search: "alice github") == [["GitHub"]])
        #expect(f.titles(search: "mastodon social") == [["Mastodon"]])
        // Both direct and ancestor group names match (except the root group).
        #expect(f.titles(search: "banking cafe") == [["Café"]])
        #expect(f.titles(search: "internet mastodon") == [["Mastodon"]])
        #expect(f.titles(search: "banking recovery") == [["Bank"]])
        #expect(f.titles(search: "banking mail") == [["Bank"]])
        #expect(f.titles(search: "github banking") == [[]]) // one section, no rows
        // The root group (the database name) isn't matched as a group name.
        #expect(f.titles(search: "database") == [[]])
        // Any whitespace-only query, including newlines, is not an active search.
        #expect(!BrowserLogic.isSearching(" \n\t "))
    }

    @Test func searchInAGroupListsItsSubtreeFirstThenElsewhere() throws {
        let f = try Fixture()
        #expect(f.titles(search: "ma", selection: .group(f.internet)) == [["Mail Login", "Mastodon"], ["Bank", "Root Mail"]])
        #expect(f.sectionTitles(search: "ma", selection: .group(f.internet)) == ["In Internet", "Elsewhere"])
        // Empty sections are dropped.
        #expect(f.sectionTitles(search: "github", selection: .group(f.banking)) == ["Elsewhere"])
    }

    @Test func searchWithTheRootSelectedIsOneList() throws {
        let f = try Fixture()
        #expect(f.sectionTitles(search: "mail", selection: .group(f.root)) == [nil])
        #expect(BrowserLogic.searchGroupName(index: f.index, selection: .group(f.root)) == nil)
    }

    @Test func searchSummaryReflectsTheSplit() throws {
        let f = try Fixture()
        let sections = BrowserLogic.sections(index: f.index, search: "ma", selection: .group(f.internet), sortOrder: byTitle)
        let name = BrowserLogic.searchGroupName(index: f.index, selection: .group(f.internet))
        #expect(BrowserLogic.searchSummary(query: "ma", sections: sections, groupName: name) == "“ma”: 2 in Internet, 2 elsewhere")
        let all = BrowserLogic.sections(index: f.index, search: "github", selection: .allEntries, sortOrder: byTitle)
        #expect(BrowserLogic.searchSummary(query: "github", sections: all, groupName: nil) == "1 result for “github”")
    }

    /// Also where New Group puts the group.
    @Test func newEntriesNeverGoIntoTheRecycleBin() throws {
        let f = try Fixture()
        #expect(BrowserLogic.targetGroupForNewItem(index: f.index, selection: .group(f.banking)) == f.banking)
        #expect(BrowserLogic.targetGroupForNewItem(index: f.index, selection: .allEntries) == f.root)
        #expect(BrowserLogic.targetGroupForNewItem(index: f.index, selection: .group(f.recycleBin)) == f.root)
        #expect(BrowserLogic.targetGroupForNewItem(index: f.index, selection: .group(f.trashed)) == f.root)
        #expect(BrowserLogic.targetGroupForNewItem(index: f.index, selection: .group("gone".padded)) == f.root)
    }

    @Test func deletesArePermanentInsideTheRecycleBinOnly() throws {
        let f = try Fixture()
        let bank = f.index.allRows.first { $0.title == "Bank" }!.id
        let old = f.index.rowsByGroup[f.recycleBin]!.first!.id
        #expect(!f.index.deletesPermanently(.entry(bank)))
        #expect(f.index.deletesPermanently(.entry(old)))
        #expect(!f.index.deletesPermanently(.group(f.banking)))
        #expect(f.index.deletesPermanently(.group(f.recycleBin)))
        #expect(f.index.deletesPermanently(.group(f.trashed)))
    }

    @Test func withoutARecycleBinEveryDeleteIsPermanent() throws {
        let f = try Fixture(recycleBinEnabled: false)
        let bank = f.index.allRows.first { $0.title == "Bank" }!.id
        #expect(f.index.deletesPermanently(.entry(bank)))
        #expect(f.index.deletesPermanently(.group(f.banking)))
    }

    private func entry(_ title: String, in f: Fixture) throws -> ItemID {
        try #require(f.index.entries.values.first { $0.title == title }).uuid
    }

    private func destinations(_ item: BrowserItem, in f: Fixture) -> [String] {
        BrowserLogic.moveDestinations(for: item, index: f.index).map { String(repeating: "-", count: $0.depth) + $0.name }
    }

    @Test func ancestorsGoUpToTheRoot() throws {
        let f = try Fixture()
        #expect(f.index.ancestors(of: f.social) == [f.internet, f.root])
        #expect(f.index.ancestors(of: f.root) == [])
    }

    /// Everywhere but where it is and the recycle bin, in tree order.
    @Test func anEntryMovesToAnyOtherGroup() throws {
        let f = try Fixture()
        #expect(destinations(.entry(try entry("GitHub", in: f)), in: f) == ["Database", "--Social", "-Banking"])
        #expect(destinations(.entry(try entry("Root Mail", in: f)), in: f) == ["-Internet", "--Social", "-Banking"])
    }

    /// Not into itself, below itself, or where it is; the root and the
    /// recycle bin don't move.
    @Test func aGroupMovesOutsideItsOwnSubtree() throws {
        let f = try Fixture()
        #expect(destinations(.group(f.internet), in: f) == ["-Banking"])
        #expect(destinations(.group(f.social), in: f) == ["Database", "-Banking"])
        #expect(destinations(.group(f.root), in: f) == [])
        #expect(destinations(.group(f.recycleBin), in: f) == [])
        #expect(!BrowserLogic.canMove(.group(f.internet), to: f.social, index: f.index))
        #expect(!BrowserLogic.canMove(.group(f.internet), to: f.internet, index: f.index))
    }

    /// Moving out of the recycle bin restores; nothing moves into it, that's
    /// what Delete is for.
    @Test func recycledItemsCanBeRestoredButNothingMovesIntoTheBin() throws {
        let f = try Fixture()
        let all = ["Database", "-Internet", "--Social", "-Banking"]
        #expect(destinations(.entry(try entry("Old Mail", in: f)), in: f) == all)
        #expect(destinations(.entry(try entry("Older Mail", in: f)), in: f) == all)
        #expect(destinations(.group(f.trashed), in: f) == all)
        #expect(!BrowserLogic.canMove(.entry(try entry("GitHub", in: f)), to: f.recycleBin, index: f.index))
        #expect(!BrowserLogic.canMove(.entry(try entry("GitHub", in: f)), to: f.trashed, index: f.index))
        #expect(!BrowserLogic.canMove(.group(f.banking), to: f.trashed, index: f.index))
    }

    @Test func theMoveMenuSaysRestoreForRecycledItems() throws {
        let f = try Fixture()
        #expect(BrowserLogic.moveMenuTitle(for: .entry(try entry("GitHub", in: f)), index: f.index) == "Move To")
        #expect(BrowserLogic.moveMenuTitle(for: .group(f.banking), index: f.index) == "Move To")
        #expect(BrowserLogic.moveMenuTitle(for: .entry(try entry("Old Mail", in: f)), index: f.index) == "Restore To")
        #expect(BrowserLogic.moveMenuTitle(for: .entry(try entry("Older Mail", in: f)), index: f.index) == "Restore To")
        #expect(BrowserLogic.moveMenuTitle(for: .group(f.trashed), index: f.index) == "Restore To")
        #expect(BrowserLogic.moveMenuTitle(for: .group(f.recycleBin), index: f.index) == "Move To")
    }

    /// A drop takes only items from this window's database (another window
    /// may show a copy with the same UUIDs) and only possible moves.
    @Test func aDropTakesOnlyThisDatabasesPossibleMoves() throws {
        let f = try Fixture()
        let mine = UUID(), other = UUID()
        let github = try entry("GitHub", in: f), bank = try entry("Bank", in: f), mastodon = try entry("Mastodon", in: f)
        let items = [
            DraggedItem(database: mine, item: .entry(github)),
            DraggedItem(database: other, item: .entry(bank)),
            DraggedItem(database: mine, item: .group(f.internet)), // its own subgroup
            DraggedItem(database: mine, item: .entry(mastodon)), // already there
            DraggedItem(database: mine, item: .entry(bank)),
            DraggedItem(database: mine, item: .group(f.banking)),
        ]
        #expect(BrowserLogic.dropCommands(items, onto: f.social, database: mine, index: f.index)
            == [.moveEntry(github, to: f.social), .moveEntry(bank, to: f.social), .moveGroup(f.banking, to: f.social)])
        #expect(BrowserLogic.dropCommands(items, onto: f.recycleBin, database: mine, index: f.index).isEmpty)
    }

    @Test func addedAttachmentsNeverReplaceOnes() {
        let changes = BrowserLogic.addAttachments(
            [("scan.pdf", Data([1])), ("scan.pdf", Data([2])), ("notes", Data([3])), ("key.txt", Data([4]))],
            existing: ["scan.pdf", "notes"])
        #expect(changes == EntryChanges(attachments: [
            "scan 2.pdf": Data([1]), "scan 3.pdf": Data([2]), "notes 2": Data([3]), "key.txt": Data([4]),
        ]))
    }

    @Test func entriesExpireAtTheirExpiryTimeIfEnabled() throws {
        var b = SnapshotBuilder()
        b.addEntry("Never", expiry: "2020-01-01T00:00:00Z") // the time is kept while expiry is off
        b.addEntry("Expiring", expires: true, expiry: "2030-01-01T00:00:00Z")
        let rows = SnapshotIndex(try b.build()).allRows
        let expiry = try #require(ISO8601DateFormatter().date(from: "2030-01-01T00:00:00Z"))
        let expired = { (now: Date) in rows.filter { $0.times.isExpired(at: now) }.map(\.title) }
        #expect(expired(expiry.addingTimeInterval(-1)).isEmpty)
        #expect(expired(expiry) == ["Expiring"])
        #expect(expired(.distantFuture) == ["Expiring"])
    }

    @Test func recentlyModifiedListsEverythingOutsideTheRecycleBinLastModifiedFirst() throws {
        var b = SnapshotBuilder()
        let bin = b.addGroup("Recycle Bin")
        b.recycleBin = bin
        let work = b.addGroup("Work")
        b.addEntry("Old", modified: "2026-01-01T00:00:00Z")
        b.addEntry("New", in: work, modified: "2026-03-01T00:00:00Z")
        b.addEntry("Middle", modified: "2026-02-01T00:00:00Z")
        b.addEntry("Trashed", in: bin, modified: "2026-04-01T00:00:00Z")
        let index = SnapshotIndex(try b.build())
        func titles(_ search: String) -> [[String]] {
            BrowserLogic.sections(index: index, search: search, selection: .recentlyModified,
                                  sortOrder: BrowserLogic.recentlyModifiedOrder).map { $0.rows.map(\.title) }
        }
        #expect(titles("") == [["New", "Middle", "Old"]])
        // Searching there covers the whole database, in the same order.
        #expect(titles("d") == [["Middle", "Old"]])
        #expect(BrowserLogic.searchGroupName(index: index, selection: .recentlyModified) == nil)
        #expect(BrowserLogic.targetGroupForNewItem(index: index, selection: .recentlyModified) == b.root)
    }

    /// The editor's icon popover offers them in the database's order; one
    /// that can't be shown is left out.
    @Test func customIconsKeepTheDatabasesOrder() throws {
        let png = try #require(CustomIconImage.icon(from: redImage(width: 16, height: 16))?.png)
        var b = SnapshotBuilder()
        let second = b.addCustomIcon("b", png: png)
        _ = b.addCustomIcon("broken", png: Data([1, 2, 3]))
        let first = b.addCustomIcon("a", png: png)
        let index = SnapshotIndex(try b.build())
        #expect(index.customIconOrder == [second, first])
        #expect(Set(index.customIcons.keys) == [second, first])
    }

    @Test func aNewEntryGetsItsGroupsIconUnlessThatIsAFolder() {
        #expect(KeePassIcon.newEntryIcon(groupIcon: 1) == 1) // World
        #expect(KeePassIcon.newEntryIcon(groupIcon: 48) == 0) // Folder: the key
        #expect(KeePassIcon.newEntryIcon(groupIcon: 50) == 0)
        #expect(KeePassIcon.newEntryIcon(groupIcon: nil) == 0)
    }

    /// One symbol for each of KeePass's standard icons (PwIcon), each one there and different.
    @Test func everyStandardIconHasASymbolOfItsOwn() {
        #expect(KeePassIcon.symbols.count == 69)
        #expect(Set(KeePassIcon.symbols).count == KeePassIcon.symbols.count)
        for name in KeePassIcon.symbols {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }

    /// Only web addresses open with a click, whatever the database says.
    @Test func onlyWebAddressesCanBeOpened() {
        for url in ["https://github.com/login", "http://router.local:8080", "HTTPS://Example.org"] {
            #expect(BrowserLogic.webURL(url)?.absoluteString == url, "\(url)")
        }
        for other in ["", "github.com", "https:", "https:///etc", "file:///System/Applications/Calculator.app",
                      "smb://server/share", "afp://server/share", "ssh://host", "cmd://calc.exe", "javascript:alert(1)",
                      "x-apple.systempreferences:com.apple.preference.security"] {
            #expect(BrowserLogic.webURL(other) == nil, "\(other)")
        }
    }

    @Test func groupNamesAreTrimmedAndNeverEmpty() {
        #expect(BrowserLogic.groupName("  Work \n") == "Work")
        #expect(BrowserLogic.groupName(" \t ") == nil)
        #expect(BrowserLogic.groupName("") == nil)
    }
}
