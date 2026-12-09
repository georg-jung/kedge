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
ictool=$(find "$developer/.." /Applications -maxdepth 7 -type f \( -name ictool -o -name icontool \) 2>/dev/null | head -1)
if [ -z "$ictool" ]; then
  echo "ictool not found under $developer/.. or /Applications" >&2
  find "$developer/.." -maxdepth 3 -name "*.app" 2>/dev/null >&2
  exit 1
fi
echo "ictool: $ictool"

# Probe: the tool has no public reference. Its own help says what it takes.
{
  echo "== $ictool"
  "$ictool" --help 2>&1
  echo "== no arguments"
  "$ictool" 2>&1
  echo "== version"
  "$ictool" --version 2>&1
} | tee "$out/ictool.txt"

# Probe: sample documents that come with the tool show the file format.
app=${ictool%/Contents/*}
{
  echo "== $app"
  ls "$app/Contents" "$app/Contents/Executables" "$app/Contents/Resources" 2>&1 | head -80
  find "$developer/.." /Applications/Xcode*.app -name icon.json -not -path "*/DerivedData/*" 2>/dev/null | head -5 | while read -r f; do
    echo "== $f"; head -c 4000 "$f"; echo; ls -R "$(dirname "$f")" | head -30
  done
} 2>&1 | tee -a "$out/ictool.txt"

for rendition in Default Light Dark TintedLight TintedDark ClearLight ClearDark; do
  echo "== positional $rendition" | tee -a "$out/ictool.txt"
  "$ictool" "$icon" --export-preview macOS "$rendition" 512 2 "$out/positional-$rendition.png" 2>&1 | tee -a "$out/ictool.txt"
  echo "== flags $rendition" | tee -a "$out/ictool.txt"
  "$ictool" "$icon" --export-image --output-file "$out/flags-$rendition.png" --platform macOS \
    --rendition "$rendition" --width 512 --height 512 --scale 2 2>&1 | tee -a "$out/ictool.txt"
done
ls -l "$out"
