// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore

/// Protected values the user revealed in the entry detail. Each is tied to
/// the entry and snapshot version it was read for, so nothing stale is shown:
/// after switching entries, an edit or a merge, a value has to be revealed
/// again and is read fresh.
///
/// Reading a value is asynchronous: take a `Request` before reading and pass
/// it back with the value. Hiding invalidates requests still running, for
/// that field (`hide`) or all fields (`hideAll`), so a read that completes
/// afterwards is dropped, even if the user has come back to the entry.
struct RevealedValues {
    struct Request {
        fileprivate let key: String
        fileprivate let entry: ItemID
        fileprivate let version: Int
        fileprivate let revision: Int
        fileprivate let keyRevision: Int
    }

    private var values: [String: String] = [:]
    private var entry: ItemID?
    private var version: Int?
    private var revision = 0
    private var keyRevisions: [String: Int] = [:]

    func value(_ key: String, entry: ItemID, version: Int) -> String? {
        guard entry == self.entry, version == self.version else { return nil }
        return values[key]
    }

    /// Take before reading the value, for what is shown now.
    func request(_ key: String, entry: ItemID, version: Int) -> Request {
        Request(key: key, entry: entry, version: version, revision: revision, keyRevision: keyRevisions[key, default: 0])
    }

    /// Whether nothing was hidden since the request: the detail still shows
    /// what it was for. Also for reads that aren't revealed values (Quick Look).
    func isCurrent(_ request: Request) -> Bool {
        request.revision == revision && request.keyRevision == keyRevisions[request.key, default: 0]
    }

    mutating func reveal(_ value: String, for request: Request) {
        guard isCurrent(request) else { return }
        if request.entry != entry || request.version != version {
            values = [:]
            entry = request.entry
            version = request.version
        }
        values[request.key] = value
    }

    mutating func hide(_ key: String) {
        values[key] = nil
        keyRevisions[key, default: 0] &+= 1
    }

    /// Also drops the strings, not just their display.
    mutating func hideAll() {
        values = [:]
        revision &+= 1
    }
}
