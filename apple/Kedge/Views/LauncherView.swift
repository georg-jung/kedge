// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Start window: recent databases, open, create.
struct LauncherView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var recents = RecentDatabases.shared
    @State private var appState = AppState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                KedgeMark()
                    .fill(.tint)
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text("Kedge").font(.largeTitle.bold())
                    Text("KeePass databases on your Mac").foregroundStyle(.secondary)
                }
            }

            if recents.items.isEmpty {
                ContentUnavailableView("No Recent Databases", systemImage: "clock",
                                       description: Text("Open an existing .kdbx file or create a new database."))
                    .frame(height: 180)
            } else {
                List {
                    Section("Recent") {
                        ForEach(recents.items) { location in
                            Button { open(location) } label: {
                                Label(location.name, systemImage: "cylinder.split.1x2")
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Remove from List", role: .destructive) {
                                    Task { await recents.remove(location, copiedTo: DatabaseDocument.defaultAutoFillCache()) }
                                }
                            }
                        }
                    }
                }
                .accessibilityLabel("Recent Databases")
                .frame(height: 220)
            }

            HStack {
                Button("New Database…") { appState.showNewDatabase = true }
                Spacer()
                Button("Open…") {
                    if let location = FilePanels.chooseDatabase() { open(location) }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("launcher.open")
            }
        }
        .padding(24)
        .frame(width: 440)
        .sheet(isPresented: $appState.showNewDatabase) {
            NewDatabaseView { location in open(location) }
        }
        #if DEBUG
        .task {
            guard let url = UITestHooks.takeDatabaseToOpen() else { return }
            do {
                open(try DatabaseLocation(url: url))
            } catch {
                // Fail loudly: a UI test would otherwise just time out.
                fatalError("UITestHooks: can't open \(url.path): \(error). Run UI tests with `make ui-test` (unsandboxed).")
            }
        }
        #endif
    }

    private func open(_ location: DatabaseLocation) {
        openWindow(id: WindowID.database, value: location)
        dismissWindow(id: WindowID.launcher)
    }
}
