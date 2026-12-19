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
            KedgeMark()
                .fill(.tint)
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            Text(document.displayName)
                .font(.title2.bold())

            MasterKeyFields(password: $password, keyFileURL: $keyFileURL, passwordFocused: $passwordFocused,
                            disabled: unlocking, tagPrefix: "unlock", onSubmit: unlock)

            if let error = document.error {
                Text(error)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("unlock.error")
                    .layoutTag("unlock.error")
            }

            HStack {
                if unlocking { ProgressView().controlSize(.small) }
                if document.canQuickUnlock {
                    Button { Task { await document.unlockWithTouchID() } } label: {
                        Label("Unlock with Touch ID", systemImage: "touchid")
                    }
                    .disabled(unlocking)
                    .accessibilityIdentifier("unlock.touchID")
                    .layoutTag("unlock.touchID")
                }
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
        // Whether Touch ID can unlock: on showing, and after each lock.
        .task(id: document.phase) {
            if document.phase == .locked { await document.checkQuickUnlock() }
        }
        #if DEBUG
        .task {
            if let password = UITestHooks.takePassword() {
                if UITestHooks.readOnly {
                    await document.unlockReadOnlyForUITests(password: password)
                } else {
                    await document.unlock(password: password, keyFileURL: nil)
                }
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

/// The master password field and the key file, as the lock screen and the
/// master key sheet ask for them.
struct MasterKeyFields: View {
    @Binding var password: String
    @Binding var keyFileURL: URL?
    var passwordFocused: FocusState<Bool>.Binding
    var disabled: Bool
    /// Prefix of the identifiers: `unlock` on the lock screen.
    var tagPrefix: String
    var onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SecureField("Master Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused(passwordFocused)
                .onSubmit(onSubmit)
                .disabled(disabled)
                .accessibilityIdentifier("\(tagPrefix).password")
                .layoutTag("\(tagPrefix).password")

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
            .disabled(disabled)
            .layoutTag("\(tagPrefix).keyFile")
        }
    }
}
