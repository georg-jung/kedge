#!/usr/bin/env bash
# Renders the layered app icon (design/AppIcon.icon) as the system draws it,
# one PNG per appearance, into build/app-icon. Needs Xcode 26: the renderer
# is Icon Composer's ictool, which comes with it. CI runs this in the
# Screenshots workflow.
set -uo pipefail
cd "$(dirname "$0")/.."
icon=design/AppIcon.icon
out=build/app-icon
rm -rf "$out" && mkdir -p "$out"

developer=$(xcode-select -p)
xcode=${developer%/Contents/Developer}
echo "Xcode: $xcode"

# Probe: the renderer has no public reference. Record what is there and
# what it says about itself.
{
  echo "== tools"
  find "$xcode/Contents" -maxdepth 8 -type f \( -name "ictool*" -o -name "icontool*" \) 2>/dev/null
  echo "== apps"
  ls "$xcode/Contents/Applications" 2>&1
  find "$xcode/Contents/Applications" -maxdepth 4 -path "*Icon*" 2>/dev/null | head -60
  echo "== man ictool"
  MANPAGER=cat man -M "$developer/usr/share/man" ictool 2>&1 | col -b
  find "$xcode/Contents" -name "ictool*.1" 2>/dev/null
} 2>&1 | tee "$out/ictool.txt"

find "$xcode/Contents" -maxdepth 8 -type f \( -name ictool -o -name icontool \) 2>/dev/null | while read -r tool; do
  name=$(echo "${tool#"$xcode"/Contents/}" | tr '/ ' '__')
  for rendition in Default Dark TintedDark ClearLight; do
    echo "== $tool: positional $rendition"
    "$tool" "$icon" --export-preview macOS "$rendition" 512 2 "$out/$name-positional-$rendition.png" 2>&1 | head -20
    echo "== $tool: flags $rendition"
    "$tool" "$icon" --export-image --output-file "$out/$name-flags-$rendition.png" --platform macOS \
      --rendition "$rendition" --width 512 --height 512 --scale 2 2>&1 | head -20
  done
done 2>&1 | tee -a "$out/ictool.txt"
ls -l "$out"
