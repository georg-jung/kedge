// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The Settings window (⌘,).
struct SettingsView: View {
    /// Told about another choice. Tests pass their own.
    var idleLock = IdleLock.shared
    var quickUnlock = QuickUnlock.shared
    @AppStorage(IdleTimeout.defaultsKey) private var idleTimeout = IdleTimeout.standard
    @AppStorage(QuickUnlockTimeout.defaultsKey) private var quickUnlockTimeout = QuickUnlockTimeout.standard

    var body: some View {
        Form {
            Section {
                Picker("Lock After Inactivity", selection: $idleTimeout) {
                    ForEach(IdleTimeout.allCases) { timeout in
                        if timeout == .never { Divider() }
                        Text(timeout.title).tag(timeout)
                    }
                }
                .accessibilityIdentifier("settings.idleLock")
                .layoutTag("settings.idleLock")
            } header: {
                Text("Locking")
            } footer: {
                note("Locks all databases when you haven't used Kedge for this long. They also lock when the Mac sleeps, the screen locks or you switch users.")
                    .layoutTag("settings.idleLockNote")
            }

            Section {
                Picker("Unlock with Touch ID", selection: $quickUnlockTimeout) {
                    ForEach(QuickUnlockTimeout.allCases) { timeout in
                        Text(timeout.title).tag(timeout)
                        if timeout == .off { Divider() }
                    }
                }
                .disabled(!quickUnlock.canBeChosen)
                .accessibilityIdentifier("settings.quickUnlock")
                .layoutTag("settings.quickUnlock")
            } header: {
                Text("Touch ID")
            } footer: {
                Group {
                    if quickUnlock.isSupported {
                        note("After you unlock a database with its master password, Touch ID can unlock it again for this long. It then only reads: to make changes, you enter the master password. Lock All (⌘L) and restarting the Mac end it.")
                    } else if quickUnlock.canBeChosen {
                        note("This Mac has no Touch ID, or no fingerprints are set up.")
                    } else {
                        note("This build of Kedge can't keep keys in the keychain.")
                    }
                }
                .layoutTag("settings.quickUnlockNote")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        // As tall as its rows, so the window fits them instead of scrolling.
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: idleTimeout) { idleLock.check() }
        // Keys kept so far were kept under the old choice: any change ends
        // them, and the next unlock with the master key keeps one again.
        .onChange(of: quickUnlockTimeout) { Task { await DatabaseDocument.endQuickUnlock(quickUnlock: quickUnlock) } }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
