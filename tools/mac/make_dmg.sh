#!/usr/bin/env bash
# Wrap zigame.app in the .dmg a person downloads: one window with the app and a link to
# /Applications to drag it onto. release.yml's macOS job runs it on
# the unsigned app as a check; tools/mac/sign_release.sh runs it on the signed, notarized and
# stapled app, then signs, notarizes and staples the .dmg itself.
#
#   tools/mac/make_dmg.sh <zigame.app> <out.dmg>
#
# `zigame runtimes bundle` writes the zigame.app. This script signs nothing.
set -euo pipefail

die() { echo "make_dmg: $*" >&2; exit 1; }

[ $# -eq 2 ] || { sed -n '2,9p' "$0" >&2; exit 2; }
app="${1%/}"
out="$2"
[ "$(uname -s)" = Darwin ] || die "this runs on a Mac (hdiutil is a macOS tool)"
[ -f "$app/Contents/Info.plist" ] && [ -x "$app/Contents/MacOS/zigame" ] \
    || die "$app is not a zigame.app (\`zigame runtimes bundle\` writes one)"
case "$out" in *.dmg) ;; *) die "the output's name ends in .dmg, not \"$out\"" ;; esac

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
# ditto keeps what cp may not: the signature, extended attributes, a stapled ticket.
ditto "$app" "$stage/zigame.app"
ln -s /Applications "$stage/Applications"

mkdir -p "$(dirname "$out")"
rm -f "$out"
# hdiutil on a hosted runner sometimes answers "Resource busy" once: try again.
for wait in 5 15 0; do
    if hdiutil create -volname zigame -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$out" >"$stage.log" 2>&1; then
        rm -f "$stage.log"
        echo "wrote $out"
        exit 0
    fi
    [ "$wait" = 0 ] && break
    echo "make_dmg: hdiutil failed; retrying in ${wait}s" >&2
    sleep "$wait"
done
cat "$stage.log" >&2
rm -f "$stage.log"
die "hdiutil could not make $out"
