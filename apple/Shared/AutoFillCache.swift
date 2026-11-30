// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The copy of a database that the AutoFill extension opens. It lives in the
/// app group container, the only place both the app and the extension can
/// read. The app writes it whenever it reads or writes the database file; it
/// is the same encrypted KDBX, never a decrypted form.
///
/// M2 spike: one database, the one unlocked or saved last.
actor AutoFillCache {
    struct Info: Codable, Equatable, Sendable {
        var name: String
        var updated: Date
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// The cache in the app group container (`KedgeAppGroup` in Info.plist),
    /// or nil if the group isn't available, e.g. in an unsigned build.
    static func appGroup(bundle: Bundle = .main) -> AutoFillCache? {
        guard let group = bundle.object(forInfoDictionaryKey: "KedgeAppGroup") as? String, !group.isEmpty,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return AutoFillCache(directory: container.appendingPathComponent("AutoFill", isDirectory: true))
    }

    private var databaseURL: URL { directory.appendingPathComponent("database.kdbx") }
    private var infoURL: URL { directory.appendingPathComponent("database.json") }

    /// Replaces the cached database. Each file is replaced atomically, the
    /// database first, so the info never describes bytes that aren't there.
    func store(_ data: Data, name: String, now: Date = Date()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: databaseURL, options: .atomic)
        try JSONEncoder().encode(Info(name: name, updated: now)).write(to: infoURL, options: .atomic)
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
