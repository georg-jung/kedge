// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

@MainActor
extension XCUIApplication {
    /// Runs the system's accessibility audit on what is on screen. Each issue
    /// fails the test, naming the screen and the element, unless it is an
    /// issue of a macOS control that Kedge can't fix (`isSystemIssue`).
    ///
    /// Contrast isn't audited. Kedge's text is in system colors (.primary,
    /// .secondary, and red for errors) on system backgrounds, and the audit
    /// flags plain text throughout: table and sidebar rows, form labels, the
    /// banner on bar material, a window dimmed under a sheet, measuring the
    /// same style once as failed, once as nearly passed. A color of Kedge's
    /// own needs a look by eye.
    ///
    /// `ignoringParentChildWithoutElement`: with the New Database sheet up,
    /// macOS 26 reports one parent/child mismatch without an element, so
    /// there is nothing to name or fix. It isn't the sheet's Form or the
    /// launcher's list (it stays without either), and no other sheet has it.
    func auditAccessibility(_ screen: String, ignoringParentChildWithoutElement: Bool = false,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        // SwiftUI's PasteButton (icon popover) is drawn by the system, and
        // the element inside it has no description Kedge can give it.
        let pasteButton = element("icon.paste")
        let pasteFrame = pasteButton.exists ? pasteButton.frame : nil
        try performAccessibilityAudit(for: .all.subtracting(.contrast)) { issue in
            if ignoringParentChildWithoutElement, issue.auditType == .parentChild, issue.element == nil { return true }
            if issue.isSystemIssue { return true }
            if let pasteFrame, issue.auditType == .sufficientElementDescription, let element = issue.element,
               element.elementType == .other, pasteFrame.insetBy(dx: -1, dy: -1).contains(element.frame) { return true }
            XCTFail("Accessibility audit, \(screen): \(issue.summary)", file: file, line: line)
            return true // recorded above, with the screen and the element
        }
    }
}

@MainActor
private extension XCUIAccessibilityAuditIssue {
    /// An issue the audit reports in macOS's own controls and containers,
    /// which Kedge can't change. Observed on GitHub's macOS 26 VMs. Every
    /// attribute read is a round trip to the app, and a screen has dozens of
    /// these issues: read as few as possible.
    var isSystemIssue: Bool {
        guard let element else { return false }
        let type = element.elementType

        // The Touch Bar that GitHub's macOS VMs emulate, and its "emoji &
        // symbols" button (no description, no action): system UI.
        if type == .touchBar { return true }
        if type == .popUpButton, element.label == "emoji & symbols" { return true } // the VMs run in English

        // An NSPopover has no description of its own.
        if auditType == .sufficientElementDescription, type == .popover { return true }

        // Unnamed groups that SwiftUI and AppKit put around content that is
        // named itself: the rows, cells and section headers of a List or
        // Table, the panes of a split view, a popover's or a sheet's content,
        // the window controls (these also fail parent/child, as do section
        // headers). They have no identifier. A container of Kedge's own
        // (`.accessibilityElement(children: .contain)`) gets one, and a label
        // (AGENTS.md), so an issue of it is reported.
        return type == .group && (auditType == .sufficientElementDescription || auditType == .parentChild)
            && element.identifier.isEmpty
    }

    var summary: String {
        var text = compactDescription
        if let element {
            text += " — element type \(element.elementType.rawValue), identifier '\(element.identifier)', "
                + "label '\(element.label)', title '\(element.title)', value '\(element.value ?? "")', frame \(element.frame)"
        }
        return text + " — \(detailedDescription)"
    }
}
