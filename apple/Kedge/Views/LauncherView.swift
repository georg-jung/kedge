// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Start window: recent databases, open, create.
struct LauncherView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var recents: RecentDatabases
    @State private var appState = AppState.shared

    init(recents: RecentDatabases = .shared) {
        _recents = State(initialValue: recents)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "key.horizontal.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text("Kedge").font(.largeTitle.bold())
                    Text("KeePass databases on your Mac").foregroundStyle(.secondary)
                }
            }
            .layoutTag("launcher.header")

            if recents.items.isEmpty {
                ContentUnavailableView("No Recent Databases", systemImage: "clock",
                                       description: Text("Open an existing .kdbx file or create a new database."))
                    .frame(height: 180)
                    .layoutTag("launcher.recents")
            } else {
                List {
                    Section("Recent") {
                        ForEach(recents.items) { location in
                            Button { open(location) } label: {
                                Label(location.name, systemImage: "cylinder.split.1x2")
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Remove from List", role: .destructive) { recents.remove(location) }
                            }
                        }
                    }
                }
                .accessibilityLabel("Recent Databases")
                .frame(height: 220)
                .layoutTag("launcher.recents")
            }

            HStack {
                Button("New Database…") { appState.showNewDatabase = true }
                    .layoutTag("launcher.new")
                Spacer()
                Button("Open…") {
                    if let location = FilePanels.chooseDatabase() { open(location) }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("launcher.open")
                .layoutTag("launcher.open")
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
