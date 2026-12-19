// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Asks for the master key before an edit in a database unlocked with Touch
/// ID, which only reads (docs/architecture.md §4.2). Shown while
/// `document.needsMasterKey`.
struct MasterKeySheet: View {
    let document: DatabaseDocument
    @State private var password = ""
    @State private var keyFileURL: URL?
    @FocusState private var passwordFocused: Bool

    private var busy: Bool { document.isEnteringMasterKey }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Enter the Master Password to Edit")
                .font(.headline)
            Text("“\(document.displayName)” was unlocked with Touch ID, which opens it to read only. To make changes, enter its master password.")
                .fixedSize(horizontal: false, vertical: true)
                .layoutTag("masterKey.message")

            MasterKeyFields(password: $password, keyFileURL: $keyFileURL, passwordFocused: $passwordFocused,
                            disabled: busy, tagPrefix: "masterKey", onSubmit: submit)

            if let error = document.masterKeyError {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("masterKey.error")
                    .layoutTag("masterKey.error")
            }

            HStack {
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Cancel") { document.cancelMasterKey() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                    .accessibilityIdentifier("masterKey.cancel")
                    .layoutTag("masterKey.cancel")
                Button("Unlock", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
                    .accessibilityIdentifier("masterKey.unlock")
                    .layoutTag("masterKey.unlock")
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            keyFileURL = document.location?.resolveKeyFile()
            passwordFocused = true
        }
    }

    private func submit() {
        let pw = password
        let kf = keyFileURL
        Task {
            await document.enterMasterKey(password: pw, keyFileURL: kf)
            // Kept after a wrong key, to correct a typo.
            if document.masterKeyError == nil { password = "" }
        }
    }
}
