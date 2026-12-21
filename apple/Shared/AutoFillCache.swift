// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Where the app puts the copy of a database for AutoFill. A protocol so
/// tests can hold a copy in flight.
protocol AutoFillStore: Sendable {
    /// `bookmark`: the database file's, to tell later whose copy this is.
    func store(_ data: Data, name: String, bookmark: Data?) async throws
}

/// The copy of a database that the AutoFill extension opens. It lives in the
/// app group container, the only place both the app and the extension can
/// read. The app writes it whenever it reads or writes the database file; it
/// is the same encrypted KDBX, never a decrypted form.
///
/// M2 spike: one database, the one unlocked or saved last.
actor AutoFillCache: AutoFillStore {
    struct Info: Codable, Equatable, Sendable {
        var name: String
        var updated: Date
        /// The app's bookmark of the database file. Only the app can use it.
        var bookmark: Data?
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// The cache in the app group container, or nil if the build has no
    /// app group (no development team: unsigned or ad-hoc signed builds).
    static func appGroup(bundle: Bundle = .main) -> AutoFillCache? {
        guard let group = groupIdentifier(
                  team: bundle.object(forInfoDictionaryKey: "KedgeTeamID") as? String,
                  suffix: bundle.object(forInfoDictionaryKey: "KedgeAppGroupSuffix") as? String),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return AutoFillCache(directory: container.appendingPathComponent("AutoFill", isDirectory: true))
    }

    /// The group in the entitlements, `$(TeamIdentifierPrefix)` followed by
    /// the suffix. Xcode doesn't reliably expand `TeamIdentifierPrefix` in
    /// Info.plist, so the build puts the team ID and the suffix there
    /// separately (project.yml). Without a team there is no group; asking
    /// for one anyway would still return a container URL, but a sandboxed
    /// process couldn't write there.
    static func groupIdentifier(team: String?, suffix: String?) -> String? {
        guard let team = team?.trimmingCharacters(in: .whitespaces), !team.isEmpty,
              let suffix = suffix?.trimmingCharacters(in: .whitespaces), !suffix.isEmpty
        else { return nil }
        return "\(team).\(suffix)"
    }

    private var databaseURL: URL { directory.appendingPathComponent("database.kdbx") }
    private var infoURL: URL { directory.appendingPathComponent("database.json") }

    func store(_ data: Data, name: String, bookmark: Data? = nil) throws {
        try store(data, name: name, bookmark: bookmark, now: Date())
    }

    /// Replaces the cached database. Each file is replaced atomically, the
    /// database first, so the info never describes bytes that aren't there.
    func store(_ data: Data, name: String, bookmark: Data? = nil, now: Date) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: databaseURL, options: .atomic)
        try JSONEncoder().encode(Info(name: name, updated: now, bookmark: bookmark)).write(to: infoURL, options: .atomic)
    }

    /// Deletes the cached database, if there is one.
    func remove() throws {
        for url in [infoURL, databaseURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// What is cached, without reading the database.
    func info() -> Info? {
        guard let json = try? Data(contentsOf: infoURL) else { return nil }
        return try? JSONDecoder().decode(Info.self, from: json)
    }

    /// The cached database, or nil if there is none.
    func database() -> Data? {
        try? Data(contentsOf: databaseURL)
    }
}
