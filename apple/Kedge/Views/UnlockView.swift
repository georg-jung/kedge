// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

struct UnlockView: View {
    let document: DatabaseDocument
    @State private var password = ""
    @State private var keyFileURL: URL?
    @FocusState private var passwordFocused: Bool

    private var unlocking: Bool { document.phase == .unlocking }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(document.displayName)
                .font(.title2.bold())

            VStack(alignment: .leading, spacing: 10) {
                SecureField("Master Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($passwordFocused)
                    .onSubmit(unlock)
                    .disabled(unlocking)
                    .accessibilityIdentifier("unlock.password")
                    .layoutTag("unlock.password")

                HStack {
                    Image(systemName: "doc.badge.ellipsis")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(keyFileURL?.lastPathComponent ?? String(localized: "No key file"))
                        .foregroundStyle(keyFileURL == nil ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if keyFileURL != nil {
                        Button("Clear") { keyFileURL = nil }
                            .buttonStyle(.link)
                    }
                    Button("Key File…") {
                        if let url = FilePanels.chooseKeyFile() { keyFileURL = url }
                    }
                }
                .disabled(unlocking)
                .layoutTag("unlock.keyFile")
            }

            if let error = document.error {
                Text(error)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("unlock.error")
                    .layoutTag("unlock.error")
            }

            HStack {
                if unlocking { ProgressView().controlSize(.small) }
                Button("Unlock", action: unlock)
                    .keyboardShortcut(.defaultAction)
                    .disabled(unlocking)
                    .layoutTag("unlock.unlock")
            }
        }
        .padding(40)
        .frame(maxWidth: 380)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Cleared when the unlock ends without an error, also when a lock
        // stopped it (before its key derivation returns); kept after a
        // failure, to correct a typo.
        .onChange(of: document.phase) {
            if document.phase != .unlocking, document.error == nil { password = "" }
        }
        .onAppear {
            keyFileURL = document.location?.resolveKeyFile()
            passwordFocused = true
        }
        #if DEBUG
        .task {
            if let password = UITestHooks.takePassword() {
                await document.unlock(password: password, keyFileURL: nil)
            }
        }
        #endif
    }

    private func unlock() {
        let pw = password
        let kf = keyFileURL
        Task {
            await document.unlock(password: pw, keyFileURL: kf)
        }
    }
}
