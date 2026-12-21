// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import SwiftUI

struct DatabaseWindow: View {
    let location: DatabaseLocation
    @State private var document: DatabaseDocument?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let document {
                DatabaseContentView(document: document)
            } else if let loadError {
                ContentUnavailableView("Can't Open Database", systemImage: "exclamationmark.triangle",
                                       description: Text(loadError))
            } else {
                ProgressView()
            }
        }
        .task(id: location) {
            guard document == nil else { return }
            do {
                if let created = AppState.shared.createdSessions.removeValue(forKey: location.id) {
                    document = try await DatabaseDocument(location: location, session: created.session, stored: created.stored)
                } else {
                    document = try DatabaseDocument(location: location)
                }
            } catch {
                loadError = error.localizedDescription
            }
        }
    }
}

struct DatabaseContentView: View {
    @Bindable var document: DatabaseDocument

    var body: some View {
        // Above the content rather than a safe area inset: the split view's
        // columns don't all honour an inset, and the sidebar and the entry
        // list's header ended up under the banner.
        VStack(spacing: 0) {
            if document.needsAttention {
                SaveProblemBanner(document: document)
            }
            content
        }
        .navigationTitle(document.displayName)
        .navigationSubtitle(document.statusLine)
        .focusedSceneValue(\.database, document)
        .background(WindowObserver(document: document))
        // The window stays open until everything is saved: briefly while an
        // autosave runs, and after a failed save until the user retries,
        // saves a copy and discards, or discards the changes.
        .windowDismissBehavior(document.mustNotClose ? .disabled : .automatic)
    }

    private var content: some View {
        Group {
            switch document.phase {
            case .locked, .unlocking:
                UnlockView(document: document)
            case .unlocked:
                BrowserView(document: document)
                    // Hosted on its own view, not stacked with other presentations.
                    .alert("Kedge", isPresented: Binding(get: { document.error != nil && document.phase == .unlocked && !document.errorsShownInSheet },
                                                         set: { if !$0 { document.error = nil } })) {
                        Button("OK") { document.error = nil }
                    } message: {
                        Text(document.error ?? "")
                    }
            }
        }
    }
}

extension View {
    /// For a sheet over the browser: shows the document's errors itself. The
    /// window's alert would be under the sheet.
    func showsErrors(of document: DatabaseDocument) -> some View {
        onAppear { document.errorsShownInSheet = true }
            .onDisappear { document.errorsShownInSheet = false }
            .alert("Kedge", isPresented: Binding(get: { document.error != nil && document.errorsShownInSheet },
                                                 set: { if !$0 { document.error = nil } })) {
                Button("OK") { document.error = nil }
            } message: {
                Text(document.error ?? "")
            }
    }
}

/// Shown while changes can't be saved; the window can't be closed meanwhile.
private struct SaveProblemBanner: View {
    let document: DatabaseDocument
    @State private var confirmDiscard = false
    @State private var copyError: String?

    /// Always possible, whatever blocks saving: write everything, unsaved
    /// changes included, to a new file.
    private func saveCopy() {
        guard let url = FilePanels.chooseNewDatabaseLocation(suggestedName: document.displayName + " (Copy).kdbx",
                                                           title: String(localized: "Save a Copy")) else { return }
        Task {
            do { try await document.saveCopy(to: url) }
            catch { copyError = error.localizedDescription }
        }
    }

    private var message: String {
        switch document.saveBlock {
        case .keyChanged: String(localized: "The database file on disk can't be opened with your master password anymore (changed elsewhere, or replaced), so your changes can't be merged into it.")
        case .differentDatabase: String(localized: "Saving is paused: the file was replaced by a different database.")
        case .fileMissing: String(localized: "Saving is paused: the database file was moved or deleted.")
        case nil:
            if case .failed(let message) = document.saveStatus {
                String(localized: "Your changes couldn't be saved: \(message)")
            } else {
                String(localized: "Your changes couldn't be saved.")
            }
        }
    }

    /// Styled like the system's info bars (Mail, Safari): bar material under
    /// the toolbar, a warning symbol, small controls.
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true) // the message says it
            Text(message)
                .accessibilityIdentifier("banner.message")
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Try Again") { Task { await document.retrySave() } }
            Button("Save a Copy…") { saveCopy() }
                .accessibilityIdentifier("banner.saveCopy")
            Button("Discard Changes…") { confirmDiscard = true }
                .accessibilityIdentifier("banner.discard")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("banner")
        .alert("Couldn't Save a Copy", isPresented: Binding(get: { copyError != nil }, set: { if !$0 { copyError = nil } })) {
            Button("OK") { copyError = nil }
        } message: {
            Text(copyError ?? "")
        }
        .confirmationDialog("Discard the changes that couldn't be saved?", isPresented: $confirmDiscard) {
            Button("Discard Changes", role: .destructive) { document.discardUnsavedChanges() }
        } message: {
            Text("The database will be locked. Changes since the last successful save are lost.")
        }
    }
}
