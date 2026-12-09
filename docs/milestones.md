# Milestones

Each milestone is a **vertical slice**: something that works end to end, from KDBX bytes to UI, and that is tested against KeePassLib as the oracle. The later milestones are the plan, not a commitment. We re-plan after each slice.

## M0: Bootstrap
- Repository layout, architecture notes, this plan, license.
- CI: engine tests on Linux; the macOS build and tests on GitHub-hosted macOS runners.

## M1: Open, view and save a local KDBX
**Engine**
- Pristine KeePassLib 2.62 import. Minimal patch commits so it builds for `net10.0` with Native AOT: trim/AOT-safe, no WinForms/System.Drawing/DPAPI, key file from bytes.
- `Kedge.Engine` facade and C ABI: open, create, snapshot, get-secret, apply (add, edit or delete entries; delete groups), save, merge, close.
- Tests:
  - round-trip fidelity (KDBX 3.1/4.x; AES-KDF, Argon2d, Argon2id; AES, ChaCha20; key files)
  - merge equals KeePassLib `Synchronize`
  - ABI tests through the AOT library

**App**
- `KedgeKit` (Swift wrapper, `Codable` model), tested on macOS and Linux.
- Sandboxed app with the app group entitlement:
  - Open… with security-scoped bookmarks and a recent-databases list.
  - Unlock with a password and/or key file.
  - Three-pane browser: group tree, entry list with quick search, entry detail.
  - Reveal or copy a password; the pasteboard is marked concealed and cleared after a timeout.
  - Edit standard fields, add or delete entries (deleting goes to the recycle bin).
  - Saving (automatic after each edit, and ⌘S): coordinated read-check-write. If the file changed on disk, merge with KeePassLib Synchronize first. Never overwrite blindly.

**Done when:** a database created by Windows KeePass opens, can be edited and saved in Kedge, and still opens in Windows KeePass with nothing lost. A save while KeePass on Windows has also saved merges both sets of edits.

## M1b: Test foundation
Kedge is developed largely with AI agents, so the tests are the safety net and the specification.
- `AGENTS.md`: how to build and test each layer, where tests go, and the invariants no change may break.
- View logic pulled out of SwiftUI views into plain, unit-tested types.
- XCUITest end-to-end flows against the real app, in CI.
- KeePassXC as a second interop oracle for the engine.
- Coverage in the CI summary for engine, KedgeKit and app.

## M2: AutoFill spike and native Argon2  ← *current*
- Statically link libargon2 into the engine dylib. Benchmark it against managed Argon2. Done: on Apple silicon it is 3.4× faster at KeePass's default parameters (64 MiB, 2 iterations) and 2.5× faster at 256 MiB, 4 iterations.
- Minimal `ASCredentialProviderViewController` extension:
  - links the engine dylib
  - opens a KDBX copy from the app group container
  - fills one credential
- Measure cold start, peak memory and KDF time inside the extension (shown at the bottom of its window and logged). **Decide:** in-process engine vs. a resident XPC helper, and whether we need a GC heap limit.

## M3: Everyday editing parity
- Group create, rename, move and delete; drag and drop. Done: moves keep KeePass's semantics (only the location time changes, so synchronization carries them), and moving out of the recycle bin restores.
- Entry history (view and restore). Done: earlier versions open read-only, with their secrets, and Restore works as in KeePass (the current state goes into the history).
- Attachments (add, export, preview). Done: added from the detail view without replacing one of the same name, removed into the history like any edit, saved anywhere, previewed in Kedge from memory if they are plain text, images or PDFs, otherwise in Quick Look from a temporary copy that is deleted when the preview closes.
- Custom string fields (protected flag); tags; expiry; custom icons (view). Done: expiry is edited in the entry editor; expired entries are struck through in the list and marked in the detail view, checked when shown, not on a timer.
- Password generator. Done: in the entry editor and in its own window (⌥⌘G); random characters from the system's cryptographic generator, ASCII only, by default 20 characters with at least one of each kind, a small special set (`!$`, on the same keys on US, UK and German keyboards, and unlike `+ % & = #` without special meaning in web forms), and without look-alikes or the letters QWERTY and QWERTZ swap. Passphrases may come later.
- Autosave after committed edits, `NSFilePresenter` live reload and merge. Done: a change saved elsewhere is loaded as soon as the file presenter reports it, or when Kedge becomes active; with unsaved changes it is merged when they are saved. One with another key or another database locks the window, unless that would drop unsaved changes. (Database-wide undo/redo is intentionally out of scope: text fields have system undo while editing, and committed changes are covered by entry history, the recycle bin and delete confirmations, without keeping secrets on an undo stack or fighting KeePass's merge semantics.)
- Auto-lock on sleep, screen lock and idle (notification-driven); lock all (⌘L). Done except idle: sleep, screen lock and switching users lock every database, as does ⌘L. What loses nothing is locked at once; unsaved changes are saved first, and a database whose changes can't be saved stays unlocked rather than lose them. An open entry editor delays its database's lock until it closes, and a copied secret is cleared. Locking when idle needs a setting and comes later.
- Multi-word search across non-secret fields, tags, group names and attachment names (⌘F). Done in Swift on the snapshot (engine-side regex/field search and search tokens are intentionally out of scope).

## M4: Touch ID and quick unlock
- Keychain-cached transformed key, keyed by the KDF salt hash. `.biometryCurrentSet`, ThisDeviceOnly, shared access group, expiry enforced by Kedge (timeout, reboot, manual lock).
- KeePassLib patches: open with a precomputed transformed key; optionally keep the KDF salt on save.
- Separate opt-in: store the composite (password-equivalent) key.

## M5: AutoFill as a feature
- Populate `ASCredentialIdentityStore` from all unlocked databases' entries (no secrets).
- URL and domain matching close to KeePass/KeePassXC conventions.
- TOTP (KeePass `TimeOtp-*` fields).
- Fill from the app group cache. Unlock with quick unlock.
- Passkeys **(open)**: there is no standard KDBX representation yet. Look at what KeePassXC stores.

## M6: OneDrive via Microsoft Graph
- OAuth 2.0 PKCE with `ASWebAuthenticationSession`. Refresh token in the keychain. No MSAL unless it pays for itself.
- `DatabaseSource` for a drive item: download, upload with `If-Match: eTag`, HTTP 412 → read, merge, retry.
- Local cache in the app group container; offline edits queue and are merged on reconnect.
- Change detection on activate, unlock and save. A low-frequency check while unlocked only if we can justify it. No push channel without a server.

## M7: Polish and distribution
- Signing, notarization, packaging.
- Import/export (CSV, KeePass XML), print, localization, accessibility audit, Help.
- KeePass features that need macOS equivalents: triggers, plugins (no), Auto-Type (replaced by AutoFill).
