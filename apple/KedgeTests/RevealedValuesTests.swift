// SPDX-License-Identifier: GPL-2.0-or-later
import Testing
@testable import Kedge

/// A revealed password must never be shown for another entry, after the
/// entry changed (an edit or a merge), or after the detail was cleared.
@Suite struct RevealedValuesTests {
    @Test func shownOnlyForTheEntryAndVersionItWasReadFor() {
        var revealed = RevealedValues()
        revealed.reveal("revealed-value", for: revealed.request("Password", entry: "A", version: 1))
        #expect(revealed.value("Password", entry: "A", version: 1) == "revealed-value")
        #expect(revealed.value("Password", entry: "B", version: 1) == nil)  // another entry
        #expect(revealed.value("Password", entry: "A", version: 2) == nil)  // edited or merged
        #expect(revealed.value("API Key", entry: "A", version: 1) == nil)   // another field
    }

    /// A reveal started on A, the user switches to B and back to A before it
    /// completes: the late value must not appear, and must not replace what
    /// was revealed since.
    @Test func aRevealStillRunningWhenTheDetailChangedIsDropped() {
        var revealed = RevealedValues()
        let pending = revealed.request("Password", entry: "A", version: 1) // reveal of A's password begins
        revealed.hideAll()                                     // user selects B
        revealed.hideAll()                                     // and A again
        revealed.reveal("key", for: revealed.request("API Key", entry: "A", version: 1))
        #expect(!revealed.isCurrent(pending))
        revealed.reveal("late", for: pending) // the old read completes
        #expect(revealed.value("Password", entry: "A", version: 1) == nil)
        #expect(revealed.value("API Key", entry: "A", version: 1) == "key")
    }

    @Test func revealingForANewVersionForgetsTheOldValues() {
        var revealed = RevealedValues()
        revealed.reveal("old", for: revealed.request("Password", entry: "A", version: 1))
        revealed.reveal("key", for: revealed.request("API Key", entry: "A", version: 2))
        #expect(revealed.value("API Key", entry: "A", version: 2) == "key")
        #expect(revealed.value("Password", entry: "A", version: 2) == nil)
    }

    /// Hiding a field drops reads of it still running: with two reveals
    /// pending, the later one must not show the field again after Hide.
    @Test func hideAndHideAll() {
        var revealed = RevealedValues()
        let second = revealed.request("Password", entry: "A", version: 1) // a second click while reading
        revealed.reveal("pw", for: revealed.request("Password", entry: "A", version: 1))
        revealed.reveal("key", for: revealed.request("API Key", entry: "A", version: 1))
        revealed.hide("Password")
        revealed.reveal("pw", for: second) // completes after Hide
        #expect(revealed.value("Password", entry: "A", version: 1) == nil)
        #expect(revealed.value("API Key", entry: "A", version: 1) == "key")
        revealed.reveal("pw", for: revealed.request("Password", entry: "A", version: 1)) // revealing again works
        #expect(revealed.value("Password", entry: "A", version: 1) == "pw")
        revealed.hideAll()
        #expect(revealed.value("API Key", entry: "A", version: 1) == nil)
    }
}
