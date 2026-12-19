# Upstream KeePassLib: source drops and patches

Kedge compiles **upstream KeePassLib**, taken from the official KeePass source package at <https://keepass.info>. It does not use a fork. Our changes are a short series of small commits on top of each pristine drop, so that a new KeePass release is pulled in by replaying the series. That replay is effectively a rebase.

## Layout

```
engine/upstream/KeePassLib/   upstream's KeePassLib/ directory, verbatim, plus our patch commits
engine/upstream/License.txt   upstream's Docs/License.txt
engine/upstream/VERSION       e.g. "2.62", plus the SHA-256 of the source zip
engine/src/KeePassLib/        OUR SDK-style csproj that compiles ../../upstream/KeePassLib
```

Upstream's own `.csproj` files are left in the tree untouched and are not used. Our project decides what gets compiled, so most portability work is **excluding files** in our csproj (WinForms translation, clipboard, DPAPI). Editing upstream files is the exception.

## Commit conventions

| Commit | Subject | Touches |
|---|---|---|
| Source drop | `KeePassLib 2.62: pristine import` | only `engine/upstream/` |
| Patch | `KeePassLib patch: <what>` with trailer `Upstream-Patch: KeePassLib` | only `engine/upstream/KeePassLib/` |

Rules for patches:
- **One concern per commit**, with the smallest possible diff. Keep upstream's formatting: tabs, CRLF where upstream has it, brace style.
- Prefer additive changes, such as a new constructor or a `virtual`, over rewrites. Mark changed regions with `// KEDGE:` so a conflicting replay is easy to read.
- Never mix patches with Kedge code in one commit.
- PRs that contain patch commits are merged with **rebase or merge commit, not squash**, so the series survives.

## Pulling in a new KeePass release

```bash
scripts/keepasslib-update.sh 2.63 <SHA-256 of KeePass-2.63-Source.zip from keepass.info/integrity.html>
```

The script:
1. Downloads `KeePass-2.63-Source.zip` and checks it against the SHA-256 you pass, taken from keepass.info's integrity page.
2. Replaces `engine/upstream/` with the new pristine sources and commits `KeePassLib 2.63: pristine import`. This commit reverts our patches along with everything else.
3. Cherry-picks every `Upstream-Patch: KeePassLib` commit since the previous pristine import, in order. Patches that upstream has absorbed become empty and are dropped. Conflicts stop the script for manual resolution.
4. Run `make engine-test` and let CI run the suite under Native AOT as well. The round-trip and merge suites are the gate.

`git log --grep='^Upstream-Patch: KeePassLib' -- engine/upstream` lists the current series.

## Patch series

Tracked in the commit log. This summary is kept current by hand:

| Patch | Why |
|---|---|
| open and save databases from streams | `PwDatabase.Open(Stream, …)` / `Save(Stream, …)`; the engine works on bytes, never on paths |
| construct `KcpKeyFile` from key file bytes | key files arrive as sandboxed file contents |
| build without System.Windows.Forms | cursor entropy, `DoEvents`, X11 WM class (`#if !KEDGE`) |
| build without System.Drawing images | `PwCustomIcon`/`PwDatabase` image accessors; icons stay PNG bytes |
| disable ProtectedMemory (Windows DPAPI) | `ProtectedBinary` uses its ChaCha20 path, as upstream does on Unix |
| use FileInfo ACL extensions | `File.GetAccessControl` is .NET Framework only |
| set DtdProcessing directly in XmlUtilEx | the reflection fallback breaks under trimming and would reject DOCTYPEs |
| AOT-safe platform detection in NativeLib | `RuntimeInformation` instead of spawning `uname` (slow, sandbox-hostile) |
| read and write XML key files without XmlSerializer | `XmlSerializer` is not AOT-compatible; implementation lives in `engine/src/KeePassLib/Compat/KfxFileXml.cs` |
| use Kedge's statically linked libargon2 | `Argon2Kdf` calls the libargon2 linked into Kedge's AOT builds instead of looking for a shared library; managed fallback as upstream. Import in `engine/src/KeePassLib/Compat/NativeArgon2.cs` |
| open with a precomputed transformed key | `CompositeKey` remembers the last transformed key with its KDF parameters and can be made from one alone, for read-only quick unlock; such a key throws for other parameters, so it can't save (docs/architecture.md §4.2) |

libargon2 itself is not part of KeePassLib. It is vendored unmodified in `engine/native/argon2/` (version and source in `VERSION`) and used under CC0 1.0.

Outside upstream, `engine/src/KeePassLib/KeePassLib.csproj` excludes `Translation/*`, `Utility/GfxUtil.cs`, `Utility/MessageService.cs` and `Utility/MonoWorkarounds.cs`. Headless stand-ins for the last two live in `engine/src/KeePassLib/Compat/`.

### Reference: Keepass2Android
Keepass2Android maintains a fork of KeePassLib for Android. We don't use it, but it maps the platform-specific areas well: System.Drawing (custom icons), DPAPI (`KcpUserAccount`), `IOConnection`, WinForms/native workarounds, and Argon2 through native code.
