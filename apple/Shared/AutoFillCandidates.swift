// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import KedgeCore

/// An entry the AutoFill extension can fill.
struct AutoFillCandidate: Identifiable, Equatable, Sendable {
    let id: ItemID
    let title: String
    let userName: String
    let url: String
    /// Its URL's host matches the site that asked.
    let matchesSite: Bool
}

/// Which entries the AutoFill extension offers, in which order.
///
/// M2 spike: entries outside the recycle bin that have a password; those
/// whose URL host is the site's host, or a parent or subdomain of it, come
/// first. Matching close to KeePass's and KeePassXC's rules is M5.
enum AutoFillCandidates {
    static func make(from snapshot: Snapshot, siteHosts: [String]) -> [AutoFillCandidate] {
        let recycled = recycledGroups(snapshot)
        let sites = siteHosts.map(normalized)
        return snapshot.entries
            .filter { !recycled.contains($0.group) && ($0.field(StandardField.password)?.length ?? 0) > 0 }
            .map { entry in
                let host = Self.host(of: entry.url)
                return AutoFillCandidate(
                    id: entry.uuid, title: entry.title, userName: entry.userName, url: entry.url,
                    matchesSite: host.map { h in sites.contains { related(h, $0) } } ?? false)
            }
            .sorted { a, b in
                if a.matchesSite != b.matchesSite { return a.matchesSite }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
    }

    /// Candidates whose title, user name or URL contains `search`.
    static func filter(_ candidates: [AutoFillCandidate], search: String) -> [AutoFillCandidate] {
        let term = search.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return candidates }
        return candidates.filter { c in
            [c.title, c.userName, c.url].contains { $0.localizedStandardContains(term) }
        }
    }

    /// The host of a URL field or service identifier: "github.com",
    /// "https://github.com/login" and "www.github.com" all give "github.com".
    static func host(of string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let host = URLComponents(string: withScheme)?.host, !host.isEmpty else { return nil }
        return normalized(host)
    }

    private static func normalized(_ host: String) -> String {
        let lower = host.lowercased()
        return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
    }

    private static func related(_ a: String, _ b: String) -> Bool {
        a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }

    private static func recycledGroups(_ snapshot: Snapshot) -> Set<ItemID> {
        guard let bin = snapshot.database.recycleBinGroup else { return [] }
        let children = Dictionary(uniqueKeysWithValues: snapshot.groups.map { ($0.uuid, $0.groups) })
        var result: Set<ItemID> = []
        var pending = [bin]
        while let next = pending.popLast() {
            guard result.insert(next).inserted else { continue }
            pending += children[next] ?? []
        }
        return result
    }
}
