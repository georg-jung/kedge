// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Wording of the AutoFill extension's measurement line (M2 spike). Only the
/// extension uses it; it is in Shared so that the app's tests can reach it.
/// Goes when the line does.
enum AutoFillMeasurements {
    /// How the extension started. Only a process's first request is a cold
    /// start: later ones would show the process's age and an engine that is
    /// already running, so they just say that the process was reused.
    static func start(request: Int, sinceStart: Duration?, firstEngineCall: Duration) -> String {
        guard request == 1 else { return "Process reused, request \(request)" }
        let engine = String(format: "first engine call %.0f ms", firstEngineCall.milliseconds)
        guard let sinceStart else { return engine }
        return String(format: "Process start to first request %.0f ms", sinceStart.milliseconds) + " · " + engine
    }
}

extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
