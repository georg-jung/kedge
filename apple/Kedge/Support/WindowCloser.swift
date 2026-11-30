// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import SwiftUI

/// Observes a database window without taking over anything SwiftUI owns:
/// shows the "edited" dot and releases the document when the window closes.
///
/// Closing itself is guarded with SwiftUI's `windowDismissBehavior` (see
/// DatabaseContentView): a window can close only when everything is saved.
struct WindowObserver: NSViewRepresentable {
    let document: DatabaseDocument

    func makeNSView(context: Context) -> ObserverView { ObserverView(document: document) }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.window?.isDocumentEdited = document.hasUnsavedChanges
    }

    final class ObserverView: NSView {
        let document: DatabaseDocument
        nonisolated(unsafe) private var observer: NSObjectProtocol?

        init(document: DatabaseDocument) {
            self.document = document
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, observer == nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [document] _ in
                MainActor.assumeIsolated { document.close() }
            }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
