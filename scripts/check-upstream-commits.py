#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Checks the commit rules for engine/upstream/ (AGENTS.md rule 5, docs/upstream.md).

    scripts/check-upstream-commits.py <base>..<head>   check every commit in the range
    scripts/check-upstream-commits.py --self-test      check the checker in a scratch repository

A commit that touches engine/upstream/ must touch nothing else, and be either
  - a source drop:  "KeePassLib <version>: pristine import", or
  - a patch:        "KeePassLib patch: <what>", touching only
                    engine/upstream/KeePassLib/, with the trailer
                    "Upstream-Patch: KeePassLib".
The trailer must be the line scripts/keepasslib-update.sh selects patches by,
so that every accepted patch is replayed. A commit labelled as a patch
(subject or trailer) must touch engine/upstream/KeePassLib/. A merge commit may
not change engine/upstream/ beyond what merging its parents gives (a conflict
resolution there is lost on replay: make it a patch commit). Exits 1 on a
violation.
"""
import os
import re
import subprocess
import sys
import tempfile

UPSTREAM = "engine/upstream/"
KEEPASSLIB = "engine/upstream/KeePassLib/"
PRISTINE = re.compile(r"^KeePassLib [0-9.]+: pristine import$")
PATCH_PREFIX = "KeePassLib patch: "
TRAILER_KEY = "Upstream-Patch"
TRAILER_VALUE = "KeePassLib"
# What scripts/keepasslib-update.sh greps for to find the patches it replays.
REPLAY_GREP = "^Upstream-Patch: KeePassLib"


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout


def merge_problems(sha, cwd=None):
    """A merge's own changes to engine/upstream/: what differs from merging its parents again."""
    # --remerge-diff (git 2.36+) diffs the recorded merge against an automatic
    # merge of its parents: empty for a clean merge, the resolution otherwise.
    paths = git("show", "--remerge-diff", "--format=", "--no-renames", "--name-only", "-z", sha, cwd=cwd)
    upstream = sorted({p for p in paths.split("\0") if p.startswith(UPSTREAM)})
    if upstream:
        return [f"the merge changes {', '.join(upstream)} beyond merging its parents (e.g. a conflict resolution);"
                " keepasslib-update.sh replays only patch commits, so make that change a KeePassLib patch commit"]
    return []


def problems(sha, cwd=None):
    """The rules the commit breaks, as messages (empty if none)."""
    if len(git("rev-list", "--no-walk", "--parents", sha, cwd=cwd).split()) > 2:
        return merge_problems(sha, cwd)
    subject = git("log", "-1", "--format=%s", sha, cwd=cwd).strip()
    trailers = git("log", "-1", f"--format=%(trailers:key={TRAILER_KEY},valueonly,separator=%x00)", sha, cwd=cwd)
    has_trailer = TRAILER_VALUE in [t.strip() for t in trailers.split("\0")]
    # --no-renames: a file moved into or out of upstream counts on both sides.
    paths = git("diff-tree", "--root", "--no-commit-id", "--no-renames", "--name-only", "-r", "-z", sha, cwd=cwd)
    paths = [p for p in paths.split("\0") if p]

    upstream = [p for p in paths if p.startswith(UPSTREAM)]
    labelled = subject.startswith(PATCH_PREFIX) or has_trailer
    if not upstream:
        if labelled:
            return [f"labelled as a KeePassLib patch but touches nothing in {KEEPASSLIB}"]
        return []

    found = []
    other = [p for p in paths if not p.startswith(UPSTREAM)]
    if other:
        found.append(f"mixes {UPSTREAM} with Kedge code ({', '.join(other[:5])}{', ...' if len(other) > 5 else ''});"
                     " KeePassLib commits touch only engine/upstream/")
    if PRISTINE.match(subject):
        return found
    if not subject.startswith(PATCH_PREFIX):
        found.append(f'touches {UPSTREAM} but its subject is neither "KeePassLib <version>: pristine import"'
                     f' nor "{PATCH_PREFIX}<what>"')
        return found
    outside = [p for p in upstream if not p.startswith(KEEPASSLIB)]
    if outside:
        found.append(f"a patch touches only {KEEPASSLIB}, not {', '.join(outside)}")
    if not has_trailer:
        found.append(f'a patch needs the trailer "{TRAILER_KEY}: {TRAILER_VALUE}"')
    elif not git("log", "--no-walk", "--format=%H", f"--grep={REPLAY_GREP}", sha, cwd=cwd).strip():
        found.append(f'the trailer must read exactly "{TRAILER_KEY}: {TRAILER_VALUE}": keepasslib-update.sh'
                     f" selects the patches it replays with --grep='{REPLAY_GREP}'")
    return found


def check(revision_range, cwd=None):
    """(sha, subject, problems) of every commit in the range that breaks a rule."""
    shas = git("rev-list", "--reverse", revision_range, cwd=cwd).split()
    bad = []
    for sha in shas:
        found = problems(sha, cwd)
        if found:
            bad.append((sha, git("log", "-1", "--format=%s", sha, cwd=cwd).strip(), found))
    return shas, bad


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    if len(argv) != 1 or argv[0].startswith("-"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    shas, bad = check(argv[0])
    for sha, subject, found in bad:
        print(f"{sha[:12]} {subject}", file=sys.stderr)
        for p in found:
            print(f"  - {p}", file=sys.stderr)
    if bad:
        print(f"\n{len(bad)} of {len(shas)} commits break the KeePassLib commit rules (AGENTS.md rule 5, docs/upstream.md).",
              file=sys.stderr)
        return 1
    print(f"{len(shas)} commit{'' if len(shas) == 1 else 's'} checked: the KeePassLib commit rules hold.")
    return 0


# ---------------------------------------------------------------- self-test

def self_test():
    with tempfile.TemporaryDirectory() as repo:
        def run(*args):
            return git("-c", "user.name=Self Test", "-c", "user.email=self-test@example.invalid",
                       "-c", "commit.gpgsign=false", *args, cwd=repo)

        def commit(message, files, remove=()):
            for path in remove:
                run("rm", "-q", path)
            for path, content in files.items():
                os.makedirs(os.path.join(repo, os.path.dirname(path)), exist_ok=True)
                with open(os.path.join(repo, path), "w") as f:
                    f.write(content)
                run("add", path)
            run("commit", "-q", "--allow-empty", "-m", message)
            return run("rev-parse", "HEAD").strip()

        run("init", "-q", "-b", "main")
        lib = KEEPASSLIB + "PwDatabase.cs"
        trailer = f"\n\n{TRAILER_KEY}: {TRAILER_VALUE}"
        ok = {
            "kedge code": commit("Add the engine", {"engine/src/Kedge.Engine/Session.cs": "1"}),
            "pristine import": commit("KeePassLib 2.62: pristine import",
                                      {lib: "1", "engine/upstream/VERSION": "2.62", "engine/upstream/License.txt": "GPL"}),
            "patch": commit("KeePassLib patch: open from streams\n\nWhy." + trailer, {lib: "2"}),
            "patch with more trailers": commit(
                "KeePassLib patch: another\n\nWhy.\n\nUpstream-Patch: KeePassLib\nCo-Authored-By: A <a@example.invalid>",
                {KEEPASSLIB + "Keys/KcpKeyFile.cs": "1"}),
            "docs mentioning patches": commit("Document the KeePassLib patch series", {"docs/upstream.md": "1"}),
            "newer pristine import": commit("KeePassLib 2.63.1: pristine import", {lib: "3", "engine/upstream/VERSION": "2.63.1"}),
        }
        good_head = run("rev-parse", "HEAD").strip()
        # A clean merge passes, though it brings in Kedge code and patches from both sides.
        run("checkout", "-q", "-b", "side")
        commit("Kedge change on a side branch", {"engine/src/Kedge.Engine/Model.cs": "1"})
        commit("KeePassLib patch: on a side branch" + trailer, {KEEPASSLIB + "Native/NativeLib.cs": "1"})
        run("checkout", "-q", "main")
        commit("KeePassLib patch: on main" + trailer, {lib: "4"})
        run("merge", "-q", "--no-ff", "-m", "Merge side", "side")
        ok["clean merge"] = run("rev-parse", "HEAD").strip()

        bad = {
            "mixed patch": commit("KeePassLib patch: mixed" + trailer,
                                  {lib: "5", "engine/src/Kedge.Engine/Session.cs": "2"}),
            "mixed pristine import": commit("KeePassLib 2.64: pristine import",
                                            {lib: "6", "engine/src/KeePassLib/KeePassLib.csproj": "1"}),
            "no prefix": commit("Fix a KeePassLib bug" + trailer, {lib: "7"}),
            "no trailer": commit("KeePassLib patch: no trailer\n\nUpstream-Patch mentioned in the body only.", {lib: "8"}),
            "wrong trailer value": commit("KeePassLib patch: wrong value\n\nUpstream-Patch: KeePass", {lib: "9"}),
            # git parses trailer keys case-insensitively; keepasslib-update.sh's grep doesn't.
            "trailer key in lower case": commit("KeePassLib patch: lower case\n\nupstream-patch: KeePassLib", {lib: "10"}),
            "patch outside KeePassLib/": commit("KeePassLib patch: version" + trailer, {"engine/upstream/VERSION": "x"}),
            "labelled patch without upstream change": commit("KeePassLib patch: nothing" + trailer,
                                                             {"engine/src/Kedge.Engine/Exports.cs": "1"}),
            "moved out of upstream": None,
        }
        os.makedirs(os.path.join(repo, "engine/src/KeePassLib/Compat"), exist_ok=True)
        run("mv", KEEPASSLIB + "Keys/KcpKeyFile.cs", "engine/src/KeePassLib/Compat/KcpKeyFile.cs")
        run("commit", "-q", "-m", "KeePassLib patch: move a file" + trailer)
        bad["moved out of upstream"] = run("rev-parse", "HEAD").strip()

        # Two valid patches that conflict, and a merge whose resolution is a third
        # version of the file: replaying the patches can't reproduce it.
        conflict = KEEPASSLIB + "Conflict.cs"
        commit("KeePassLib patch: a base for a conflict" + trailer, {conflict: "base\n"})
        run("checkout", "-q", "-b", "one")
        commit("KeePassLib patch: one side" + trailer, {conflict: "one\n"})
        run("checkout", "-q", "main")
        commit("KeePassLib patch: the other side" + trailer, {conflict: "two\n"})
        subprocess.run(["git", "merge", "-q", "one"], cwd=repo, capture_output=True)  # fails: a conflict
        commit("Merge one", {conflict: "three\n"})
        bad["conflict resolved in a merge"] = run("rev-parse", "HEAD").strip()

        failures = []
        for name, sha in ok.items():
            if problems(sha, repo):
                failures.append(f"valid commit '{name}' was rejected: {problems(sha, repo)}")
        for name, sha in bad.items():
            if not problems(sha, repo):
                failures.append(f"invalid commit '{name}' was accepted")
        root = run("rev-list", "--max-parents=0", "HEAD").strip()
        shas, found = check(f"{root}..{good_head}", repo)
        if found or len(shas) != 5:
            failures.append(f"the valid range didn't pass: {found}")
        shas, found = check(f"{good_head}..{ok['clean merge']}", repo)
        if found or len(shas) != 4:
            failures.append(f"the range with a clean merge didn't pass: {shas} {found}")
        shas, found = check(f"{ok['clean merge']}..HEAD", repo)
        if {sha for sha, _, _ in found} != set(bad.values()):
            failures.append("the invalid range didn't report exactly the invalid commits")

    for f in failures:
        print(f"self-test: {f}", file=sys.stderr)
    if failures:
        return 1
    print(f"self-test: {len(ok)} valid and {len(bad)} invalid commits classified correctly.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
