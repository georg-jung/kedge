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

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 420))
        preferredContentSize = view.frame.size
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        let startup = ProcessMetrics.sample()
        // The first engine call starts the .NET runtime in the engine library.
        let clock = ContinuousClock()
        let engineStart = clock.measure { _ = DatabaseSession.engineABIVersion }

        let model = AutoFillModel(cache: AutoFillCache.appGroup(), sites: serviceIdentifiers.map(\.identifier))
        self.model = model
        let content = AutoFillView(
            model: model,
            startup: startup,
            engineStart: engineStart,
            fill: { [weak self] candidate in self?.fill(candidate) },
            cancel: { [weak self] in self?.cancel() })
        let hosting = NSHostingView(rootView: content)
        hosting.frame = view.bounds
        hosting.autoresizingMask = [.width, .height]
        view.subviews = [hosting]
    }

    private func fill(_ candidate: AutoFillCandidate) {
        guard let model else { return }
        Task {
            guard let credential = await model.credential(for: candidate) else { return }
            extensionContext.completeRequest(
                withSelectedCredential: ASPasswordCredential(user: credential.user, password: credential.password.utf8String()),
                completionHandler: nil)
        }
    }

    private func cancel() {
        extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled))
    }
}
