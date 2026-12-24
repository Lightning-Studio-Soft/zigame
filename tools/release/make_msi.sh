#!/usr/bin/env bash
# Make zigame's per-user Windows installer, zigame-windows-x86_64.msi, from the release's
# Windows zip (docs/PACKAGING.md -> "The MSI"). Runs on Linux (or a Mac) with wixl from
# msitools 0.100 or newer; nothing here runs on Windows, and nothing is signed.
#
#   tools/release/make_msi.sh <zigame-windows-x86_64.zip> <version> <out-dir>
#
# <version> is the release's MAJOR.MINOR.PATCH (Windows Installer keeps numbers only).
# tools/release/check_msi.sh reads the result back.
set -euo pipefail

die() { echo "make_msi: $*" >&2; exit 1; }

[ $# -eq 3 ] || { sed -n '2,9p' "$0" >&2; exit 2; }
zip="$1"
version="$2"
out_dir="${3%/}"
here="$(cd "$(dirname "$0")" && pwd)"
wixl="${WIXL:-wixl}"
command -v "$wixl" >/dev/null || die "wixl is not on PATH (msitools; on Ubuntu the package wixl; on NixOS: nix shell nixpkgs#msitools)"
command -v unzip >/dev/null || die "unzip is not on PATH"
[ -f "$zip" ] || die "no such file: $zip"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the version is MAJOR.MINOR.PATCH, not \"$version\""

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
unzip -q "$zip" -d "$stage"
source_dir="$stage/zigame"
for name in zigame.exe LICENSE THIRD_PARTY_NOTICES.md; do
    [ -f "$source_dir/$name" ] || die "$zip has no zigame/$name (\`zigame runtimes bundle\` on Windows writes it)"
done
# What tells zigame it was installed by this installer, so its own updates go
# through Windows Installer (src/package/update_engine.zig -> install_marker_json).
printf '{"zigame_install":1,"kind":"msi"}\n' > "$source_dir/zigame-install.json"

mkdir -p "$out_dir"
out="$out_dir/zigame-windows-x86_64.msi"
rm -f "$out"
"$wixl" -a x64 -D "Version=$version" -D "SourceDir=$source_dir" -o "$out" "$here/zigame.wxs"
echo "wrote $out"
