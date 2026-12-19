# Working on Kedge

Kedge is a macOS KeePass client: upstream KeePassLib (C#), compiled with .NET Native AOT into `libKedgeEngine.dylib`, behind a small C ABI, with a Swift/SwiftUI app on top. Read [docs/architecture.md](docs/architecture.md) before changing a boundary, and [docs/upstream.md](docs/upstream.md) before touching `engine/upstream/`.

## Rules

1. **Every behaviour change comes with a test** in the lowest layer that can show it (table below). A bug fix starts with a test that fails without the fix.
2. **Never weaken the oracle.** Don't relax, skip or delete a failing round-trip, merge or interop test to get green. Find out why it fails. If the expectation itself is wrong, say so explicitly in the commit message.
3. **Invariants** that no change may break:
   - The engine works on **bytes, not paths**. Keys go in as raw bytes. The facade (`engine/src/Kedge.Engine`) does no file I/O and starts no processes (enforced by its `BannedSymbols.txt`; add what it misses).
   - **No blind overwrite.** Every write is check-then-write against the version that was read. On a conflict, read, merge, retry.
   - **Never merge across a different database** (different root group) **or a different master key.** Saving is blocked instead, and the user can save a copy or discard.
   - Secrets aren't in snapshots and aren't logged. They're fetched one field at a time and wiped (`SecureBytes`).
   - App Sandbox on. No polling: work happens on user action or a system notification.
4. **Keep it simple.** Kedge doesn't need to handle every edge case in-app. When a rare case can be handed to KeePass or KeePassXC with a clear message, prefer that to a new flow.
5. **KeePassLib patches** are separate `KeePassLib patch:` commits that touch only `engine/upstream/` (see docs/upstream.md). Never mix them with Kedge code. A PR that contains patch commits is merged with rebase or a merge commit, so that the series survives; any other PR can be squashed. CI checks these rules (`scripts/check-upstream-commits.py <base>..<head>`).
6. **The repository is public-facing.** Don't liken Kedge to commercial products or position it against them. Naming other projects as a reference or for interop is fine. No private or distribution deliberations in code, docs or commit messages.
7. **Cryptography.** Rely on KeePassLib for KDBX and on OS frameworks (`CryptoKit`, `Security`, `CommonCrypto`) for everything else, and avoid unproven third-party libraries. Don't invent custom cryptographic schemes. Implementing a missing standard primitive yourself (e.g. `bcrypt_pbkdf`) requires a brief pro/con discussion and explicit maintainer approval, a narrow threat model, and verification against reference vectors and an established oracle (e.g. OpenSSH). For new protocols and primitives Kedge controls:
   - Use standard, well-tested post-quantum (or hybrid, e.g. ML-KEM + X25519) algorithms where platform support makes them pragmatic (e.g. `MLKEM`/`MLDSA` on macOS 26+, including in the Secure Enclave), and keep protocols upgradeable with fixed, versioned suites (no ad-hoc cipher negotiation) so moving to post-quantum later isn't blocked by the architecture.
   - Prefer symmetric 256-bit primitives (`AES-256-GCM`, `HKDF`) where public-key crypto isn't needed. For standalone (non-hybrid) classical ECC, avoid ~256-bit curves (`P-256` / `secp256r1`, `Curve25519` / `X25519` / `Ed25519`) and pick `P-384` (or `P-521`) instead — unless interop with an existing format/user key (e.g. existing SSH keys) or a hardware/OS constraint (e.g. Secure Enclave on macOS 15, where only P-256 is available) requires it.

## Test layers

| What | Where | Run it |
|---|---|---|
| Engine, KeePassLib as the oracle (round-trip, merge, commands) | `engine/tests/Kedge.Engine.Tests` (TUnit) | `make engine-test` (any OS) |
| Same suite under Native AOT, with native libargon2 (JIT runs use managed Argon2) | same | `dotnet publish engine/tests/Kedge.Engine.Tests -c Release -r <rid> -p:PublishAot=true -o build/tests-aot && build/tests-aot/Kedge.Engine.Tests` |
| Interop with KeePassXC | `KeePassXcInteropTests.cs` | set `KEDGE_KEEPASSXC_CLI=/path/to/keepassxc-cli`; skipped otherwise |
| C ABI and Swift wrapper | `apple/KedgeKit/Tests` (Swift Testing) | `make kit-test` (macOS or Linux) |
| App logic: save/merge/lock state machine, browser and editor logic, AutoFill logic (`apple/Shared`) | `apple/KedgeTests` (Swift Testing) | `make app-test` (macOS) |
| Layout of the main views, rendered off screen (`LayoutTests`) | `apple/KedgeTests` | `make app-test` (macOS) |
| End to end through the UI, and the system's accessibility audit of the main screens | `apple/KedgeUITests` (XCUITest, own scheme) | `make ui-test` (macOS; takes over mouse and keyboard) |
| Coverage of engine and KedgeKit, informational | — | `make coverage` |

Where a new test goes:
- **Engine behaviour** (format, merge, commands): `engine/tests`, with KeePassLib as the oracle where possible. The tests also run as Native AOT, so the test project turns trim/AOT warnings into errors: use assertions without reflection, e.g. `IsEquivalentTo(expected, StringComparer.Ordinal)` rather than the overload without a comparer.
- **Swift API across the ABI:** `apple/KedgeKit/Tests`. A change to the C ABI or to the JSON model (`Model.cs`/`Model.swift`) goes through `AbiContractTests` (NULL and bad arguments, statuses, schema parity).
- **Decisions in the app** (what is listed, what is saved, when saving is blocked): move the logic into a plain type next to `BrowserLogic` (`apple/Kedge/Model/BrowserLogic.swift`), `EditorForm` or `DatabaseDocument`, and test it in `apple/KedgeTests`. Keep SwiftUI views thin.
- **Layout** of a new popover, sheet or utility window: a relational check in `LayoutTests` (it fits without scrolling, its button bar doesn't cover the form, its controls are inside and apart), never pixel sizes.
- **Accessibility:** `testAccessibilityAuditOfMainScreens` runs `performAccessibilityAudit()` on the main screens; a new screen gets audited there. Fix what it finds (an icon-only button gets a `Label` with `.labelStyle(.iconOnly)`). Only an issue in a macOS control Kedge can't change is ignored, matched in `AccessibilityAudit.swift` as narrowly as possible, with the reason. Unnamed groups without an identifier are SwiftUI's and AppKit's and are ignored, so a container of Kedge's own (`.accessibilityElement(children: .contain)`) gets an `accessibilityIdentifier` and a label. Contrast isn't audited (macOS 26 flags text in system colors throughout): check a color of Kedge's own by eye.
- **UI tests** are for flows a user would notice breaking. Keep them few; they're slow. New controls they need get an `accessibilityIdentifier` (`area.control`, e.g. `editor.commit`). Start a new test unlocked (`launchUnlocked`, via the Debug-only `UITestHooks`); only the unlock test goes through the Open panel and the password field. Run them with `make ui-test` (or the CI workflow), not ⌘U in Xcode: they need the unsandboxed ad-hoc build.

## Screenshots

To see a UI change without a Mac, take screenshots of the main screens, light and dark: run the `Screenshots` workflow (`.github/workflows/screenshots.yml`) on the branch, or label the pull request `screenshots` to take them on each push. The PNGs are in the run's `screenshots` artifact; master's latest run has the "before" pictures (kept 14 days; else run it on master). Locally: `make screenshots` (into `build/screenshots`). A new screen goes into `ScreenshotTests` (`apple/KedgeUITests`). The artifact's `app-icon` folder has the app icon (`apple/Kedge/AppIcon.icon`) as the system draws it in each appearance (`scripts/render-icon-previews.sh`).

## Building

Requirements are in the [README](README.md). The engine dylib must be built before KedgeKit or the app: `make engine` writes `build/engine/current/`. `make xcode` generates `apple/Kedge.xcodeproj` from `apple/project.yml`; never commit the generated project.

`Kedge.Engine` and its tests build with warnings as errors, Native AOT's included (also in KeePassLib code they reach); KeePassLib's own and NuGet audit warnings stay warnings.

CI (`.github/workflows/ci.yml`) runs for pull requests, pushes to master and manual runs, on GitHub-hosted runners. Linux runs the engine tests (JIT and AOT, with KeePassXC) and the KedgeKit tests. macOS (Apple silicon) runs the engine tests under AOT, the KedgeKit tests, the app's unit tests and the UI tests.
