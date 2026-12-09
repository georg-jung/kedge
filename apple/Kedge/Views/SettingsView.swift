// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Settings (⌘,): the SSH agent.
struct SettingsView: View {
    @AppStorage(SSHAgentService.enabledKey) private var sshAgent = false
    var service = SSHAgentService.shared

    var body: some View {
        Form {
            Section {
                Toggle("Offer SSH Keys to ssh and git", isOn: $sshAgent)
                    .accessibilityIdentifier("settings.sshAgent")
                Text("Keys of unlocked databases: OpenSSH private keys attached to entries that KeePassXC or KeeAgent add to the agent when the database opens. The entry's password is the key's passphrase.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let socket = service.socket {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Add to ~/.ssh/config:")
                        HStack(alignment: .top) {
                            Text(Self.configuration(socket.path))
                                .font(.callout.monospaced())
                                .layoutTag("settings.configuration")
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button { Pasteboard.copy(Self.configuration(socket.path), secret: false) } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Copy")
                            .accessibilityIdentifier("settings.copyConfiguration")
                            .layoutTag("settings.copyConfiguration")
                        }
                    }
                    Text("Programs that don't read it find the agent through SSH_AUTH_SOCK set to that path.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if let error = service.error {
                    Text(error).foregroundStyle(.red)
                }
            } header: {
                Text("SSH Agent")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: sshAgent) { service.update() }
    }

    /// Every host's keys come from Kedge.
    static func configuration(_ socketPath: String) -> String {
        "Host *\n  IdentityAgent \"\(socketPath)\""
    }
}
