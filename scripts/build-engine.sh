#!/usr/bin/env bash
# Builds the Kedge engine (KeePassLib + facade) as a Native AOT shared library.
#
#   scripts/build-engine.sh [rid] [configuration]
#
# Output (consumed by apple/KedgeKit and the Xcode project):
#   build/engine/<rid>/libKedgeEngine.{dylib,so}
#   build/engine/<rid>/include/kedge_engine.h
#   build/engine/current -> <rid>
#
# Native AOT cannot cross-compile to macOS; build osx-arm64 on a Mac.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${2:-Release}"

if [[ $# -ge 1 && -n "$1" ]]; then
  RID="$1"
else
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64)  RID=osx-arm64 ;;
    Linux-x86_64)  RID=linux-x64 ;;
    Linux-aarch64) RID=linux-arm64 ;;
    *) echo "unsupported host $(uname -s)-$(uname -m)" >&2; exit 1 ;;
  esac
fi

case "$RID" in
  osx-*)   EXT=dylib ;;
  linux-*) EXT=so ;;
  *) echo "unsupported RID $RID" >&2; exit 1 ;;
esac

OUT="$ROOT/build/engine/$RID"
rm -rf "$OUT/publish"
mkdir -p "$OUT/include"

dotnet publish "$ROOT/engine/src/Kedge.Engine/Kedge.Engine.csproj" \
  -c "$CONFIG" -r "$RID" -o "$OUT/publish" --nologo

cp "$OUT/publish/Kedge.Engine.$EXT" "$OUT/libKedgeEngine.$EXT"
cp "$ROOT/engine/include/kedge_engine.h" "$OUT/include/"
ln -sfn "$RID" "$ROOT/build/engine/current"

if [[ "$EXT" == dylib ]]; then
  # ILC passes its own -install_name (@rpath/Kedge.Engine.dylib) after ours,
  # so set the name the app, the extension and KedgeKit link against here.
  # Changing it invalidates the signature; re-sign ad hoc (Xcode re-signs the
  # embedded copy with the real identity).
  install_name_tool -id @rpath/libKedgeEngine.dylib "$OUT/libKedgeEngine.dylib"
  codesign --force --sign - "$OUT/libKedgeEngine.dylib"
  echo "install name: $(otool -D "$OUT/libKedgeEngine.dylib" | tail -1)"
fi
ls -l "$OUT/libKedgeEngine.$EXT"
