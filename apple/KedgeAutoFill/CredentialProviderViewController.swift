// SPDX-License-Identifier: GPL-2.0-or-later
import AuthenticationServices
import KedgeCore
import SwiftUI

/// The AutoFill extension (M2 spike): the user picks Kedge in Safari's
/// password menu, unlocks the database the app cached for AutoFill, and
/// picks an entry to fill. It doesn't populate the system's credential
/// list yet, so the system only ever asks through `prepareCredentialList`.
final class CredentialProviderViewController: ASCredentialProviderViewController {
    private var model: AutoFillModel?
    /// A credential is on its way or the request was cancelled; ignore
    /// further clicks.
    private var isFinishing = false
    /// The system may reuse the extension process for later requests.
    private static var requests = 0

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 420))
        preferredContentSize = view.frame.size
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        let startup = ProcessMetrics.sample()
        Self.requests += 1
        isFinishing = false
        let firstEngineCall = ContinuousClock().measure { _ = DatabaseSession.engineABIVersion }

        let model = AutoFillModel(cache: AutoFillCache.appGroup(), sites: serviceIdentifiers.map(\.identifier))
        self.model = model
        let content = AutoFillView(
            model: model,
            startup: startup,
            request: Self.requests,
            firstEngineCall: firstEngineCall,
            fill: { [weak self] candidate in self?.fill(candidate) },
            cancel: { [weak self] in self?.cancel() })
        let hosting = NSHostingView(rootView: content)
        hosting.frame = view.bounds
        hosting.autoresizingMask = [.width, .height]
        view.subviews = [hosting]
    }

    private func fill(_ candidate: AutoFillCandidate) {
        guard let model, !isFinishing else { return }
        isFinishing = true
        Task {
            guard let credential = await model.credential(for: candidate) else {
                isFinishing = false
                return
            }
            let password = credential.password.utf8String()
            finish()
            extensionContext.completeRequest(
                withSelectedCredential: ASPasswordCredential(user: credential.user, password: password),
                completionHandler: nil)
        }
    }

    private func cancel() {
        guard !isFinishing else { return }
        isFinishing = true
        finish()
        extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled))
    }

    /// Drops the session and the view, so nothing outlives the request.
    private func finish() {
        model?.close()
        model = nil
        view.subviews = []
    }
}
