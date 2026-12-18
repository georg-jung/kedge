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

## M2: AutoFill spike and native Argon2
- Statically link libargon2 into the engine dylib. Benchmark it against managed Argon2. Done: on Apple silicon it is 3.4× faster at KeePass's default parameters (64 MiB, 2 iterations) and 2.5× faster at 256 MiB, 4 iterations.
- Minimal `ASCredentialProviderViewController` extension. Done:
  - links the engine dylib
  - opens a KDBX copy from the app group container
  - fills one credential
- Measure cold start, peak memory and KDF time inside the extension (shown at the bottom of its window and logged). **Decide:** in-process engine vs. a resident XPC helper, and whether we need a GC heap limit. Done, on an M5 Mac with 32 GB, filling from Safari. Start-up is the time from process start to the first request, which includes loading the engine library; its .NET runtime starts lazily on the first engine call, which took 1 ms. Unlock includes reading the cached file; memory is the process's physical footprint, which is what macOS counts for an extension, and the peak is over the process's lifetime:

  | Database | Start-up | Unlock | Memory after unlock | Peak |
  |---|---|---|---|---|
  | 24 entries, Argon2d 64 MiB, 2 iterations, 2 lanes | 237 ms | 56 ms | 21 MB | 87 MB |
  | 3,003 entries with history and attachments (6.1 MB), Argon2d 64 MiB, 2 iterations, 2 lanes | 156 ms | 152 ms | 136 MB | 156 MB |
  | 24 entries, Argon2d 1 GiB, 2 iterations, 2 lanes | 112 ms | 506 ms | 21 MB | 1,094 MB |

  The system keeps the process for later requests. Argon2's buffer is freed after unlocking (libargon2 allocates and frees it itself), but what parsing the database used stays: after a fill from the large database the idle process still had 136 MB, and the next unlock reused it (145 MB after; the lifetime peak of 215 MB is those 136 MB plus Argon2's buffer). This is the managed heap: in a later run `vmmap` found 109 MiB of the idle process's 129 MiB (135 MB) in the .NET GC's heap reservation, and only about 9 MiB in `malloc`. Closing the session releases the database, but nothing collects it while the process is idle.

  **Decided:** the engine stays in the extension's process, without an XPC helper. macOS let the extension reach 1.1 GB without ending it. No GC heap limit either: the peak is the native Argon2 buffer, which such a limit doesn't cover, and on the parsed database it would only make large databases fail to open. Instead the engine should give that memory back when a session closes (M5).
- System Settings lists Kedge under AutoFill only if the app, not just the extension, has the credential provider entitlement, so both targets need a provisioning profile, i.e. a build signed with a team.

## M3: Everyday editing parity
- Group create, rename, move and delete; drag and drop. Done: moves keep KeePass's semantics (only the location time changes, so synchronization carries them), and moving out of the recycle bin restores.
- Entry history (view and restore). Done: earlier versions open read-only, with their secrets, and Restore works as in KeePass (the current state goes into the history).
- Attachments (add, export, preview). Done: added from the detail view without replacing one of the same name, removed (after confirming) into the history like any edit, saved anywhere, previewed in Kedge from memory if they are images, PDFs or plain text (whatever the name, so key files too; copied as a secret), otherwise in Quick Look from a temporary copy that is deleted when the preview closes.
- Custom string fields (protected flag); tags; expiry; custom icons (view). Done: expiry is edited in the entry editor; expired entries are struck through in the list and marked in the detail view, checked when shown, not on a timer.
- Password generator. Done: in the entry editor and in its own window (⌥⌘G); random characters from the system's cryptographic generator, ASCII only, by default 20 characters with at least one of each kind, a small special set (`!$`, on the same keys on US, UK and German keyboards, and unlike `+ % & = #` without special meaning in web forms), and without look-alikes or the letters QWERTY and QWERTZ swap. Passphrases may come later.
- Autosave after committed edits, `NSFilePresenter` live reload and merge. Done: a change saved elsewhere is loaded as soon as the file presenter reports it, or when Kedge becomes active; with unsaved changes it is merged when they are saved. One with another key or another database locks the window, unless that would drop unsaved changes. (Database-wide undo/redo is intentionally out of scope: text fields have system undo while editing, and committed changes are covered by entry history, the recycle bin and delete confirmations, without keeping secrets on an undo stack or fighting KeePass's merge semantics.)
- Auto-lock on sleep, screen lock and idle (notification-driven); lock all (⌘L). Done: sleep, screen lock and switching users lock every database, as does ⌘L. What loses nothing is locked at once; unsaved changes are saved first, and a database whose changes can't be saved stays unlocked rather than lose them. An open entry editor delays its database's lock until it closes, and a copied secret is cleared. Locking when idle came with its setting (M3c).
- Multi-word search across non-secret fields, tags, group names and attachment names (⌘F). Done in Swift on the snapshot (engine-side regex/field search and search tokens are intentionally out of scope).

## M3b: Quick browsing and custom icons
- Recently modified view in the sidebar (entries outside the recycle bin sorted by `LastModificationTime` descending) plus an optional `Modified` column in `EntryTable` (hidden by default via `TableColumnCustomization`). Done: the view has a sort order and columns of its own, with the Modified column shown, so changing them there leaves the other views alone; the columns shown are kept with the window.
- Custom icons (offline): pick an existing custom icon from the database, choose or paste an image (scaled to 64×64 PNG in Swift, deduplicated by bytes in `kedge_db_apply`), or reset to the standard icon from a popover in the entry editor. No separate icon-manager UI. Done: the popover also offers KeePass's 69 standard icons, and choosing one removes a custom icon, as in KeePass; an image can also be dropped on the popover, or pasted there with ⌘V; choosing an icon is part of the entry's edit (history backup and touch, as in KeePass's entry dialog); a new icon is added to the database only with the edit that uses it, without a name or modification time, so the file doesn't need KDBX 4.1. Unused icons stay in the database, as in KeePass; removing them is left to KeePass or KeePassXC.

## M3c: Settings window and idle auto-lock
- Settings window (`⌘,`) with M3's deferred idle auto-lock preference (and later sections for M4, M5b and M6). Done: all databases lock once Kedge hasn't been used for 1, 5, 15 (the default) or 30 minutes, 1 or 4 hours, or never. It is about Kedge, not the Mac, whose idle time the screen lock covers: while Kedge is the active app any input counts, and while another app is active none does. It locks like sleep does: an open entry editor delays its database's lock until it closes, even if Kedge is in use again by then, and changes that can't be saved keep theirs unlocked.
- Ordinary preferences live in injectable `UserDefaults` with fail-closed defaults and strict validation (fixed enum values rather than arbitrary integers), tested with unit, layout and accessibility checks. Done: the choices are stored by name, and anything else stored locks after the default time.

## M4: Touch ID and quick unlock  ← *current*
- Data Protection Keychain-cached `transformed` key (never the master password / composite key), keyed by the KDF salt hash, configured in M3c's Settings window. `.biometryCurrentSet`, `ThisDeviceOnly`, shared keychain access group so AutoFill opens without running Argon2 (avoiding the KDF delay, which is short at KeePass's defaults but a second or more when the parameters are tuned up, and the Argon2 memory spike). Expiry enforced by Kedge (timeout, reboot via `kern.bootsessionuuid`, manual lock), with `expiresAt` and the boot UUID stored in Keychain item attributes (e.g. `kSecAttrGeneric`, readable without prompting Touch ID and write-protected by the access group; verify attribute-only reads, silent deletion of expired items, and `kern.bootsessionuuid` inside App Sandbox during implementation; see [architecture.md](architecture.md) §4.2).
- Read-only until full unlock: quick-unlocked sessions can browse, copy, AutoFill and serve SSH keys, with zero unsaved state in memory. Any editing action prompts for the master key *before* opening the editor or applying a mutation, upgrading the session to full read/write saving with normal fresh KDF salts.
- Single KeePassLib patch: open with a precomputed transformed key (and read it after open/save to refresh the cache). No "keep KDF salt on save" patch and no composite-key storage opt-in.

## M5: AutoFill as a feature
- Populate `ASCredentialIdentityStore` from all unlocked databases' entries (no secrets).
- Shared PSL-backed URL and domain matching (extending `apple/Shared/AutoFillCandidates.swift` or moving into a shared module with a bundled, maintainable Public Suffix List), close to KeePass/KeePassXC conventions and reused by M5b.
- Fill from the app group cache, unlocked with Touch ID quick unlock (M4).
- Give memory back when a session closes, so an idle extension (and the locked app) doesn't keep what parsing the database took: M2 measured 136 MB idle after a 3,000-entry database. Goal: the idle footprint back near the 21 MB of a small database, without slowing down the fill. The session closes before the password goes to Safari, so a blocking collection there could delay every fill: measure fill latency along with the footprint before choosing how and when to collect. Read the idle footprint off the same process's next request, before unlocking again.
- Passkeys are intentionally out of scope (no standard KDBX / KeePass 2.x representation, high complexity). TOTP (`TimeOtp-*` / `otpauth://` fields, pure Swift + CryptoKit) is deferred as an optional small follow-up.

## M5b: Local interop protocol and browser extensions (Chrome / Firefox)
Independent of M6; builds on M3c (Settings window), M4 (Data Protection Keychain and read-only quick unlock) and M5 (shared URL/domain matcher). Future consumers and deferred capabilities (CLI/MCP, Windows KeePass 2.x, `proposeSave`, `getTotp`) stay out of v1.
- **Spike first:** verify code signing and entitlements of an embedded non-inheriting portable-C native-messaging proxy (`kedge-browser-proxy`), sandbox startup when spawned by unsandboxed Chrome/Firefox, and App Group socket access (including macOS 15 group-container TCC checks) before building the full slice.
- **Local Interop Protocol (`v: 1`, `docs/ipc-protocol.md`, `protocol/schema.json`, plus a boundary section in `docs/architecture.md`):** 4-byte LE length-prefixed JSON-RPC 2.0 (1 MiB cap, enforced before allocation) over stdin/stdout and a short App Group Unix socket (`i.sock`, `< 104`-byte `sun_path`). Fixed `v: 1` suite with zero third-party crypto: commit-then-reveal SAS pairing (as in Bluetooth numeric comparison / ZRTP) over `P-384 ECDH → HKDF-SHA384 → PSK (256-bit)`, followed by per-session 32-byte random nonces from both sides + `HKDF-SHA256` (three domain-separated keys `auth`, `c2s`, `s2c`, compatible with WebCrypto `extractable: false`) + mutual key confirmation via `auth` → `AES-256-GCM` with strict monotonic sequence numbers `1..2³²−1` (then the session ends). Classical `P-384` is used in `v: 1` because WebCrypto in target browsers does not yet offer ML-KEM (re-check at implementation time; `v: 2` upgrades to a hybrid PQ suite) and pairing only crosses local pipes. Full client records (`clientId`, `psk`, `clientKind`, `scopes`) live in the Data Protection Keychain (never in `.kdbx` or `UserDefaults`). Threat model: `extractable: false` protects against JS, and encrypted sessions raise the bar against manifest or proxy tampering, but a same-UID local process that can read the browser profile's unencrypted IndexedDB gets the PSK and can claim any URL to silently retrieve passwords for entries that have one.
- **Least-privilege API:** `entries/listMatches` and `entries/search` return metadata only (excluding the recycle bin, flagging expired entries); `entries/getSecret` fetches one field on demand (`Password` only for `autofill` scope: silent on exact/eTLD+1 match without HTTPS→HTTP downgrade, quick native confirmation in Kedge when picked via search without a matching URL). Follow-up capabilities stay gated behind `capabilities`.
- **Browser extension (`browser-extension/`) & Settings:** one TypeScript MV3 codebase (`chrome.zip` + `firefox.zip` with explicit `<all_urls>` onboarding); focus dropdown in a `closed` Shadow DOM (`popover="manual"`) on unambiguous login fields (with inline search for URL-less entries), toolbar popup, `⌘⇧L` and context menu; 2-step login state (`entryId` only, never passwords) in `chrome.storage.session`; strict `sender.origin` check rejecting opaque sandboxed iframes; no background polling (`APP_NOT_RUNNING`). Guided one-time `NSOpenPanel` manifest installer (real home dir via `getpwuid`, no persisted bookmark, translocation warning) and paired-client management.
- **Tests:** separate `KedgeIPC` target (keeping `KedgeKit` buildable on Linux via `IPCCrypto` or Linux-only `swift-crypto`), Swift↔TypeScript crypto vectors on macOS CI, schema parity, C proxy tests, Playwright Chromium E2E flows, and app unit/layout/accessibility tests.

## M6: Built-in SSH agent
- Unix domain socket inside the app group container (App Sandbox compatible, staying under the 104-byte `sun_path` limit), used via `IdentityAgent` or `SSH_AUTH_SOCK`.
- OpenSSH agent protocol (`REQUEST_IDENTITIES`, `SIGN_REQUEST`) for OpenSSH-format private keys stored as entry attachments (passphrase in the password field), compatible with KeeAgent / KeePassXC conventions. Keys are dropped from memory on lock, sleep and screen lock.
- Builds on M3c's Settings window and lands in small reviewable slices: unencrypted Ed25519/ECDSA keys via `CryptoKit` and the socket agent first, then passphrase-protected keys (`bcrypt_pbkdf` + AES-CTR/CBC, following Rule 7 in `AGENTS.md`), and RSA keys separately if needed.
- Tested end to end in CI against OpenSSH (`ssh-add -L`, `ssh-keygen -Y sign`/`verify`) as the oracle.

## M7: Direct cloud storage (OneDrive, later Google Drive / Dropbox)
- Talk to cloud storage APIs directly behind `DatabaseSource`, so no desktop sync client is required on the Mac.
- Start with OneDrive via Microsoft Graph: OAuth 2.0 PKCE with `ASWebAuthenticationSession`, refresh token in the keychain (no MSAL unless it pays for itself), download, upload with `If-Match: eTag`, HTTP 412 → read, merge, retry.
- Local cache in the app group container; offline edits queue and are merged on reconnect. Change detection on activate, unlock and save (no push channel without a server).
- Later backends on the same `DatabaseSource` abstraction as needed: Google Drive, Dropbox.

## M8: Polish and distribution
- Signing, notarization, packaging.
- Localization (accessibility audit is already in CI).
- Optional: explicit "Download Favicon" button in the entry editor (on-demand only, directly from the entry's domain via `URLSessionConfiguration.ephemeral`, once `com.apple.security.network.client` is enabled for M7).
- Intentionally out of scope (handled by KeePass / KeePassXC): CSV/XML import/export, printing, triggers, plugins, Auto-Type (replaced by AutoFill).
