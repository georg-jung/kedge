// SPDX-License-Identifier: GPL-2.0-or-later
//
// Quick unlock across the C ABI: a session's transformed key opens that
// version of the file read-only, without the KDF.
import Foundation
import Testing
@testable import KedgeCore

private let fastKdf = CreateOptions(name: "Quick", kdf: .argon2id, argon2Memory: 1 << 20, argon2Iterations: 2)
private let key = CompositeKey(password: "quick unlock")

@Suite struct QuickUnlockTests {
    private func readOnlyError(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected readOnly")
        } catch let error as EngineError {
            guard case .readOnly = error else { Issue.record("expected readOnly, got \(error)"); return }
        } catch {
            Issue.record("expected an EngineError, got \(error)")
        }
    }

    @Test func transformedKeyOpensReadOnly() async throws {
        let created = try await DatabaseSession.create(key: key, options: fastKdf)
        let root = try await created.snapshot().rootGroup
        let entry = try #require(try await created.apply(.addEntry(group: root, changes: EntryChanges(fields: [
            StandardField.title: FieldValue("Example"),
            StandardField.password: FieldValue("s3cr3t"),
        ]))).created)
        let file = try await created.save()
        #expect(!created.isReadOnly)

        let full = try await DatabaseSession.open(file, key: key)
        let transformed = try await full.transformedKey()
        #expect(transformed.kdfID == (try DatabaseSession.kdfID(of: file)))
        #expect(transformed.kdfID.count == 32)
        #expect(transformed.key.count == 32)

        let quick = try await DatabaseSession.open(file, transformedKey: transformed.key)
        #expect(quick.isReadOnly)
        let snapshot = try await quick.snapshot()
        #expect(snapshot.entries.contains { $0.uuid == entry })
        #expect(!snapshot.database.modified)
        #expect(try await quick.field(StandardField.password, of: entry).utf8String() == "s3cr3t")

        await readOnlyError { try await quick.apply(.deleteEntry(entry)) }
        await readOnlyError { _ = try await quick.save() }
        await readOnlyError { try await quick.merge(file) }
    }

    @Test func saveRefreshesTheKey() async throws {
        let session = try await DatabaseSession.create(key: key, options: fastKdf)
        do {
            _ = try await session.transformedKey()
            Issue.record("a new database has no transformed key before its first save")
        } catch EngineError.notFound {}

        let first = try await session.save()
        let firstKey = try await session.transformedKey()
        let second = try await session.save()
        let secondKey = try await session.transformedKey()
        #expect(firstKey.kdfID == (try DatabaseSession.kdfID(of: first)))
        #expect(secondKey.kdfID == (try DatabaseSession.kdfID(of: second)))
        #expect(firstKey.kdfID != secondKey.kdfID)

        _ = try await DatabaseSession.open(second, transformedKey: secondKey.key)
        // The first key belongs to the first version's salt.
        do {
            _ = try await DatabaseSession.open(second, transformedKey: firstKey.key)
            Issue.record("expected invalidKey")
        } catch EngineError.invalidKey {}
    }

    @Test func readOnlySessionsDontReload() async throws {
        let session = try await DatabaseSession.create(key: key, options: fastKdf)
        let first = try await session.save()
        let transformed = try await session.transformedKey()
        let quick = try await DatabaseSession.open(first, transformedKey: transformed.key)

        let second = try await session.save()
        await readOnlyError { try await quick.reload(second) }
        await readOnlyError { try await quick.reload(first) }
    }

    @Test func badInputs() async throws {
        let session = try await DatabaseSession.create(key: key, options: fastKdf)
        let file = try await session.save()
        do {
            _ = try await DatabaseSession.open(file, transformedKey: SecureBytes(bytes: [UInt8](repeating: 7, count: 32)))
            Issue.record("expected invalidKey")
        } catch EngineError.invalidKey {}
        do {
            _ = try await DatabaseSession.open(file, transformedKey: SecureBytes(bytes: [UInt8](repeating: 7, count: 16)))
            Issue.record("expected argument")
        } catch EngineError.argument {}
        do {
            _ = try DatabaseSession.kdfID(of: Data("not a database".utf8))
            Issue.record("expected format")
        } catch EngineError.format {}
    }
}
