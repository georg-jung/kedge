// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

@MainActor
extension XCUIApplication {
    /// Runs the system's accessibility audit on what is on screen. Each issue
    /// fails the test, naming the screen and the element, unless it is an
    /// issue of a macOS control that Kedge can't fix (`SystemIssues`).
    ///
    /// `ignoringParentChildWithoutElement`: with the New Database sheet up,
    /// macOS 26 reports one parent/child mismatch without an element, so
    /// there is nothing to name or fix. It isn't the sheet's Form or the
    /// launcher's list (it stays without either), and no other sheet has it.
    func auditAccessibility(_ screen: String, ignoringParentChildWithoutElement: Bool = false,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let system = SystemIssues(app: self)
        try performAccessibilityAudit { issue in
            if ignoringParentChildWithoutElement, issue.auditType == .parentChild, issue.element == nil { return true }
            if system.ignores(issue) { return true }
            XCTFail("Accessibility audit, \(screen): \(issue.summary)", file: file, line: line)
            return true // recorded above, with the screen and the element
        }
    }
}

/// Issues the audit reports in macOS's own controls and containers, which
/// Kedge can't change, and the contrast of text (see below). Each is matched
/// as narrowly as it can be: by audit type, element type and where the
/// element is. Observed on GitHub's
/// macOS 26 VMs. Every attribute read is a round trip to the app, and a
/// screen has a hundred or so of these issues: read as few as possible.
@MainActor
private final class SystemIssues {
    private let app: XCUIApplication
    /// Read once per audit, when first needed.
    private lazy var windows = app.windows.allElementsBoundByIndex.map(\.frame)
    private lazy var sheets = app.sheets.allElementsBoundByIndex.map(\.frame)
    private lazy var outlines = app.outlines.allElementsBoundByIndex.map(\.frame)
    private lazy var splitGroups = app.splitGroups.allElementsBoundByIndex.map(\.frame)
    private lazy var popovers = app.popovers.allElementsBoundByIndex.map(\.frame)

    init(app: XCUIApplication) { self.app = app }

    func ignores(_ issue: XCUIAccessibilityAuditIssue) -> Bool {
        guard let element = issue.element else { return false }
        let type = element.elementType

        // The Touch Bar that GitHub's macOS VMs emulate, and its "emoji &
        // symbols" button (no description, no action): system UI.
        if type == .touchBar { return true }
        if type == .popUpButton, element.label == "emoji & symbols" { return true }

        // The contrast of text isn't checked at all. Kedge's text is in
        // system colors (.primary, .secondary, and red for errors) on system
        // backgrounds, and the audit flags plain text throughout: table and
        // sidebar rows, form labels, the banner on bar material, a window
        // dimmed under a sheet, measuring the same style once as failed,
        // once as nearly passed. Text in a color of Kedge's own needs a
        // look by eye.
        if issue.auditType == .contrast, type == .staticText { return true }

        // An NSPopover has no description of its own.
        if issue.auditType == .sufficientElementDescription, type == .popover { return true }

        // Unnamed: "no description" says so; window controls and section
        // headers that fail parent/child have no name either.
        guard type == .group,
              issue.auditType == .sufficientElementDescription || issue.auditType == .parentChild else { return false }
        let frame = element.frame

        // A 14×14 group at a window's top left: the window controls
        // (close, minimize, zoom), not a child of their parent.
        if issue.auditType == .parentChild, frame.width <= 20, frame.height <= 20,
           windows.contains(where: { $0.contains(frame) && frame.minX - $0.minX < 100 && frame.minY - $0.minY < 40 }) {
            return true
        }

        // Unnamed containers that SwiftUI and AppKit put around content that
        // is named itself. Any group in a List or Table: its rows, section
        // headers and cells (the sidebar, the entries, the recent databases;
        // a section header row also fails parent/child).
        if outlines.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(frame) }) { return true }
        guard issue.auditType == .sufficientElementDescription else { return false }
        // A popover's content view: the popover's frame, arrow included.
        if popovers.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(frame) && $0.insetBy(dx: 1, dy: 1).width <= frame.width }) {
            return true
        }
        // Any group about as tall as a split view or a window: the panes and
        // columns of NavigationSplitView and the history's HSplitView.
        if splitGroups.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(frame) && frame.height >= $0.height - 40 }) {
            return true
        }
        if windows.contains(where: { $0.contains(frame) && frame.height >= $0.height - 40 }) { return true }
        // A sheet's content: as wide as the sheet.
        return sheets.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(frame) && abs(frame.width - $0.width) <= 1 })
    }
}

@MainActor
private extension XCUIAccessibilityAuditIssue {
    var summary: String {
        var text = compactDescription
        if let element {
            text += " — element type \(element.elementType.rawValue), identifier '\(element.identifier)', "
                + "label '\(element.label)', title '\(element.title)', value '\(element.value ?? "")', frame \(element.frame)"
        }
        return text + " — \(detailedDescription)"
    }
}
