#!/usr/bin/env bash
# Renders the app icon PNGs in apple/Kedge/Assets.xcassets from design/*.svg.
# Needs rsvg-convert (macOS: brew install librsvg). Run it after changing
# the SVGs and commit the PNGs.
set -euo pipefail
cd "$(dirname "$0")/.."
out=apple/Kedge/Assets.xcassets/AppIcon.appiconset

render() { # <svg> <pixels> <name>
  rsvg-convert -w "$2" -h "$2" "design/$1" -o "$out/$3"
}

# 16 and 32 px get the heavier drawing.
render app-icon-small.svg 16 icon_16x16.png
render app-icon-small.svg 32 icon_16x16@2x.png
render app-icon-small.svg 32 icon_32x32.png
render app-icon.svg 64 icon_32x32@2x.png
render app-icon.svg 128 icon_128x128.png
render app-icon.svg 256 icon_128x128@2x.png
render app-icon.svg 256 icon_256x256.png
render app-icon.svg 512 icon_256x256@2x.png
render app-icon.svg 512 icon_512x512.png
render app-icon.svg 1024 icon_512x512@2x.png
