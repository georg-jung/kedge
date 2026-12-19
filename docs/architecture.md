# Kedge architecture

This document records the decisions and the reasons behind them. Anything marked **(open)** is undecided. Anything marked **(Mx)** is designed here but built in a later milestone.

## 1. Goals that shape the design

1. **Data safety comes before features.** A KDBX file written by Kedge must be one that Windows KeePass would have written from the same data. We get there by not reimplementing anything: KDBX, crypto, KDFs and merge all come from upstream KeePassLib.
2. **Concurrent edits are normal.** The same file is edited from Windows KeePass, and later through OneDrive. Every write is an optimistic write: if the file changed underneath us, we reload it, merge, and then write. We never overwrite blindly.
3. **Native and frugal.** Apple silicon only. No timers or polling unless something needs them. We react to file presenter callbacks, app activation, sleep and lock notifications instead. Locking when idle needs a timer (`IdleLock`): one, only while a database is unlocked, set for the earliest moment the lock can be due rather than checking at intervals.
4. **Familiar to KeePass users, but a Mac app.** KeePass concepts (groups, entries, standard fields, custom strings, attachments, history, recycle bin, tags, expiry) stay recognizable. Behavior follows macOS conventions: window tabs instead of a custom tab strip, ⌘-shortcuts, AutoFill instead of Auto-Type, the sandbox, the keychain.

## 2. Process model

```
Kedge.app (sandboxed)
├── Contents/MacOS/Kedge                 Swift app
├── Contents/Frameworks/libKedgeEngine.dylib   KeePassLib + facade, .NET Native AOT
└── Contents/PlugIns/KedgeAutoFill.appex (sandboxed)
    └── links ../../../../Frameworks/libKedgeEngine.dylib (@rpath)
```

- The engine is a plain dylib with a C ABI. It has no runtime of its own to install and needs no JIT, so no `allow-jit` entitlement. It works under the hardened runtime and in the sandbox.
- The app and the extension each load their own copy of the engine in their own process. They share data only through the **app group container**, which holds database caches and settings, and the **keychain access group**, which holds quick-unlock keys.
- The extension can't open the user's database file: the app's bookmarks to it don't work in another process. So the app copies every version it reads or writes into the app group container (`AutoFill/database.kdbx`, `apple/Shared/AutoFillCache.swift`), and the extension opens that copy. It is the same encrypted file. M2 spike: one database, the one unlocked or saved last.
- The AutoFill extension runs the engine in its own process, without a resident XPC helper. Each request is short, but the system may keep the process between requests. The M2 spike measured 110–240 ms from process start to the first request, 56 ms to unlock at KeePass's default Argon2 parameters (150 ms with 3,000 entries), and on a 32 GB Mac macOS let the extension reach 1.1 GB with Argon2 at 1 GiB without ending it ([milestones.md](milestones.md), M2).

## 3. The .NET / Swift boundary

The rule: **.NET owns the bytes and the semantics of a KeePass database. Swift owns everything about the Mac.**

| Engine (.NET, KeePassLib) | App (Swift) |
|---|---|
| KDBX 3.1/4.x parse and serialize, ciphers, KDFs (AES-KDF, Argon2d/id) | UI (SwiftUI, AppKit where SwiftUI falls short) |
| Composite key processing (password, key file formats) | File access: sandbox, security-scoped bookmarks, `NSFileCoordinator`/`NSFilePresenter` |
| Mutation semantics: history backups, touch/modification times, recycle bin, deleted-objects list | Version tokens, conflict detection, the retry loop |
| `PwDatabase.MergeIn(…, Synchronize)` | Keychain, Touch ID, quick-unlock expiry policy |
| (later) password generator profiles, OTP | AutoFill extension, OneDrive networking (Graph), clipboard, locking |

Why the line is here:
- Anything that affects what ends up in the file stays in KeePassLib. That includes when a history entry gets created and which timestamps get touched. If those rules moved to Swift we would drift from KeePass.
- The engine never sees a path or a URL. It takes **bytes in and bytes out**. That's why local files, the app group cache and OneDrive are all the same thing to the engine.

### 3.1 The C ABI

The header is [`engine/include/kedge_engine.h`](../engine/include/kedge_engine.h) and it is the source of truth. It is deliberately **coarse**: about a dozen functions, operating on whole documents.

| Function | Purpose |
|---|---|
| `kedge_abi_version` | Lets the Swift side refuse a mismatched dylib |
| `kedge_db_open(bytes, key) → handle` | Decrypt and parse. This is the slow call because it runs the KDF |
| `kedge_db_open_transformed(bytes, transformed key) → handle` | Quick unlock (§4.2): open with a cached transformed key, without the KDF; the session is read-only |
| `kedge_db_kdf_id(bytes) → id` | The id of a file's KDF parameters, salt included, that its transformed key is cached under; reads only the header |
| `kedge_db_transformed_key(handle) → id, key` | The transformed key for the current KDF parameters, to refresh the cache after an open, save or reload |
| `kedge_db_create(key, options) → handle` | New database with KeePass defaults (KDBX 4, AES-256, Argon2d) |
| `kedge_db_snapshot(handle) → JSON` | Full non-secret view of groups and entries |
| `kedge_db_get_field(handle, entry, version, field) → bytes` | One field value of the entry or of a history version, fetched when the user reveals, copies or fills a protected one |
| `kedge_db_get_attachment(handle, entry, version, name) → bytes` | One attachment's contents, for Save As and preview; zeroed on free like a field |
| `kedge_db_history(handle, entry) → JSON` | An entry's history versions, without protected values, like the snapshot |
| `kedge_db_apply(handle, command JSON) → result JSON` | One mutation (`addEntry`, `updateEntry`, `deleteEntry`, `moveEntry`, `addGroup`, `renameGroup`, `moveGroup`, `deleteGroup`, `restoreEntry`); a failed command changes nothing. A delete with `permanently` deletes for good; without it, one that can't go to the recycle bin changes nothing |
| `kedge_db_save(handle) → bytes` | Serialize (encrypts with a fresh master seed, as KeePass does) |
| `kedge_db_merge(handle, bytes)` | KeePassLib *Synchronize* of another version into this one, opened with this database's key |
| `kedge_db_reload(handle, bytes)` | Replace the database with another version of it, opened with this database's key (live reload with no unsaved changes) |
| `kedge_db_close(handle)` | Release the handle and its key material |
| `kedge_buffer_free(buffer)` | Zero and free any buffer the engine returned |

Conventions:
- Every function returns an `int32_t` status (`KEDGE_OK`, `KEDGE_E_KEY`, `KEDGE_E_FORMAT`, …). On failure, an engine-allocated UTF-8 JSON error `{code, message}` is returned in an out buffer.
- **The engine allocates all output buffers, and `kedge_buffer_free` frees them.** The free zeroes the memory first, so it is safe for secrets.
- Handles are opaque. Inside the engine they are `GCHandle`s. Each handle serializes its own calls with a lock because KeePassLib is not thread-safe. Swift calls the engine from an `actor`, never from the main thread, because the KDF can take a second or more when its parameters are tuned up.
- Structured data is JSON with source-generated `System.Text.Json` on the .NET side (AOT-safe, no reflection) and `Codable` on the Swift side. A database with thousands of entries comes to a few MB, which takes milliseconds to parse.

### 3.2 Secrets never sit in the snapshot

The snapshot carries every non-protected field. **Protected strings are left out.** These are the password (always, also in a database whose memory protection for passwords is off), plus any field marked protected, which in KeePass includes custom fields the user marked "protect in memory". The snapshot only records that such a field exists. Swift fetches the value with `kedge_db_get_field` when the user reveals or copies it, or when AutoFill fills it. Inside the engine, values stay in KeePassLib's in-memory protection (`ProtectedString`/`ProtectedBinary`), and every buffer the engine hands out is zeroed when it is freed. Attachment contents also stay out of the snapshot.

This limits *where* secrets sit and for how long. It is not end-to-end zeroing. Once a value is shown or edited in the UI, it lives in Swift `String`s and SwiftUI state, which can't be wiped. `SecureBytes` keeps the hops in between short.

## 4. Keys, unlock, and quick unlock

### 4.1 Composite key as raw bytes
`kedge_db_open` takes a `kedge_key`: password bytes (UTF-8) and/or **key-file bytes**. It never takes a path. KeePassLib's key-file format detection (XML v1/v2, 32-byte binary, 64-char hex, otherwise SHA-256 of the file) is reused through a small patch that gives `KcpKeyFile` a byte-array constructor. Windows-only key providers (`KcpUserAccount`/DPAPI) are not supported. The KDBX file doesn't record that it needs one, so such a database currently fails like a wrong key.

### 4.2 Quick unlock (M4)
KeePass unlocks like this:

```
composite   = SHA-256(H(password) ‖ H(keyfile) ‖ …)        cheap
transformed = KDF(composite, kdf-params incl. salt)          slow by design
file keys   = f(master seed in header, transformed)          cheap; master seed is new on every save
```

**How it works.** Kedge caches `transformed` in a Data Protection Keychain item, keyed by the SHA-256 of the KDF parameters (salt included), which the engine reads from the file's header without a key (`kedge_db_kdf_id`). Its secret data is protected with `.biometryCurrentSet` and `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, in a keychain access group the AutoFill extension shares, so that from M5 on the extension can open without running Argon2 (no KDF stall or Argon2 memory spike). A macOS app group is not a keychain access group by itself: both targets have a `keychain-access-groups` entitlement with the same name. Kedge never stores the master password or composite key. (`apple/Shared/QuickUnlockStore.swift`, `apple/Kedge/Model/QuickUnlock.swift`.)

Kedge enforces the expiry. The key's lease, when it was kept, its expiry and the boot it was stored in (`kern.bootsessionuuid`, which does not shift on clock adjustments), is in a second keychain item without Touch ID, in the same access group, not in the biometry-protected item or `UserDefaults`: Kedge reads it without a prompt, and only Kedge's access group can write it. (macOS 27 asks for Touch ID even to read the attributes of a biometry-protected item, so the lease can't sit there.) A lease that is missing, has expired, is from another boot, or is from later than now (the clock set back) is deleted with its key when it is read, without asking. The lease is read with an `LAContext` that doesn't allow interaction, so it fails rather than prompts. Verified in a team-signed, sandboxed build (`KeychainQuickUnlockStoreTests`, which `make app-test` and CI skip): the lease item reads that way, and `kern.bootsessionuuid` is readable in the App Sandbox.
- **Off by default.** Settings offers Touch ID unlock for 1 or 8 hours, 1 day or 1 week, counted from when the master key was last entered (or chosen, for a new database), not from the last save.
- **What ends it:** the time, a restart, changed fingerprints (`.biometryCurrentSet`), Lock All (⌘L), which is the user's own choice, and a change of the setting. These last two also stop open databases from keeping keys (e.g. after a save still running) until their master key is entered again. Locking on sleep, screen lock or when Kedge isn't used keeps it: that is what it is for.

**The catch — and keeping it simple.** Upstream KeePassLib **re-randomizes the KDF salt on every save** (`kdf.Randomize(...)` in `KdbxFile.Write.cs`), so a cached `transformed` key is bound to one salt and cannot encrypt a new save with a fresh salt or open a version saved elsewhere:
- **Quick-unlocked sessions are read-only** (`kedge_db_open_transformed`). They can browse, copy, AutoFill and serve SSH keys, with zero unsaved changes in memory. Any editing action asks for the master key *before* opening the editor or applying a mutation; the session then continues as a normal read/write session, opened from the stored file with that key.
- After *Kedge* saves (always from a full session, which holds `PwDatabase.MasterKey`), it caches the new `transformed` key (`kedge_db_transformed_key`) and removes the old one, so the next quick unlock stays instant. A full session that loads a version saved by another app does the same.
- If a version saved elsewhere arrives while a quick-unlocked session is open, live reload simply locks it and asks for the master key — nothing is unsaved, so there is no recovery flow to build.

**The KeePassLib hook.** One patch ([upstream.md](upstream.md)): `CompositeKey` remembers the last transformed key with the KDF parameters it belongs to, and can be made from a transformed key alone. Such a key throws for any other parameters instead of deriving a key from no user keys, so it can't encrypt a save.

## 5. Storage, sync, and merge

### 5.1 One write path for every backend
```swift
protocol DatabaseSource {           // local file, app-group cache, cloud APIs (M7)
    func read() async throws -> (bytes: Data, version: VersionToken)
    func write(_ bytes: Data, ifMatch: VersionToken) async throws -> VersionToken   // throws .conflict
}
```
Saving works the same way for all of them:
1. `bytes = engine.save()`
2. `source.write(bytes, ifMatch: baseVersion)`
3. On `.conflict`: `remote = source.read()`, then `engine.merge(remote)` (KeePassLib Synchronize), then go back to step 1. Cap the number of retries.

- **Local file.** The version token is the SHA-256 of the bytes we last read or wrote. The check and the write happen inside one `NSFileCoordinator` coordinated write (`.forMerging`), so another coordinated writer cannot slip in between. The write itself is an atomic replace. An `NSFilePresenter` reports changes while the database is unlocked, and the app checks again when it becomes active (for volumes where the presenter misses writes by other apps), so there is no polling. With no unsaved changes, a new version replaces the session's (`kedge_db_reload`, with the session's key), as KeePassXC reloads: the file is the truth, and nothing is written, so two clients that reload don't write back and forth. If another app overwrote the file without merging, Kedge shows what it wrote, as it would after unlocking. Edits wait while a version is loaded. With unsaved changes, the save that is due merges instead. While an entry editor is open, the check waits until it closes. A version that can't be merged (another key, another database) locks the window when that loses nothing, and the lock screen says why.
- **Cloud APIs (M7 — OneDrive via Graph, later Google Drive / Dropbox).** Talks to cloud storage directly without desktop sync clients. For OneDrive, the version token is the Graph `eTag`, writes use `If-Match`, HTTP 412 is the conflict signal, and downloads use the item's content endpoint. A copy is cached in the app group container so the AutoFill extension and offline use work without the network.

### 5.2 Merge
Merging is **KeePassLib's** `PwDatabase.MergeIn(source, PwMergeMethod.Synchronize)` and nothing else. We do not write our own merge, so the result is exactly what Windows KeePass's *File → Synchronize* produces. It includes UUID-based matching, last-modification-wins with history merge, deleted-objects propagation, and moves via `LocationChanged`.

Guards around it:
- **Same database only.** The engine refuses to merge a file whose root group differs (`KEDGE_E_DIFFERENT_DATABASE`), for example a different vault saved at the same path with the same key. Saving pauses and the user decides.
- **File moved or gone.** A moved or renamed file is followed through its bookmark, without asking, the way macOS documents behave. A file that was deleted, or moved to the Trash, counts as gone. Kedge never recreates it, because that could resurrect a deleted vault or fork a moved one. Saving stops, and Save a Copy is offered. Only *New Database* creates files.
- **Different master key**, for example a password changed on Windows: the other version can't be opened with our key, so it is never merged. Saving stops, and the banner offers **Save a Copy…**, which writes everything, unsaved changes included, to a new file, or **Discard Changes…**. After that the user unlocks with the new password. A copy can be merged in KeePass or KeePassXC (*File → Synchronize*), which asks for both keys. **This is deliberate scope, not a gap.** Merging across a key change needs a key-verification and key-adoption flow, with timestamp ambiguities and extra UI, for a rare case that the established clients already handle. We keep Kedge simple.
- **Unsaved changes are never dropped silently.** A window can't close while its changes aren't saved, which is brief during an autosave. After a failed save it stays open until the user retries, or saves a copy and discards, or discards the changes explicitly.

## 6. Engine build

- **KeePassLib** is compiled from `engine/upstream/KeePassLib` by an SDK-style project. We don't use upstream's .csproj. The project sets `IsAotCompatible` and runs trimming and AOT analyzers, and it **excludes** UI-only files instead of patching them where possible: translation and WinForms customization, `GfxUtil`, and `MessageService` and `MonoWorkarounds`, which get headless stand-ins. Files that compile but are never used headless stay in, for example the clipboard helpers and `KcpUserAccount`. Those are trimmed away by Native AOT. Patches go to upstream files only when excluding a file isn't enough. [upstream.md](upstream.md) lists them.
- **Kedge.Engine** is a library published with Native AOT (`NativeLib=Shared`) for `osx-arm64`. Exports use `[UnmanagedCallersOnly(EntryPoint = "kedge_…")]`. The dylib's install name is `@rpath/libKedgeEngine.dylib`.
- Runtime settings, with energy and memory in mind:
  - workstation GC, **non-concurrent**, so there is no background GC thread
  - `InvariantGlobalization`, so ICU isn't loaded
  - `UseSystemResourceKeys`
  - no `System.Net`
  - no GC heap hard limit: the M2 peak is the native Argon2 buffer, which such a limit doesn't cover, and on the parsed database it would only make large databases fail to open ([milestones.md](milestones.md), M2)
- **Argon2** runs through the reference **libargon2** (portable C, vendored in `engine/native/argon2`), statically linked into every Native AOT build by `engine/native/Argon2.targets`. JIT runs, such as `make engine-test`, normally use KeePassLib's managed Argon2. That managed code is the oracle the native path is tested against under AOT (`Argon2Tests`).
- Native AOT cannot cross-compile from Linux or Windows to macOS. The macOS dylib is built on macOS, locally or in CI. Engine tests and a `linux-x64` AOT smoke build run anywhere.

## 7. Testing: KeePassLib as the oracle

- **Fixtures.** `engine/tests/fixtures/` holds databases created by **Windows KeePass** (2.x, KDBX 3.1 and 4.x, AES-KDF/Argon2d/Argon2id, AES/ChaCha20, key files, attachments, custom icons, history, recycle bin, custom data). Each one comes with a manifest of its key and the content as KeePass itself exports it. Which of these exist so far is listed in `engine/tests/fixtures/README.md`. Generated fixtures cover the parameter matrix.
- **Format version.** KeePass 2.62 always writes KDBX 4.x: 4.0, or 4.1 when 4.1 features are present. It upgrades 3.1 files when it saves them, and Kedge does the same, because the same code runs. "No data loss" therefore means the *content* survives, not the version number.
- **Round-trip.** Open the fixture, then save, then open again. The inner XML of the original and the re-saved copy must be identical, after normalizing only the fields KeePass itself regenerates on save. Windows fixtures are compared with KeePass's own XML export instead, so that data lost when reading shows too. The engine tests call the managed API. The C ABI path is covered by the Swift `KedgeCore` tests, which run against the AOT library.
- **Merge.** Two diverging edits are made from the same base, one through the engine ABI and one through plain KeePassLib (playing Windows KeePass). The engine merge must equal a plain KeePassLib `MergeIn` of the same inputs.
- The tests use **TUnit**, which is source-generated and runs under **Native AOT**. CI runs the oracle suite JIT-compiled *and* as an AOT binary on Linux, and as an AOT binary on macOS, so trimming or AOT problems in KeePassLib show up as failing tests rather than in production.
- **ABI tests** run against the AOT-compiled library, through the Swift `KedgeCore` tests on macOS and Linux.
- **Second oracle: KeePassXC.** `KeePassXcInteropTests` check that KeePassXC reads what the engine writes (several KDFs, key files, unicode, protected and custom fields), and that the engine reads, edits and saves a database KeePassXC created. They run when `KEDGE_KEEPASSXC_CLI` points to the binary, which CI's Linux job installs, and are reported as skipped otherwise.
- **App tests** (`apple/KedgeTests`) drive `DatabaseDocument`'s save, merge and lock state machine against the real engine and an in-memory `DatabaseSource`. They cover conflicts, missing or replaced files, failed writes and locking mid-edit. View logic that decides something (which entries a search shows and in which section, what an edit sends to the engine) lives in plain types (`BrowserLogic`, `EditorForm`, `RevealedValues`, and `DatabaseDocument`'s menu and quit rules) and is tested there, not through the UI.
- **UI tests** (`apple/KedgeUITests`, XCUITest) run the real app end to end: the Open panel, unlock, search, add/edit/delete (and cancelling the editor), a concurrent change merged on save, a deleted file. They check the resulting file with the engine. Only the unlock test goes through the Open panel and the password field; the others start in the unlocked browser through Debug-only launch hooks (`UITestHooks`). They take over the Mac's mouse and keyboard; CI runs them on a fresh GitHub-hosted macOS VM. They run the app ad-hoc signed and without the sandbox, so sandbox access (security-scoped bookmarks) is not covered by them.
- **Coverage** is reported in the CI job summary (engine, KedgeKit, app unit tests and UI tests), and locally by `make coverage`. It is informational: a reporting problem is a warning, never a failed job.

| Layer | Where | Runs |
|---|---|---|
| Engine and KeePassLib oracle | `engine/tests` (TUnit) | every CI run: Linux JIT and AOT, macOS AOT |
| KeePassXC interop | `engine/tests` (TUnit) | every CI run, Linux |
| C ABI and Swift wrapper | `apple/KedgeKit/Tests` (Swift Testing) | every CI run, Linux and macOS |
| App logic and save state machine | `apple/KedgeTests` (Swift Testing) | every CI run, macOS |
| End to end | `apple/KedgeUITests` (XCUITest) | every CI run, macOS |

## 8. App structure (Swift)

- **KedgeKit** is a SwiftPM package with no AppKit dependency, so it builds and tests on Linux too.
  - `KedgeEngineC`: the C module (header and module map).
  - `KedgeCore`: `Engine`/`DatabaseSession` (an actor around a handle), the `Codable` snapshot model, `DatabaseCommand`, `SecureBytes`, errors, and the `PasswordGenerator`.
- **Kedge.app** is SwiftUI (`NavigationSplitView`: groups, entries, detail) with AppKit where it's needed: `NSOpenPanel`, pasteboard, and `NSFilePresenter` (M3). Each open database gets its own window, and native window tabs replace KeePass's tab strip. A recent-databases list is kept with **security-scoped bookmarks**, because the sandbox requires it.
- **Autosave vs. explicit save.** macOS convention is autosave, while KeePass users expect ⌘S. The plan is for ⌘S to always work, and for autosave after each committed edit to be the default. That fits macOS, and our merge-on-write keeps it safe.
- **Sandbox and app group from day one.** The app group is `$(TeamID).app.kedge` (open: final identifiers).

## 9. Distribution

Kedge is GPL-2.0-or-later, like KeePassLib. The code must not depend on any particular distribution channel:
- The App Sandbox and the app group are always on.
- No updater or other channel-specific framework is linked into the app core. Anything channel-specific goes behind a build setting.
