// SPDX-License-Identifier: GPL-2.0-or-later
import KedgeCore
import OSLog
import SwiftUI

/// Unlock, pick an entry, fill. The footer shows the M2 measurements; they
/// are also logged (Console.app, subsystem of the extension's bundle ID).
/// The engine's .NET runtime starts when the library loads, before any of
/// the extension's code runs, so it is part of "process start to window";
/// "first engine call" is only what is left after that.
struct AutoFillView: View {
    @Bindable var model: AutoFillModel
    let startup: ProcessMetrics.Sample?
    /// Requests this extension process has served; above 1 the process was
    /// reused, and the start figures aren't a cold start.
    let request: Int
    let firstEngineCall: Duration
    let fill: (AutoFillCandidate) -> Void
    let cancel: () -> Void

    @State private var password = ""
    @FocusState private var passwordFocused: Bool
    @State private var afterUnlock: ProcessMetrics.Sample?

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kedge.AutoFill", category: "measurements")

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.phase {
            case .noDatabase:
                Text("Open and unlock a database in Kedge first. AutoFill uses the database you unlocked or saved last.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack { Spacer(); Button("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
            case .locked, .unlocking:
                unlockForm
            case .unlocked:
                entryList
            }
            Divider()
            Text(measurements)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding()
        .frame(minWidth: 420, minHeight: 360)
        .task { await model.load() }
    }

    private var unlockForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.info?.name ?? "").font(.headline)
            SecureField("Master Password", text: $password)
                .onSubmit(unlock)
                .focused($passwordFocused)
                .disabled(model.phase == .unlocking)
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
            Spacer()
            HStack {
                if model.phase == .unlocking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Unlock", action: unlock)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.phase == .unlocking)
            }
        }
        .onAppear { passwordFocused = true }
    }

    private var entryList: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search", text: $model.search)
            List(model.visibleCandidates, selection: $model.selection) { candidate in
                VStack(alignment: .leading) {
                    Text(candidate.title.isEmpty ? String(localized: "Untitled") : candidate.title)
                    Text(candidate.userName).font(.caption).foregroundStyle(.secondary)
                }
                .tag(candidate.id)
            }
            .contextMenu(forSelectionType: AutoFillCandidate.ID.self, menu: { _ in }) { ids in
                if let candidate = ids.first.flatMap(model.visibleCandidate(_:)) { fill(candidate) }
            }
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Fill") { if let candidate = model.selectedCandidate { fill(candidate) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selectedCandidate == nil)
            }
        }
    }

    private func unlock() {
        guard model.phase == .locked else { return }
        let entered = password
        password = ""
        Task {
            await model.unlock(password: entered)
            guard model.phase == .unlocked else { return }
            afterUnlock = ProcessMetrics.sample()
            Self.log.notice("\(measurements, privacy: .public)")
        }
    }

    private var measurements: String {
        var parts: [String] = []
        if let startup {
            parts.append(String(format: "Process start to window %.0f ms", startup.sinceStart.milliseconds)
                + (request > 1 ? " (process reused, request \(request))" : ""))
        }
        parts.append(String(format: "first engine call %.0f ms", firstEngineCall.milliseconds))
        if let unlock = model.unlockDuration {
            parts.append(String(format: "unlock %.0f ms", unlock.milliseconds) + (model.kdf.map { " (\(Self.describe($0)))" } ?? ""))
        }
        if let memory = afterUnlock ?? startup {
            parts.append(String(format: "memory %.0f MB, peak %.0f MB", Double(memory.footprint) / 1e6, Double(memory.peakFootprint) / 1e6))
        }
        return parts.joined(separator: " · ")
    }

    private static func describe(_ kdf: KdfInfo) -> String {
        if let memory = kdf.memory, let iterations = kdf.iterations {
            return "\(kdf.kind), \(memory >> 20) MiB, \(iterations) iterations, \(kdf.parallelism ?? 1) lanes"
        }
        if let rounds = kdf.rounds { return "\(kdf.kind), \(rounds) rounds" }
        return kdf.kind
    }
}
