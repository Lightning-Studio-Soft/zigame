#!/usr/bin/env bash
# A game packaged on a Mac the way a person ships it, then checked the way macOS checks it
# (docs/PACKAGING.md -> "macOS: <Name>.app", docs/TESTING.md -> "CI"). CI's `macos` job runs it.
#
#   bash tools/ci/mac_app.sh zig-out/bin/zigame [work dir]
#
# The platformer is built as a folder bundle, a .app and a single file, and:
# - the .app's Info.plist is a valid property list (`plutil -lint`) whose CFBundleExecutable is
#   the one file in Contents/MacOS, an arm64 Mach-O; PkgInfo is `APPL????`; the game and its
#   launch file are in Contents/Resources;
# - the .app's signature holds (`codesign --verify --strict --deep`): with no Developer ID set
#   up, `zigame build` gives it an ad-hoc one, or macOS would not start the copy of zigame inside;
# - each of the three plays two seconds headless, and the single file unpacks itself into the
#   data folder.
# Every zigame and every game runs with HOME and the XDG folders inside <work>/home, so nothing
# lands in the person's own folders. Nothing opens a window or the sound device (--headless).
# Each failure says what it found, with the command's output; exit 0 only when all of it holds.
# tools/ci/mac_app_test.sh runs it with stand-ins for zigame, plutil, codesign and file.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
[ $# -ge 1 ] || { echo "usage: tools/ci/mac_app.sh <zigame binary> [work dir]" >&2; exit 2; }
zigame="$1"
work="${2:-ci-mac-app}"
[ -x "$zigame" ] || { echo "::error::no zigame at $zigame"; exit 2; }
zigame="$(cd "$(dirname "$zigame")" && pwd)/$(basename "$zigame")"
rm -rf "$work" && mkdir -p "$work/home" || exit 2
work="$(cd "$work" && pwd)"
home="$work/home"
failed=0

sandboxed() {
    HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_DATA_HOME="$home/.local/share" \
        XDG_CACHE_HOME="$home/.cache" XDG_STATE_HOME="$home/.local/state" ZIGAME_AUDIO=none "$@"
}
fail() { echo "::error::$1"; failed=1; }
# run <what> <command...>: the command's output in $work/last.out, printed when it fails.
run() {
    local what="$1" code
    shift
    sandboxed "$@" > "$work/last.out" 2>&1
    code=$?
    [ "$code" = 0 ] && return 0
    fail "$what (exit $code)"
    sed 's/^/  | /' "$work/last.out" | tail -30
    return 1
}

project="$work/Packcheck"
out="$work/dist"
run "zigame new" "$zigame" new "$project" --template platformer --name Packcheck || exit 1

echo "::group::the folder bundle"
if run "zigame build (the folder bundle)" "$zigame" build "$project" --out "$out"; then
    run "the folder bundle did not play" "$out/Packcheck/Packcheck" --headless --seconds 2 &&
        echo "the folder bundle plays"
fi
echo "::endgroup::"

echo "::group::the .app"
app="$out/Packcheck.app"
if run "zigame build --mac-app" "$zigame" build "$project" --out "$out" --mac-app; then
    contents="$app/Contents"
    if run "Info.plist is not a valid property list" plutil -lint "$contents/Info.plist"; then
        executable="$(plutil -extract CFBundleExecutable raw -o - "$contents/Info.plist" 2> /dev/null)"
        inside="$(ls "$contents/MacOS" 2> /dev/null | tr '\n' ' ')"
        if [ -z "$executable" ] || [ "$inside" != "$executable " ]; then
            fail "Contents/MacOS holds '${inside% }', not the one file CFBundleExecutable names ('$executable'): macOS would not start it"
        else
            kind="$(file -b "$contents/MacOS/$executable")"
            case "$kind" in
                "Mach-O 64-bit executable arm64"*) ;;
                *) fail "Contents/MacOS/$executable is not an arm64 Mach-O executable: $kind" ;;
            esac
        fi
    fi
    [ "$(cat "$contents/PkgInfo" 2> /dev/null)" = 'APPL????' ] || fail "Contents/PkgInfo is not APPL????"
    for file in Resources/zigame-launch.json Resources/game/project.json; do
        [ -f "$contents/$file" ] || fail "the .app has no Contents/$file"
    done
    run "codesign refuses the .app's signature" codesign --verify --strict --deep --verbose=2 "$app" &&
        echo "codesign: $(tail -2 "$work/last.out" | tr '\n' ' ')"
    run "the .app did not play" "$contents/MacOS/${executable:-Packcheck}" --headless --seconds 2 &&
        echo "the .app plays"
fi
echo "::endgroup::"

echo "::group::the single file"
if run "zigame build --single-file" "$zigame" build "$project" --out "$out" --single-file; then
    run "the single file did not play" "$out/Packcheck-single/Packcheck" --headless --seconds 2 &&
        echo "the single file plays"
    [ -n "$(ls "$home/.local/share/zigame/games/" 2> /dev/null)" ] ||
        fail "the single file left nothing in its data folder ($home/.local/share/zigame/games)"
fi
echo "::endgroup::"

if [ "$failed" = 0 ]; then echo "the Mac's packaged game: all of it holds"; fi
exit "$failed"
