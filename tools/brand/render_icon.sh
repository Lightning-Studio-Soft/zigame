#!/usr/bin/env bash
# Makes the editor icon's rasters from its source, src/package/brand/zigame-icon.svg
# (docs/PACKAGING.md). The engine embeds these PNGs; run this
# after changing the SVG and commit both. Needs resvg (0.48.1 made the committed ones):
#   nix shell nixpkgs#resvg -c tools/brand/render_icon.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=src/package/brand
svg=$dir/zigame-icon.svg

# Apple's grid (824 of 1024, with the shadow): the icns, the AppImage, a Linux window.
resvg -w 1024 -h 1024 "$svg" "$dir/zigame-icon-1024.png"
resvg -w 256 -h 256 "$svg" "$dir/zigame-icon-256.png"

# Full-bleed (the square alone, no shadow): Windows, whose icons fill their box.
square=$(mktemp --suffix=.svg)
trap 'rm -f "$square"' EXIT
sed -e 's|viewBox="0 0 1024 1024"|viewBox="100 100 824 824"|' -e '/id="shadow"/d' "$svg" > "$square"
resvg -w 256 -h 256 "$square" "$dir/zigame-icon-square-256.png"
