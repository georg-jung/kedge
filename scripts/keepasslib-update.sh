#!/usr/bin/env bash
# Pulls a new KeePass release into engine/upstream and replays our patch series.
#
#   scripts/keepasslib-update.sh <version> <sha256-of-source-zip>
#
# Take the SHA-256 from https://keepass.info/integrity.html. See docs/upstream.md.
set -euo pipefail

VERSION="${1:?usage: $0 <version> <sha256>}"
EXPECTED="$(echo "${2:?usage: $0 <version> <sha256>}" | tr -d ' ' | tr 'A-F' 'a-f')"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

[[ -z "$(git status --porcelain)" ]] || { echo "working tree not clean" >&2; exit 1; }

# By subject, and not a merge: a line in a message body (e.g. a merge commit's
# copy of an update PR's title) would hide the patches before it.
IMPORTS="$(git log --no-merges --format='%H %s' -- engine/upstream)"
PREV_IMPORT="$(grep -m1 -E '^[0-9a-f]+ KeePassLib [0-9]+(\.[0-9]+)+: pristine import$' <<<"$IMPORTS" | cut -d' ' -f1 || true)"
[[ -n "$PREV_IMPORT" ]] || { echo "previous pristine import not found" >&2; exit 1; }
PATCHES=($(git log --reverse --no-merges --format=%H --grep='^Upstream-Patch: KeePassLib' "$PREV_IMPORT"..HEAD -- engine/upstream))
echo "Previous import: $(git log --format='%h %s' -1 "$PREV_IMPORT")"
echo "Patches to replay: ${#PATCHES[@]}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ZIP="$TMP/KeePass-$VERSION-Source.zip"
curl -fsSL -o "$ZIP" "https://sourceforge.net/projects/keepass/files/KeePass%202.x/$VERSION/KeePass-$VERSION-Source.zip/download"
ACTUAL="$(shasum -a 256 "$ZIP" 2>/dev/null || sha256sum "$ZIP")"
ACTUAL="${ACTUAL%% *}"
[[ "$ACTUAL" == "$EXPECTED" ]] || { echo "SHA-256 mismatch: got $ACTUAL" >&2; exit 1; }
mkdir "$TMP/src" && (cd "$TMP/src" && unzip -q "$ZIP")

rm -rf engine/upstream/KeePassLib
cp -R "$TMP/src/KeePassLib" engine/upstream/KeePassLib
cp "$TMP/src/Docs/License.txt" engine/upstream/License.txt
printf 'KeePass %s\nSource: https://sourceforge.net/projects/keepass/files/KeePass%%202.x/%s/KeePass-%s-Source.zip\nSHA-256: %s\n' \
  "$VERSION" "$VERSION" "$VERSION" "$ACTUAL" > engine/upstream/VERSION
git add -A engine/upstream
git commit -q -m "KeePassLib $VERSION: pristine import

Verbatim KeePassLib/ and Docs/License.txt from KeePass-$VERSION-Source.zip
(SHA-256 $ACTUAL)."

# Patches upstream has absorbed become empty: keep them as empty commits
# (portable across git versions), then drop them.
for i in "${!PATCHES[@]}"; do
  c="${PATCHES[$i]}"
  echo "Replaying $(git log --format='%h %s' -1 "$c")"
  if ! git cherry-pick --keep-redundant-commits "$c"; then
    echo "Conflict. Resolve it, run 'git cherry-pick --continue', then replay the rest:" >&2
    printf '  git cherry-pick --keep-redundant-commits %s\n' "${PATCHES[@]:$((i + 1))}" >&2
    exit 1
  fi
  if git diff --quiet HEAD~1 HEAD; then
    git reset -q --hard HEAD~1
    echo "  (absorbed upstream, dropped)"
  fi
done

echo "Done. Now run the engine tests (README.md) and review the replayed series."
