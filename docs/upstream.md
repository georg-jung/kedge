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
scripts/keepasslib-update.sh 2.63
```

The script:
1. Downloads `KeePass-2.63-Source.zip` and checks its SHA-256 against keepass.info's integrity page (you must confirm the hash).
2. Replaces `engine/upstream/` with the new pristine sources and commits `KeePassLib 2.63: pristine import`. This commit reverts our patches along with everything else.
3. Cherry-picks every `Upstream-Patch: KeePassLib` commit since the previous pristine import, in order. Patches that upstream has absorbed become empty and are dropped. Conflicts stop the script for manual resolution.
4. Run `dotnet test engine/Kedge.Engine.slnx`. The round-trip and merge suites are the gate.

`git log --grep='^Upstream-Patch: KeePassLib' -- engine/upstream` lists the current series.

## Patch series

Tracked in the commit log. This summary is kept current by hand:

| Patch | Why |
|---|---|
| *(M1)* populated with the first import | — |

### Planned (later milestones)
- **M2:** route `Argon2Kdf` through native libargon2 (statically linked), with a managed fallback.
- **M4:** open with a precomputed transformed key (quick unlock); optionally keep the KDF salt on save.

### Reference: Keepass2Android
Keepass2Android maintains a fork of KeePassLib for Android. We don't use it, but it maps the platform-specific areas well: System.Drawing (custom icons), DPAPI (`KcpUserAccount`), `IOConnection`, WinForms/native workarounds, and Argon2 through native code.
