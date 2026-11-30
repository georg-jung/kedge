# Kedge architecture

This document records the decisions and the reasons behind them. Anything marked **(open)** is undecided. Anything marked **(Mx)** is designed here but built in a later milestone.

## 1. Goals that shape the design

1. **Data safety comes before features.** A KDBX file written by Kedge must be one that Windows KeePass would have written from the same data. We get there by not reimplementing anything: KDBX, crypto, KDFs and merge all come from upstream KeePassLib.
2. **Concurrent edits are normal.** The same file is edited from Windows KeePass, and later through OneDrive. Every write is an optimistic write: if the file changed underneath us, we reload it, merge, and then write. We never overwrite blindly.
3. **Native and frugal.** Apple silicon only. No timers or polling unless something needs them. We react to file presenter callbacks, app activation, sleep and lock notifications instead.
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
- The AutoFill extension is short-lived and runs under tight memory limits. If the M2 spike shows that a cold start is too slow, we will add a resident helper that serves the extension over XPC **(open, decided by the M2 spike)**.

## 3. The .NET / Swift boundary

The rule: **.NET owns the bytes and the semantics of a KeePass database. Swift owns everything about the Mac.**

| Engine (.NET, KeePassLib) | App (Swift) |
|---|---|
| KDBX 3.1/4.x parse and serialize, ciphers, KDFs (AES-KDF, Argon2d/id) | UI (SwiftUI, AppKit where SwiftUI falls short) |
| Composite key processing (password, key file formats) | File access: sandbox, security-scoped bookmarks, `NSFileCoordinator`/`NSFilePresenter` |
| Mutation semantics: history backups, touch/modification times, recycle bin, deleted-objects list | Version tokens, conflict detection, the retry loop |
| `PwDatabase.MergeIn(…, Synchronize)` | Keychain, Touch ID, quick-unlock expiry policy |
| (later) KeePass search semantics, password generator profiles, OTP | AutoFill extension, OneDrive networking (Graph), clipboard, locking |

Why the line is here:
- Anything that affects what ends up in the file stays in KeePassLib. That includes when a history entry gets created and which timestamps get touched. If those rules moved to Swift we would drift from KeePass.
- The engine never sees a path or a URL. It takes **bytes in and bytes out**. That's why local files, the app group cache and OneDrive are all the same thing to the engine.

### 3.1 The C ABI

The header is [`engine/include/kedge_engine.h`](../engine/include/kedge_engine.h) and it is the source of truth. It is deliberately **coarse**: about ten functions, operating on whole documents.

| Function | Purpose |
|---|---|
| `kedge_abi_version` | Lets the Swift side refuse a mismatched dylib |
| `kedge_db_open(bytes, key) → handle` | Decrypt and parse. This is the slow call because it runs the KDF |
| `kedge_db_create(key, options) → handle` | New database with KeePass defaults (KDBX 4, AES-256, Argon2d) |
| `kedge_db_snapshot(handle) → JSON` | Full non-secret view of groups and entries |
| `kedge_db_get_secret(handle, entry, field) → bytes` | One protected value, fetched when the user reveals, copies or fills it |
| `kedge_db_apply(handle, commands JSON) → result JSON` | Batched mutations |
| `kedge_db_save(handle) → bytes` | Serialize (encrypts with a fresh master seed, as KeePass does) |
| `kedge_db_merge(handle, bytes, key) → report JSON` | KeePassLib *Synchronize* of another version into this one |
| `kedge_db_close(handle)` | Release the handle and its key material |
| `kedge_buffer_free(buffer)` | Zero and free any buffer the engine returned |

Conventions:
- Every function returns an `int32_t` status (`KEDGE_OK`, `KEDGE_E_KEY`, `KEDGE_E_FORMAT`, …). On failure, an engine-allocated UTF-8 JSON error `{code, message}` is returned in an out buffer.
- **The engine allocates all output buffers, and `kedge_buffer_free` frees them.** The free zeroes the memory first, so it is safe for secrets.
- Handles are opaque. Inside the engine they are `GCHandle`s. Each handle serializes its own calls with a lock because KeePassLib is not thread-safe. Swift calls the engine from an `actor`, never from the main thread, because opening can take 1–2 s of KDF.
- Structured data is JSON with source-generated `System.Text.Json` on the .NET side (AOT-safe, no reflection) and `Codable` on the Swift side. A database with thousands of entries comes to a few MB, which takes milliseconds to parse.

### 3.2 Secrets never sit in the snapshot

The snapshot carries every non-protected field. **Protected strings are left out.** These are the password, plus any field marked protected, which in KeePass includes custom fields the user marked "protect in memory". The snapshot only records that such a field exists. Swift fetches the value with `kedge_db_get_secret` when the user reveals or copies it, or when AutoFill fills it, and then zeroes its copy. Inside the engine, values stay in KeePassLib's in-memory protection (`ProtectedString`/`ProtectedBinary`). Attachments also stay out of the snapshot and are fetched on demand.

## 4. Keys, unlock, and quick unlock

### 4.1 Composite key as raw bytes
`kedge_db_open` takes a `kedge_key`: password bytes (UTF-8) and/or **key-file bytes**. It never takes a path. KeePassLib's key-file format detection (XML v1/v2, 32-byte binary, 64-char hex, otherwise SHA-256 of the file) is reused through a small patch that gives `KcpKeyFile` a byte-array constructor. Windows-only key providers (`KcpUserAccount`/DPAPI) are not supported. A database that needs one fails to open with a clear error.

### 4.2 Quick unlock (M4, design constraint now)
KeePass unlocks like this:

```
composite   = SHA-256(H(password) ‖ H(keyfile) ‖ …)        cheap
transformed = KDF(composite, kdf-params incl. salt)          slow (1–2 s by design)
file keys   = f(master seed in header, transformed)          cheap; master seed is new on every save
```

**Plan.** Cache `transformed` in a keychain item, keyed by a hash of the KDF parameters (salt included). Protect it with `.biometryCurrentSet` and `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, and share it through the keychain access group so the AutoFill extension can use it. Kedge enforces an expiry: a timeout, reboot (compare `kern.boottime`), or manual lock deletes the item.

**The catch.** Upstream KeePassLib **re-randomizes the KDF salt on every save**. You can see this at `kdf.Randomize(...)` in `KdbxFile.Write.cs`. So:
- After *Kedge* saves, we know the composite key, because KeePassLib holds it in `PwDatabase.MasterKey`. We recompute `transformed` once (1–2 s, in the background) and replace the cache entry.
- After *Windows KeePass* saves, the salt is new, the cache misses, and the next unlock is a full KDF.
- If a session was unlocked with only a cached `transformed` key, it cannot run the KDF with a new salt. Saving from such a session needs one of two things. One is a small, opt-in engine patch that keeps the existing KDF parameters on save. That is cryptographically fine because the master seed, which drives the file key, is still fresh on every save. The other is the composite key.

**Opt-in: storing the master key.** Caching the *composite* key, which is password-equivalent, survives salt changes and makes every unlock instant. It is a separate opt-in with its own wording, because it is equivalent to storing the master password.

**What this requires today.** The ABI treats key material as opaque blobs, and KeePassLib needs two small hooks: open with a precomputed transformed key, and optionally keep the KDF salt. These are listed as planned patches in [upstream.md](upstream.md).

## 5. Storage, sync, and merge

### 5.1 One write path for every backend
```swift
protocol DatabaseSource {           // local file, app-group cache, OneDrive (M6)
    func read() async throws -> (bytes: Data, version: VersionToken)
    func write(_ bytes: Data, ifMatch: VersionToken) async throws -> VersionToken   // throws .conflict
}
```
Saving works the same way for all of them:
1. `bytes = engine.save()`
2. `source.write(bytes, ifMatch: baseVersion)`
3. On `.conflict`: `remote = source.read()`, then `engine.merge(remote)` (KeePassLib Synchronize), then go back to step 1. Cap the number of retries.

- **Local file.** The version token is the SHA-256 of the bytes we last read or wrote. Comparing mtime/size is only a fast path. The check and the write happen inside one `NSFileCoordinator` coordinated write (`.forMerging`), so another coordinated writer cannot slip in between. The write itself is an atomic replace. An `NSFilePresenter` tells us about external changes, so there is no polling. With no local edits we reload; with local edits we merge.
- **OneDrive (M6).** The version token is the Graph `eTag`. Writes use `If-Match`, and HTTP 412 is the conflict signal. Downloads use the item's content endpoint. A copy is cached in the app group container so the AutoFill extension and offline use work without the network.

### 5.2 Merge
Merging is **KeePassLib's** `PwDatabase.MergeIn(source, PwMergeMethod.Synchronize)` and nothing else. We do not write our own merge, so the result is exactly what Windows KeePass's *File → Synchronize* produces. It includes UUID-based matching, last-modification-wins with history merge, deleted-objects propagation, and moves via `LocationChanged`.

When the other version was saved with a **different master key**, for example a password changed on Windows, the merge cannot open it with our key. The engine returns `KEDGE_E_KEY` and the UI asks for the new key.

## 6. Engine build

- **KeePassLib** is compiled from `engine/upstream/KeePassLib` by an SDK-style project. We don't use upstream's .csproj. The project sets `IsAotCompatible` and runs trimming and AOT analyzers, and it **excludes** UI-only and Windows-only files instead of patching them where possible: translation and WinForms customization, clipboard, DPAPI key provider, and so on. Patches go to upstream files only when excluding a file isn't enough.
- **Kedge.Engine** is a library published with Native AOT (`NativeLib=Shared`) for `osx-arm64`. Exports use `[UnmanagedCallersOnly(EntryPoint = "kedge_…")]`. The dylib's install name is `@rpath/libKedgeEngine.dylib`.
- Runtime settings, with energy and memory in mind:
  - workstation GC, **non-concurrent**, so there is no background GC thread
  - `InvariantGlobalization`, so ICU isn't loaded
  - `UseSystemResourceKeys`
  - no `System.Net`
  - a GC heap hard limit in the extension if the spike says we need one
- **Argon2** runs through native **libargon2**, statically linked into the dylib (M2). KeePassLib's managed Argon2 remains the reference implementation in tests.
- Native AOT cannot cross-compile from Linux or Windows to macOS. The macOS dylib is built on macOS, locally or in CI. Engine tests and a `linux-x64` AOT smoke build run anywhere.

## 7. Testing: KeePassLib as the oracle

- **Fixtures.** `engine/tests/fixtures/` holds databases created by **Windows KeePass** (2.x, KDBX 3.1 and 4.x, AES-KDF/Argon2d/Argon2id, AES/ChaCha20, key files, attachments, custom icons, history, recycle bin, custom data). Each one comes with a manifest of its key. Generated fixtures cover the parameter matrix.
- **Round-trip.** Open the fixture, then save, then open again. The inner XML of the original and the re-saved copy must be identical, after normalizing only the fields KeePass itself regenerates on save. The test runs through the C ABI path as well as directly.
- **Merge.** Two diverging edits are made from the same base, one through the engine ABI and one through plain KeePassLib (playing Windows KeePass). The engine merge must equal a plain KeePassLib `MergeIn` of the same inputs.
- **ABI tests** run against the AOT-compiled library: a `linux-x64` build in CI, and the Swift `KedgeCore` tests on macOS (also on Linux).

## 8. App structure (Swift)

- **KedgeKit** is a SwiftPM package with no AppKit dependency, so it builds and tests on Linux too.
  - `KedgeEngineC`: the C module (header and module map).
  - `KedgeCore`: `Engine`/`DatabaseSession` (an actor around a handle), the `Codable` snapshot model, `DatabaseCommand`, `SecureBytes`, and errors.
- **Kedge.app** is SwiftUI (`NavigationSplitView`: groups, entries, detail) with AppKit where it's needed: `NSOpenPanel`, pasteboard, `NSFilePresenter`. Each open database gets its own window, and native window tabs replace KeePass's tab strip. A recent-databases list is kept with **security-scoped bookmarks**, because the sandbox requires it.
- **Autosave vs. explicit save.** macOS convention is autosave, while KeePass users expect ⌘S. The plan is for ⌘S to always work, and for autosave after each committed edit to be the default. That fits macOS, and our merge-on-write keeps it safe.
- **Sandbox and app group from day one.** The app group is `$(TeamID).app.kedge` (open: final identifiers).

## 9. Distribution

Kedge is GPL-2.0-or-later, like KeePassLib. The code must not depend on any particular distribution channel:
- The App Sandbox and the app group are always on.
- No updater or other channel-specific framework is linked into the app core. Anything channel-specific goes behind a build setting.
