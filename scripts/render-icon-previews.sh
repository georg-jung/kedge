#!/usr/bin/env bash
# Renders the layered app icon (apple/Kedge/AppIcon.icon) as the system draws it,
# one PNG per appearance, into build/app-icon. Needs Xcode 26: the renderer
# is Icon Composer's ictool, which comes with it. CI runs this in the
# Screenshots workflow (the app-icon artifact).
set -euo pipefail
cd "$(dirname "$0")/.."
icon=apple/Kedge/AppIcon.icon
out=build/app-icon
rm -rf "$out" && mkdir -p "$out"

# Not the ictool in Xcode's usr/bin: that one doesn't export images.
xcode=$(xcode-select -p)
xcode=${xcode%/Contents/Developer}
ictool="$xcode/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
[ -x "$ictool" ] || { echo "Icon Composer's ictool not found in $xcode" >&2; exit 1; }

for rendition in Default Dark TintedLight TintedDark ClearLight ClearDark; do
  "$ictool" "$icon" --export-image --output-file "$out/$rendition.png" --platform macOS \
    --rendition "$rendition" --width 512 --height 512 --scale 2
  # ictool reports a rendition it doesn't know without failing.
  [ -s "$out/$rendition.png" ] || { echo "No image for $rendition" >&2; exit 1; }
done
ls -l "$out"
