#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Checks the commit rules for engine/upstream/ (AGENTS.md rule 5, docs/upstream.md).

    scripts/check-upstream-commits.py <base>..<head>   check every commit in the range
    scripts/check-upstream-commits.py --self-test      check the checker in a scratch repository

Beyond docs/upstream.md: the trailer must match the line keepasslib-update.sh
greps for, and a merge may not change engine/upstream/ beyond what merging its
parents gives (a conflict resolution there is lost on replay).
"""
import os
import re
import subprocess
import sys
import tempfile

UPSTREAM = "engine/upstream/"
KEEPASSLIB = "engine/upstream/KeePassLib/"
PRISTINE = re.compile(r"^KeePassLib [0-9]+(\.[0-9]+)+: pristine import$")
PATCH_PREFIX = "KeePassLib patch: "
TRAILER_KEY = "Upstream-Patch"
TRAILER_VALUE = "KeePassLib"
# What scripts/keepasslib-update.sh greps for to find the patches it replays.
REPLAY_GREP = "^Upstream-Patch: KeePassLib"


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, stdout=subprocess.PIPE, text=True, check=True).stdout


def problems(sha, cwd=None):
    """The rules the commit breaks, as messages (empty if none)."""
    parents = len(git("rev-list", "--no-walk", "--parents", sha, cwd=cwd).split()) - 1
    if parents > 1:
        # --remerge-diff (git 2.36+) diffs the recorded merge against an automatic
        # merge of its parents: empty for a clean merge, the resolution otherwise.
        paths = git("show", "--remerge-diff", "--format=", "--no-renames", "--name-only", "-z", sha, cwd=cwd)
        upstream = sorted({p for p in paths.split("\0") if p.startswith(UPSTREAM)})
        if upstream:
            return [f"the merge changes {', '.join(upstream)} beyond merging its parents (e.g. a conflict resolution);"
                    " keepasslib-update.sh replays only patch commits, so make that change a KeePassLib patch commit"]
        return []
    subject = git("log", "-1", "--format=%s", sha, cwd=cwd).strip()
    trailers = git("log", "-1", f"--format=%(trailers:key={TRAILER_KEY},valueonly,separator=%x00)", sha, cwd=cwd)
    has_trailer = TRAILER_VALUE in [t.strip() for t in trailers.split("\0")]
    paths = git("diff-tree", "--root", "--no-commit-id", "--no-renames", "--name-only", "-r", "-z", sha, cwd=cwd)
    paths = [p for p in paths.split("\0") if p]
    upstream = [p for p in paths if p.startswith(UPSTREAM)]
    if not upstream:
        return []

    found = []
    other = [p for p in paths if not p.startswith(UPSTREAM)]
    if other:
        found.append(f"mixes {UPSTREAM} with Kedge code ({', '.join(other)})")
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
        found.append(f'a patch needs the trailer "{TRAILER_KEY}: {TRAILER_VALUE}" in its last paragraph')
    elif not git("log", "--no-walk", "--format=%H", f"--grep={REPLAY_GREP}", sha, cwd=cwd).strip():
        found.append(f'the trailer must read exactly "{TRAILER_KEY}: {TRAILER_VALUE}": keepasslib-update.sh'
                     f" selects the patches it replays with --grep='{REPLAY_GREP}'")
    return found


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    if len(argv) != 1 or argv[0].startswith("-"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    shas = git("rev-list", "--reverse", argv[0]).split()
    bad = 0
    for sha in shas:
        found = problems(sha)
        if found:
            bad += 1
            print(git("log", "-1", "--format=%h %s", sha).strip(), file=sys.stderr)
            for p in found:
                print(f"  - {p}", file=sys.stderr)
    if bad:
        print(f"\n{bad} of {len(shas)} commits break the KeePassLib commit rules (AGENTS.md rule 5, docs/upstream.md).",
              file=sys.stderr)
        return 1
    print(f"{len(shas)} commits checked: the KeePassLib commit rules hold.")
    return 0


# ---------------------------------------------------------------- self-test

def self_test():
    # Run from a hook, GIT_DIR and the like would point git at the outer repository.
    for key in [k for k in os.environ if k.startswith("GIT_")]:
        del os.environ[key]
    with tempfile.TemporaryDirectory() as repo:
        config = ["-c", "user.name=Self Test", "-c", "user.email=self-test@example.invalid", "-c", "commit.gpgsign=false"]

        def run(*args):
            return git(*config, *args, cwd=repo)

        def commit(message, files):
            for path, content in files.items():
                os.makedirs(os.path.join(repo, os.path.dirname(path)), exist_ok=True)
                with open(os.path.join(repo, path), "w") as f:
                    f.write(content)
                run("add", path)
            run("commit", "-q", "-m", message)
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
            "newer pristine import": commit("KeePassLib 2.63.1: pristine import", {lib: "3", "engine/upstream/VERSION": "2.63.1"}),
        }
        # A clean merge passes, though it brings in Kedge code and patches from both sides.
        run("checkout", "-q", "-b", "side")
        commit("Kedge change on a side branch", {"engine/src/Kedge.Engine/Model.cs": "1"})
        commit("KeePassLib patch: on a side branch" + trailer, {KEEPASSLIB + "Native/NativeLib.cs": "1"})
        run("checkout", "-q", "main")
        commit("KeePassLib patch: on main" + trailer, {lib: "4"})
        run("merge", "-q", "--no-ff", "-m", "Merge side", "side")
        ok["clean merge"] = run("rev-parse", "HEAD").strip()

        # Each invalid commit, with a part of the problem it must be rejected for.
        mixes, subject = "mixes engine/upstream/", "its subject is neither"
        bad = {
            "mixed patch": (commit("KeePassLib patch: mixed" + trailer,
                                   {lib: "5", "engine/src/Kedge.Engine/Session.cs": "2"}), mixes),
            "pristine import without a version": (commit("KeePassLib .: pristine import", {lib: "6a"}), subject),
            "no prefix": (commit("KeePassLib: patch the key file reader" + trailer, {lib: "7"}), subject),
            # The exact line, but not in the trailer block (the last paragraph).
            "trailer line in the body": (commit("KeePassLib patch: no trailer\n\nUpstream-Patch: KeePassLib\n\nMore text.",
                                                {lib: "8"}), "needs the trailer"),
            # git parses trailers leniently (key case, spacing); keepasslib-update.sh's grep doesn't.
            "trailer key in lower case": (commit("KeePassLib patch: lower case\n\nupstream-patch: KeePassLib",
                                                 {lib: "10"}), "must read exactly"),
            "patch outside KeePassLib/": (commit("KeePassLib patch: version" + trailer, {"engine/upstream/VERSION": "x"}),
                                          "touches only engine/upstream/KeePassLib/"),
        }
        # Two valid patches that conflict, and a merge whose resolution is a third
        # version of the file: replaying the patches can't reproduce it.
        conflict = KEEPASSLIB + "Conflict.cs"
        commit("KeePassLib patch: a base for a conflict" + trailer, {conflict: "base\n"})
        run("checkout", "-q", "-b", "one")
        commit("KeePassLib patch: one side" + trailer, {conflict: "one\n"})
        run("checkout", "-q", "main")
        commit("KeePassLib patch: the other side" + trailer, {conflict: "two\n"})
        subprocess.run(["git", *config, "merge", "-q", "one"], cwd=repo, capture_output=True)  # fails: a conflict
        commit("Merge one", {conflict: "three\n"})
        bad["conflict resolved in a merge"] = (run("rev-parse", "HEAD").strip(), "beyond merging its parents")

        failures = []
        for name, sha in ok.items():
            if problems(sha, repo):
                failures.append(f"valid commit '{name}' was rejected: {problems(sha, repo)}")
        for name, (sha, expected) in bad.items():
            found = problems(sha, repo)
            if not any(expected in p for p in found):
                failures.append(f"invalid commit '{name}' wasn't rejected for '{expected}': {found}")

    for f in failures:
        print(f"self-test: {f}", file=sys.stderr)
    if failures:
        return 1
    print(f"self-test: {len(ok)} valid and {len(bad)} invalid commits classified correctly.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
