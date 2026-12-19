// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Errors reported by the engine (kedge_status in kedge_engine.h).
public enum EngineError: Error, Sendable, Equatable {
    case argument(String)
    /// The composite key (password / key file) does not match the database.
    case invalidKey(String)
    /// Not a KeePass database, damaged, or an unsupported format.
    case format(String)
    case notFound(String)
    case command(String)
    /// A merge was given a different database (another root group), e.g. a
    /// file replaced at the same path.
    case differentDatabase(String)
    /// The session was opened with a transformed key (quick unlock) and
    /// can't edit, save or merge; or reload a version saved since.
    case readOnly(String)
    case `internal`(String)
    /// The loaded libKedgeEngine was built from a different kedge_engine.h.
    case abiMismatch(expected: Int32, found: Int32)

    init(status: Int32, message: String) {
        switch status {
        case 1: self = .argument(message)
        case 2: self = .invalidKey(message)
        case 3: self = .format(message)
        case 4: self = .notFound(message)
        case 5: self = .command(message)
        case 6: self = .differentDatabase(message)
        case 7: self = .readOnly(message)
        default: self = .internal(message.isEmpty ? "Engine status \(status)" : message)
        }
    }
}

extension EngineError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidKey: "The password or key file is incorrect."
        case .differentDatabase: "The file on disk is now a different database."
        case .format(let m): "This file can't be opened as a KeePass database. \(m)"
        case .abiMismatch(let e, let f): "Kedge's database engine has the wrong version (expected \(e), found \(f))."
        case .argument(let m), .notFound(let m), .command(let m), .readOnly(let m), .internal(let m): m
        }
    }
}
