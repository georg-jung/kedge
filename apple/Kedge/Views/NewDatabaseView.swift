// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import SwiftUI

/// Creates a new database with KeePass's defaults (KDBX 4, AES-256, Argon2d).
struct NewDatabaseView: View {
    let onCreated: (DatabaseLocation) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = String(localized: "Passwords")
    @State private var password = ""
    @State private var confirmation = ""
    @State private var working = false
    @State private var error: String?

    private var valid: Bool { !name.isEmpty && !password.isEmpty && password.hasSameBytes(as: confirmation) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Database").font(.title2.bold())
            Form {
                TextField("Name", text: $name)
                SecureField("Master Password", text: $password)
                SecureField("Repeat Password", text: $confirmation)
            }
            if !confirmation.isEmpty && !password.hasSameBytes(as: confirmation) {
                Text("The passwords don't match.").foregroundStyle(.red)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create…") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid || working)
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    /// The panel comes before the task: a modal panel inside one holds up
    /// every other task, such as another database's save.
    private func create() {
        guard let url = FilePanels.chooseNewDatabaseLocation(suggestedName: name + ".kdbx") else { return }
        working = true
        Task { await create(at: url) }
    }

    private func create(at url: URL) async {
        defer { working = false }
        do {
            let session = try await DatabaseSession.create(key: CompositeKey(password: password),
                                                           options: CreateOptions(name: name))
            let bytes = try await session.save()
            let version = try await LocalFileSource(url: url).create(bytes)
            let location = try DatabaseLocation(url: url)
            RecentDatabases.shared.note(location, keepingKeyFile: false) // may replace a database that had one
            AppState.shared.createdSessions[location.id] = (session, SourceSnapshot(data: bytes, version: version))
            password = ""
            confirmation = ""
            dismiss()
            onCreated(location)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
