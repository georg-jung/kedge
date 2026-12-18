// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The Settings window (⌘,).
struct SettingsView: View {
    /// Told about another choice. Tests pass their own.
    var idleLock = IdleLock.shared
    @AppStorage(IdleTimeout.defaultsKey) private var idleTimeout = IdleTimeout.standard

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
                Text("Locks all databases when you haven't used Kedge for this long. They also lock when the Mac sleeps, the screen locks or you switch users.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutTag("settings.idleLockNote")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        // As tall as its rows, so the window fits them instead of scrolling.
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: idleTimeout) { idleLock.check() }
    }
}
