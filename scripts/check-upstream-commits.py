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
violation, 2 on a usage or git error.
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


class GitError(Exception):
    pass


def git(*args, cwd=None):
    # surrogateescape: a path that isn't UTF-8 must not crash the check.
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True,
                       encoding="utf-8", errors="surrogateescape")
    if r.returncode != 0:
        raise GitError(f"git {' '.join(args)} failed: {r.stderr.strip()}")
    return r.stdout


def merge_problems(sha, parents, cwd=None):
    """A merge's own changes to engine/upstream/: what differs from merging its parents again."""
    found = []
    if git("log", "--no-walk", "--format=%H", f"--grep={REPLAY_GREP}", sha, cwd=cwd).strip():
        found.append(f'a merge has the line "{TRAILER_KEY}: {TRAILER_VALUE}", so keepasslib-update.sh would try to'
                     " replay it; only patch commits carry it")
    if parents > 2:
        # git doesn't remerge-diff octopus merges: one that changes upstream can't be checked.
        changed = git("diff", "--no-renames", "--name-only", "-z", f"{sha}^1", sha, cwd=cwd)
        if any(p.startswith(UPSTREAM) for p in changed.split("\0")):
            found.append(f"an octopus merge that changes {UPSTREAM} can't be checked; merge one branch at a time")
        return found
    # --remerge-diff (git 2.36+) diffs the recorded merge against an automatic
    # merge of its parents: empty for a clean merge, the resolution otherwise.
    paths = git("show", "--remerge-diff", "--format=", "--no-renames", "--name-only", "-z", sha, cwd=cwd)
    upstream = sorted({p for p in paths.split("\0") if p.startswith(UPSTREAM)})
    if upstream:
        found.append(f"the merge changes {', '.join(upstream)} beyond merging its parents (e.g. a conflict resolution);"
                     " keepasslib-update.sh replays only patch commits, so make that change a KeePassLib patch commit")
    return found


def problems(sha, cwd=None):
    """The rules the commit breaks, as messages (empty if none)."""
    parents = len(git("rev-list", "--no-walk", "--parents", sha, cwd=cwd).split()) - 1
    if parents > 1:
        return merge_problems(sha, parents, cwd)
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
        found.append(f'a patch needs the trailer "{TRAILER_KEY}: {TRAILER_VALUE}" in its last paragraph')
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
        try:
            return self_test()
        except GitError as e:
            print(f"self-test: {e}", file=sys.stderr)
            return 2
    if len(argv) != 1 or argv[0].startswith("-"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    try:
        shas, bad = check(argv[0])
    except GitError as e:
        print(e, file=sys.stderr)
        return 2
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
    # Only the scratch repository and git's defaults: no GIT_DIR inherited from
    # a hook, and no user or system config (hooks, templates, signing).
    for key in [k for k in os.environ if k.startswith("GIT_")]:
        del os.environ[key]
    os.environ.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    with tempfile.TemporaryDirectory() as repo:
        config = ["-c", "user.name=Self Test", "-c", "user.email=self-test@example.invalid",
                  "-c", "commit.gpgsign=false", "-c", f"core.hooksPath={os.devnull}"]

        def run(*args):
            return git(*config, *args, cwd=repo)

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

        def commit_bytes_path(message, path):
            with open(os.path.join(os.fsencode(repo), path), "w") as f:
                f.write("1")
            run("add", "-A")
            return commit(message, {})

        run("init", "-q", "-b", "main")
        run("config", "core.quotePath", "false")
        lib = KEEPASSLIB + "PwDatabase.cs"
        trailer = f"\n\n{TRAILER_KEY}: {TRAILER_VALUE}"
        # A root commit that breaks the rules, on a branch of its own.
        run("checkout", "-q", "--orphan", "orphan")
        root_bad = commit("Import everything", {lib: "0", "engine/src/Kedge.Engine/Session.cs": "0"})
        run("checkout", "-q", "--orphan", "main")
        run("rm", "-rfq", "--cached", ".")
        for path in (lib, "engine/src/Kedge.Engine/Session.cs"):
            os.remove(os.path.join(repo, path))
        ok = {
            "kedge code": commit("Add the engine", {"engine/src/Kedge.Engine/Session.cs": "1"}),
            "pristine import": commit("KeePassLib 2.62: pristine import",
                                      {lib: "1", "engine/upstream/VERSION": "2.62", "engine/upstream/License.txt": "GPL"}),
            "patch": commit("KeePassLib patch: open from streams\n\nWhy." + trailer, {lib: "2"}),
            "patch with more trailers": commit(
                "KeePassLib patch: another\n\nWhy.\n\nUpstream-Patch: KeePassLib\nCo-Authored-By: A <a@example.invalid>",
                {KEEPASSLIB + "Keys/KcpKeyFile.cs": "1"}),
            "docs mentioning patches": commit("Document the KeePassLib patch series", {"docs/upstream.md": "1"}),
            "path that isn't UTF-8": commit_bytes_path("Add a file with a Latin-1 name", b"docs/caf\xe9.md"),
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

        # Each invalid commit, with a part of the problem it must be rejected for.
        mixes, subject, trailer_missing = "mixes engine/upstream/", "its subject is neither", "needs the trailer"
        bad = {
            "mixed patch": (commit("KeePassLib patch: mixed" + trailer,
                                   {lib: "5", "engine/src/Kedge.Engine/Session.cs": "2"}), mixes),
            "mixed pristine import": (commit("KeePassLib 2.64: pristine import",
                                             {lib: "6", "engine/src/KeePassLib/KeePassLib.csproj": "1"}), mixes),
            "pristine import without a version": (commit("KeePassLib .: pristine import", {lib: "6a"}), subject),
            "no prefix": (commit("KeePassLib: patch the key file reader" + trailer, {lib: "7"}), subject),
            # The exact line, but not in the trailer block (the last paragraph).
            "trailer line in the body": (commit("KeePassLib patch: no trailer\n\nUpstream-Patch: KeePassLib\n\nMore text.",
                                                {lib: "8"}), trailer_missing),
            "wrong trailer value": (commit("KeePassLib patch: wrong value\n\nUpstream-Patch: KeePass", {lib: "9"}),
                                    trailer_missing),
            # git parses trailers leniently (key case, spacing); keepasslib-update.sh's grep doesn't.
            "trailer key in lower case": (commit("KeePassLib patch: lower case\n\nupstream-patch: KeePassLib",
                                                 {lib: "10"}), "must read exactly"),
            "trailer without a space": (commit("KeePassLib patch: no space\n\nUpstream-Patch:KeePassLib", {lib: "11"}),
                                        "must read exactly"),
            "patch outside KeePassLib/": (commit("KeePassLib patch: version" + trailer, {"engine/upstream/VERSION": "x"}),
                                          "touches only engine/upstream/KeePassLib/"),
            "labelled patch without upstream change": (commit("KeePassLib patch: nothing" + trailer,
                                                              {"engine/src/Kedge.Engine/Exports.cs": "1"}), "touches nothing"),
            "root commit": (root_bad, mixes),
        }
        # Kedge code taking a file out of upstream: with rename detection, it
        # would look like a Kedge-only change.
        os.makedirs(os.path.join(repo, "engine/src/KeePassLib/Compat"), exist_ok=True)
        run("mv", KEEPASSLIB + "Keys/KcpKeyFile.cs", "engine/src/KeePassLib/Compat/KcpKeyFile.cs")
        run("commit", "-q", "-m", "Move KcpKeyFile to Compat")
        bad["moved out of upstream"] = (run("rev-parse", "HEAD").strip(), mixes)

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

        # A merge that carries the trailer (the replay would pick it), clean otherwise.
        run("checkout", "-q", "-b", "two")
        commit("Kedge change for a merge with a trailer", {"engine/src/Kedge.Engine/Merge.cs": "1"})
        run("checkout", "-q", "main")
        run("merge", "-q", "--no-ff", "-m", "Merge two" + trailer, "two")
        bad["merge with the trailer"] = (run("rev-parse", "HEAD").strip(), "only patch commits carry it")

        # An octopus merge, which git can't remerge-diff, that brings in an upstream change.
        for branch in ("o1", "o2"):
            run("checkout", "-q", "-b", branch, "main")
            commit(f"KeePassLib patch: on {branch}" + trailer, {KEEPASSLIB + f"{branch}.cs": "1"})
        run("checkout", "-q", "main")
        run("merge", "-q", "--no-ff", "-m", "Merge o1 and o2", "o1", "o2")
        bad["octopus merge changing upstream"] = (run("rev-parse", "HEAD").strip(), "octopus")

        failures = []
        for name, sha in ok.items():
            if problems(sha, repo):
                failures.append(f"valid commit '{name}' was rejected: {problems(sha, repo)}")
        for name, (sha, expected) in bad.items():
            found = problems(sha, repo)
            if not any(expected in p for p in found):
                failures.append(f"invalid commit '{name}' wasn't rejected for '{expected}': {found}")
        shas, found = check(good_head, repo)
        if found or len(shas) != len(ok) - 1:  # all but the clean merge, which comes later
            failures.append(f"the valid history (from its root commit) didn't pass: {found}")
        shas, found = check(f"{good_head}..{ok['clean merge']}", repo)
        # The two side-branch commits, the patch on main and the merge.
        if found or len(shas) != 4:
            failures.append(f"the range with a clean merge didn't pass: {shas} {found}")
        shas, found = check(f"{ok['clean merge']}..HEAD", repo)
        if {sha for sha, _, _ in found} != {sha for name, (sha, _) in bad.items() if name != "root commit"}:
            failures.append("the invalid range didn't report exactly the invalid commits")
        try:
            check("0000000..HEAD", repo)
            failures.append("a bad range didn't raise a git error")
        except GitError:
            pass

    for f in failures:
        print(f"self-test: {f}", file=sys.stderr)
    if failures:
        return 1
    print(f"self-test: {len(ok)} valid and {len(bad)} invalid commits classified correctly.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
