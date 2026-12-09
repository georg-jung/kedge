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
A commit labelled as a patch (subject or trailer) must touch
engine/upstream/KeePassLib/. Merge commits are skipped. Exits 1 on a violation.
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


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout


def problems(sha, cwd=None):
    """The rules the commit breaks, as messages (empty if none)."""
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
    return found


def check(revision_range, cwd=None):
    """(sha, subject, problems) of every commit in the range that breaks a rule."""
    shas = git("rev-list", "--no-merges", "--reverse", revision_range, cwd=cwd).split()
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
        # A merge commit is skipped, even though it brings in both sides.
        run("checkout", "-q", "-b", "side")
        commit("Kedge change on a side branch", {"engine/src/Kedge.Engine/Model.cs": "1"})
        run("checkout", "-q", "main")
        commit("KeePassLib patch: on main" + trailer, {lib: "4"})
        run("merge", "-q", "--no-ff", "-m", "Merge side", "side")
        ok["after a merge"] = run("rev-parse", "HEAD").strip()

        bad = {
            "mixed patch": commit("KeePassLib patch: mixed" + trailer,
                                  {lib: "5", "engine/src/Kedge.Engine/Session.cs": "2"}),
            "mixed pristine import": commit("KeePassLib 2.64: pristine import",
                                            {lib: "6", "engine/src/KeePassLib/KeePassLib.csproj": "1"}),
            "no prefix": commit("Fix a KeePassLib bug" + trailer, {lib: "7"}),
            "no trailer": commit("KeePassLib patch: no trailer\n\nUpstream-Patch mentioned in the body only.", {lib: "8"}),
            "wrong trailer value": commit("KeePassLib patch: wrong value\n\nUpstream-Patch: KeePass", {lib: "9"}),
            "patch outside KeePassLib/": commit("KeePassLib patch: version" + trailer, {"engine/upstream/VERSION": "x"}),
            "labelled patch without upstream change": commit("KeePassLib patch: nothing" + trailer,
                                                             {"engine/src/Kedge.Engine/Exports.cs": "1"}),
            "moved out of upstream": None,
        }
        os.makedirs(os.path.join(repo, "engine/src/KeePassLib/Compat"), exist_ok=True)
        run("mv", KEEPASSLIB + "Keys/KcpKeyFile.cs", "engine/src/KeePassLib/Compat/KcpKeyFile.cs")
        run("commit", "-q", "-m", "KeePassLib patch: move a file" + trailer)
        bad["moved out of upstream"] = run("rev-parse", "HEAD").strip()

        failures = []
        for name, sha in ok.items():
            if problems(sha, repo):
                failures.append(f"valid commit '{name}' was rejected: {problems(sha, repo)}")
        for name, sha in bad.items():
            if not problems(sha, repo):
                failures.append(f"invalid commit '{name}' was accepted")
        root = run("rev-list", "--max-parents=0", "HEAD").strip()
        shas, found = check(f"{root}..{good_head}", repo)
        if found or len(shas) != len([k for k in ok if k != "after a merge"]) - 1:
            failures.append(f"the valid range didn't pass: {found}")
        merge_range = f"{good_head}..{ok['after a merge']}"
        shas, found = check(merge_range, repo)
        if found or len(shas) != 2:
            failures.append(f"the range with a merge didn't pass, or the merge wasn't skipped: {shas} {found}")
        shas, found = check(f"{ok['after a merge']}..HEAD", repo)
        if [sha for sha, _, _ in found] != list(bad.values()):
            failures.append("the invalid range didn't report exactly the invalid commits")

    for f in failures:
        print(f"self-test: {f}", file=sys.stderr)
    if failures:
        return 1
    print(f"self-test: {len(ok)} valid and {len(bad)} invalid commits classified correctly.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
