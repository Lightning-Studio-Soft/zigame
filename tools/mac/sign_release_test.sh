#!/usr/bin/env bash
# Tests tools/mac/sign_release.sh and tools/mac/make_dmg.sh on any machine, with every Apple
# tool replaced by a stub on PATH that records how it was called: nothing is signed, nothing
# reaches Apple or the network. The release's runtime is a stand-in script whose `runtimes
# bundle` writes a zigame.app the way src/package/editor_downloads.zig does (that code has its
# own tests: editor_downloads_tests.zig).
#
#   tools/mac/sign_release_test.sh          prints one line per case, exits 0 when all pass
#
# Needs bash, jq and sha256sum (Linux) or shasum (macOS) on PATH.
# The stubs' bodies are single-quoted on purpose: they expand when a stub runs.
# shellcheck disable=SC2016
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
command -v jq >/dev/null || { echo "sign_release_test: needs jq on PATH" >&2; exit 2; }

root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
failures=0
cases=0

# ── Stubs ────────────────────────────────────────────────────────────────────────────────
stubs="$root/stubs"
mkdir -p "$stubs"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$stubs/$1"; chmod +x "$stubs/$1"; }
real_sha="$(command -v sha256sum || true)"

# Every stub appends "<tool> <args>" to $CALLS.
stub uname 'echo "${STUB_UNAME:-Darwin}"'
stub file 'echo "Mach-O 64-bit executable arm64"'
if [ -n "$real_sha" ]; then
    stub shasum 'shift 2; exec '"$real_sha"' "$@"'
fi
stub xattr 'exit 0'
stub security 'echo "security $*" >>"$CALLS"
case "$1" in
    show-keychain-info) exit 0 ;;
    find-identity) printf "%s\n" "$STUB_IDENTITIES"; echo "     $(printf "%s\n" "$STUB_IDENTITIES" | grep -c .) valid identities found" ;;
esac'
# Signing appends a byte to the file (the bytes change, as a real signature's do); -d prints
# what a real Developer ID signature reports.
stub codesign 'echo "codesign $*" >>"$CALLS"
target="${!#}"
case " $* " in
    *" -dv "*|*" -dvv "*)
        signed="$target"
        [ -d "$signed" ] && signed="$signed/Contents/MacOS/zigame"
        [ "$(tail -c1 "$signed")" = x ] || { echo "$target: code object is not signed at all" >&2; exit 1; }
        id=dev.zigame
        case "$target" in *.dmg) id=zigame-macos-aarch64 ;; esac
        { echo "Identifier=$id"; echo "CodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1"
          echo "Authority=Developer ID Application: Lightning Studio LLC (365XF65394)"
          echo "Timestamp=Dec 5, 2026 at 12:00:00"; echo "TeamIdentifier=365XF65394"; } >&2 ;;
    *" --entitlements - "*) echo "<key>com.apple.security.cs.disable-library-validation</key>" ;;
    *" --verify "*) exit 0 ;;
    *" --sign "*)
        if [ -d "$target" ]; then printf x >>"$target/Contents/MacOS/zigame"; else printf x >>"$target"; fi ;;
esac'
stub xcrun 'echo "xcrun $*" >>"$CALLS"
case "$1 $2" in
    "notarytool submit") echo "  id: 0000-$(basename "$3")"; echo "  status: ${STUB_NOTARY_STATUS:-Accepted}" ;;
    "notarytool history"|"notarytool log") exit 0 ;;
    "stapler staple"|"stapler validate") exit 0 ;;
    *) echo "xcrun stub: $*" >&2; exit 1 ;;
esac'
stub spctl 'echo "spctl $*" >>"$CALLS"
echo "${!#}: accepted"; echo "source=Notarized Developer ID"'
stub plutil 'key="$2"; plist="${!#}"
sed -n "/<key>$key<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}" "$plist"'
stub ditto 'echo "ditto $*" >>"$CALLS"
if [ "$1" = -c ]; then touch "${!#}"; else cp -R "$1" "$2"; fi'
# hdiutil records what the .dmg would hold: each name and, for a link, where it points.
stub hdiutil 'echo "hdiutil $*" >>"$CALLS"
src=""; prev=""
for arg in "$@"; do [ "$prev" = -srcfolder ] && src="$arg"; prev="$arg"; done
out="${!#}"
for entry in "$src"/*; do
    if [ -L "$entry" ]; then echo "$(basename "$entry") -> $(readlink "$entry")"; else echo "$(basename "$entry")"; fi
done >"${CALLS%/*}/dmg-contents"
if [ -f "$src/zigame.app/Contents/MacOS/zigame" ]; then echo "app-program" >>"${CALLS%/*}/dmg-contents"; fi
echo "fake dmg" >"$out"'

# The release's runtime: an executable whose `runtimes bundle --out <dir>` writes zigame.app.
runtime="$root/zigame-macos-aarch64"
cat >"$runtime" <<'EOF'
#!/usr/bin/env bash
echo "zigame was started: $*" >>"$CALLS"
[ "$1 $2 $3" = "runtimes bundle --out" ] || { echo "runtime stand-in: $*" >&2; exit 2; }
app="$4/zigame.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$0" "$app/Contents/MacOS/zigame"
cat >"$app/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key>
<string>${STUB_BUNDLE_ID:-dev.zigame}</string>
<key>CFBundleShortVersionString</key>
<string>${STUB_VERSION:-1.0.0}</string>
</dict></plist>
PLIST
echo "wrote $app"
EOF
chmod +x "$runtime"
runtime_sha="$(sha256sum "$runtime" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$runtime" | cut -d' ' -f1)"
printf '{"engine":"1.0.0","targets":{"macos-aarch64":{"asset":"zigame-macos-aarch64","size":1,"sha256":"%s"}}}\n' \
    "$runtime_sha" >"$root/runtimes.json"

studio='  1) AAAA1111 "Developer ID Application: Lightning Studio LLC (365XF65394)"'
other='  2) BBBB2222 "Developer ID Application: Someone Else (365XF65394)"'
stranger='  3) CCCC3333 "Developer ID Application: Another Team (ZZZZZZZZZZ)"'

# Runs sign_release.sh in a fresh folder; sets $out (its folder), $log and $status.
run() { # <env assignments...>
    out="$root/case$cases"
    mkdir -p "$out"
    export CALLS="$out/calls"
    : >"$CALLS"
    log="$out/log"
    status=0
    (cd "$out" && env PATH="$stubs:$PATH" HOME="$out" OUT_DIR="$out/dist" "$@" \
        "$here/sign_release.sh" v1.0.0 "$runtime" "$root/runtimes.json") >"$log" 2>&1 || status=$?
}

check() { # <name> <condition...>
    local name="$1"
    shift
    if ! "$@"; then
        echo "  FAIL: $name" >&2
        failed=1
    fi
}

case_() { # <name> <function>
    cases=$((cases + 1))
    failed=0
    "$2"
    if [ "$failed" = 0 ]; then
        echo "ok   $1"
    else
        echo "FAIL $1 (log: below)"
        sed 's/^/     | /' "$log" | tail -30
        failures=$((failures + 1))
    fi
}

has() { grep -qF -- "$2" "$1"; }
lacks() { ! grep -qF -- "$2" "$1"; }
count() { grep -cF -- "$2" "$1" || true; }
before() { [ -n "$1" ] && [ -n "$2" ] && [ "$1" -lt "$2" ]; }

# ── Cases ────────────────────────────────────────────────────────────────────────────────
the_release() {
    run STUB_IDENTITIES="$studio"$'\n'"$other"
    check "exits 0" [ "$status" = 0 ]
    check "the studio's certificate is chosen without a warning" lacks "$log" "WARNING"
    check "signs as AAAA1111" has "$CALLS" "codesign --force --sign AAAA1111"
    for file in zigame-macos-aarch64 zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz runtimes.json SHA256SUMS; do
        check "leaves $file" [ -f "$out/dist/$file" ]
    done
    check "SHA256SUMS names the .dmg" has "$out/dist/SHA256SUMS" "zigame-macos-aarch64.dmg"
    check "SHA256SUMS names the app for the updater" has "$out/dist/SHA256SUMS" "zigame-macos-aarch64.app.tar.gz"
    # The updater's download: the signed app, alone, at the top of the tarball.
    mkdir -p "$out/unpacked"
    tar -xzf "$out/dist/zigame-macos-aarch64.app.tar.gz" -C "$out/unpacked" 2>/dev/null || true
    check "the app tarball holds zigame.app and nothing else" [ "$(ls -A "$out/unpacked")" = zigame.app ]
    check "the app in the tarball is the signed one" [ "$(tail -c1 "$out/unpacked/zigame.app/Contents/MacOS/zigame" 2>/dev/null)" = x ]
    check "Gatekeeper is asked about the app unpacked from the tarball" grep -qE "spctl -a -vv -t exec .*/unpacked/zigame.app$" "$CALLS"
    check "the pin names the signed runtime" [ "$(jq -r '.targets["macos-aarch64"].sha256' "$out/dist/runtimes.json")" \
        = "$(sha256sum "$out/dist/zigame-macos-aarch64" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$out/dist/zigame-macos-aarch64" | cut -d' ' -f1)" ]
    check "the app is signed with the hardened runtime and the entitlements" \
        grep -qE "codesign --force --sign AAAA1111 .* --options runtime --timestamp --entitlements .*zigame.entitlements .*/zigame.app$" "$CALLS"
    check "the .dmg is signed with a timestamp" grep -qE "codesign --force --sign AAAA1111 .* --timestamp .*/zigame-macos-aarch64.dmg$" "$CALLS"
    check "two notarizations: the runtime and the app, then the .dmg" [ "$(count "$CALLS" "notarytool submit")" = 2 ]
    check "the runtime and the app go to Apple in one zip" grep -qE "notarytool submit .*notarize.zip" "$CALLS"
    check "the app is stapled" grep -qE "stapler staple .*/zigame.app$" "$CALLS"
    check "the .dmg is stapled" grep -qE "stapler staple .*/zigame-macos-aarch64.dmg$" "$CALLS"
    check "Gatekeeper is asked about the app with -t exec" grep -qE "spctl -a -vv -t exec .*/zigame.app$" "$CALLS"
    check "Gatekeeper is asked about the .dmg as a disk image" \
        grep -qE "spctl -a -vv -t open --context context:primary-signature .*/zigame-macos-aarch64.dmg$" "$CALLS"
    # The order a stapled .dmg needs: staple the app, then make the .dmg from it.
    local staple_app dmg_made
    staple_app="$(grep -nE "stapler staple .*/zigame.app$" "$CALLS" | cut -d: -f1 | head -1 || true)"
    dmg_made="$(grep -n "hdiutil create" "$CALLS" | cut -d: -f1 | head -1 || true)"
    check "the .dmg is made from the stapled app" before "$staple_app" "$dmg_made"
    check "the .dmg holds the app" has "$out/dmg-contents" "zigame.app"
    check "the .dmg holds a link to /Applications" has "$out/dmg-contents" "Applications -> /Applications"
    check "upload line names the .dmg" has "$log" "gh release upload v1.0.0 $out/dist/zigame-macos-aarch64 $out/dist/zigame-macos-aarch64.dmg $out/dist/zigame-macos-aarch64.app.tar.gz"
}

the_dmg_window() {
    # make_dmg.sh on its own: the app and a link to /Applications, nothing else.
    out="$root/case$cases"
    mkdir -p "$out/zigame.app/Contents/MacOS"
    export CALLS="$out/calls"
    : >"$CALLS"
    log="$out/log"
    echo '<plist/>' >"$out/zigame.app/Contents/Info.plist"
    printf '#!/bin/sh\n' >"$out/zigame.app/Contents/MacOS/zigame"
    chmod +x "$out/zigame.app/Contents/MacOS/zigame"
    status=0
    env PATH="$stubs:$PATH" "$here/make_dmg.sh" "$out/zigame.app/" "$out/z.dmg" >"$log" 2>&1 || status=$?
    check "exits 0" [ "$status" = 0 ]
    check "holds zigame.app" has "$out/dmg-contents" "zigame.app"
    check "holds the app's program" has "$out/dmg-contents" "app-program"
    check "holds a link to /Applications" has "$out/dmg-contents" "Applications -> /Applications"
    check "holds nothing else" [ "$(grep -vc "app-program" "$out/dmg-contents")" = 2 ]
    check "a compressed HFS+ image named zigame" grep -qE "hdiutil create -volname zigame .*-fs HFS\+ -format UDZO" "$CALLS"
    status=0
    env PATH="$stubs:$PATH" "$here/make_dmg.sh" "$out/missing.app" "$out/y.dmg" >"$log" 2>&1 || status=$?
    check "refuses a folder that is not zigame.app" [ "$status" = 1 ]
}

a_fallback_identity() {
    run STUB_IDENTITIES="$other"$'\n'"$stranger"
    check "exits 0" [ "$status" = 0 ]
    check "warns loudly" has "$log" "WARNING: signing as \"Developer ID Application: Someone Else (365XF65394)\""
    check "says what it is not" has "$log" "NOT \"Developer ID Application: Lightning Studio LLC (365XF65394)\""
    check "warns again at the end" [ "$(count "$log" "WARNING: signing as")" = 2 ]
    check "signs as BBBB2222" has "$CALLS" "codesign --force --sign BBBB2222"
    check "never another team's" lacks "$CALLS" "CCCC3333"
}

two_fallbacks() {
    run STUB_IDENTITIES="$other"$'\n''  4) DDDD4444 "Developer ID Application: A Third (365XF65394)"'
    check "stops" [ "$status" = 1 ]
    check "asks for SIGN_IDENTITY" has "$log" "name one with SIGN_IDENTITY"
    check "signs nothing for the release" lacks "$CALLS" "--options runtime"
}

no_identity_of_the_team() {
    run STUB_IDENTITIES="$stranger"
    check "stops" [ "$status" = 1 ]
    check "says which identity it looked for" has "$log" "no valid \"Developer ID Application: Lightning Studio LLC (365XF65394)\""
    check "never signs with another team's" lacks "$CALLS" "--sign CCCC3333"
}

a_dry_run() {
    run STUB_IDENTITIES="$studio" NOTARIZE=0
    check "exits 0" [ "$status" = 0 ]
    check "sends nothing to Apple" lacks "$CALLS" "notarytool"
    check "staples nothing" lacks "$CALLS" "stapler"
    check "still signs the app and the .dmg" [ "$(count "$CALLS" "codesign --force --sign AAAA1111")" = 4 ]
    check "still asks Gatekeeper, without checking the answer" has "$log" "NOTARIZE=0: Gatekeeper's answer for zigame.app"
    check "says not to upload" has "$log" "do not upload them"
}

apple_refuses() {
    run STUB_IDENTITIES="$studio" STUB_NOTARY_STATUS=Invalid
    check "stops" [ "$status" = 1 ]
    check "names what failed" has "$log" "notarization of zigame-macos-aarch64 and zigame.app failed (submission 0000-notarize.zip)"
    check "makes no .dmg" lacks "$CALLS" "hdiutil"
    check "leaves nothing to upload" [ ! -e "$out/dist/zigame-macos-aarch64.dmg" ]
    check "leaves no app for the updater" [ ! -e "$out/dist/zigame-macos-aarch64.app.tar.gz" ]
}

not_the_pinned_file() {
    cp "$root/runtimes.json" "$root/runtimes.good.json"
    jq '.targets["macos-aarch64"].sha256 = "00"' "$root/runtimes.good.json" >"$root/runtimes.json"
    run STUB_IDENTITIES="$studio"
    mv "$root/runtimes.good.json" "$root/runtimes.json"
    check "stops" [ "$status" = 1 ]
    check "says the file is not the pinned one" has "$log" "is not the file runtimes.json pins"
    check "signs nothing" lacks "$CALLS" "codesign --force"
}

a_wrong_bundle() {
    run STUB_IDENTITIES="$studio" STUB_BUNDLE_ID=com.example.other
    check "stops" [ "$status" = 1 ]
    check "names the identifier" has "$log" "zigame.app's bundle identifier is not dev.zigame"
}

not_a_mac() {
    run STUB_IDENTITIES="$studio" STUB_UNAME=Linux
    check "stops" [ "$status" = 1 ]
    check "says it runs on a Mac" has "$log" "this runs on a Mac"
}

# What release.yml's `mac` job has: the runtime and the zigame.app that the runtime job made with it,
# no pin yet, and a keychain that is only this run's (tools/mac/ci_keychain.sh writes these four).
handed_over() { # <env assignments for the stand-in that writes the app...>
    app="$root/case$cases/handed/zigame.app"
    env CALLS=/dev/null "$@" "$runtime" runtimes bundle --out "$root/case$cases/handed" >/dev/null
}
run_on_github() {
    local keychain="$root/case$cases/signing/release.keychain-db" pin="$root/runtimes.json"
    mv "$pin" "$root/runtimes.kept.json"
    out="$root/case$cases"
    export CALLS="$out/calls"
    : >"$CALLS"
    log="$out/log"
    status=0
    env PATH="$stubs:$PATH" HOME="$out" OUT_DIR="$out/dist" STUB_IDENTITIES="$studio" UNSIGNED_APP="$app" \
        SIGN_KEYCHAIN="$keychain" SIGN_IDENTITY=AAAA1111 NOTARY_KEYCHAIN="$keychain" NOTARY_PROFILE=zigame-release \
        "$here/sign_release.sh" v1.0.0 "$runtime" >"$log" 2>&1 || status=$?
    mv "$root/runtimes.kept.json" "$pin"
}

a_ready_app() {
    handed_over
    run_on_github
    check "exits 0" [ "$status" = 0 ]
    check "the release's zigame is never started" lacks "$CALLS" "zigame was started"
    for file in zigame-macos-aarch64 zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz SHA256SUMS; do
        check "leaves $file" [ -f "$out/dist/$file" ]
    done
    check "the app is signed" grep -qE "codesign --force --sign AAAA1111 .* --options runtime --timestamp --entitlements .*/zigame.app$" "$CALLS"
    check "the app that was handed over is left as it was" cmp -s "$runtime" "$app/Contents/MacOS/zigame"
    check "every signature is made from the run's keychain" \
        [ "$(count "$CALLS" "codesign --force")" = "$(grep -cE "codesign --force .* --keychain $out/signing/release.keychain-db " "$CALLS")" ]
    check "Apple is asked with the run's profile" grep -qE "notarytool submit .* --keychain-profile zigame-release --keychain $out/signing/release.keychain-db" "$CALLS"
    check "no other keychain is looked at" lacks "$CALLS" "login.keychain-db"
}

another_program_in_the_app() {
    handed_over
    echo "# another build" >>"$app/Contents/MacOS/zigame"
    run_on_github
    check "stops" [ "$status" = 1 ]
    check "says so" has "$log" "zigame.app's program is not the release's zigame-macos-aarch64"
    check "sends nothing to Apple" lacks "$CALLS" "notarytool submit"
    check "leaves nothing to upload" [ ! -e "$out/dist" ]
}

another_app() {
    handed_over STUB_BUNDLE_ID=com.example.other
    run_on_github
    check "stops" [ "$status" = 1 ]
    check "names the identifier" has "$log" "zigame.app's bundle identifier is not dev.zigame"
    check "leaves nothing to upload" [ ! -e "$out/dist" ]
}

the_app_of_another_version() {
    handed_over STUB_VERSION=0.9.0
    run_on_github
    check "stops" [ "$status" = 1 ]
    check "names both versions" has "$log" "zigame.app says version 0.9.0, the tag v1.0.0"
    check "leaves nothing to upload" [ ! -e "$out/dist" ]
}

no_app_there() {
    app="$root/case$cases/handed/zigame.app"
    mkdir -p "$root/case$cases"
    run_on_github
    check "stops" [ "$status" = 1 ]
    check "says which" has "$log" "no app $app"
    check "makes none itself" lacks "$CALLS" "zigame was started"
}

case_ "the release: runtime and zigame.app signed, notarized together, app stapled, .dmg signed, notarized, stapled, both checked by Gatekeeper" the_release
case_ "make_dmg: the .dmg's window is zigame.app and a link to /Applications" the_dmg_window
case_ "without the studio's certificate, another Developer ID of the team signs only with a loud warning" a_fallback_identity
case_ "two other Developer IDs of the team: it stops and asks which" two_fallbacks
case_ "no Developer ID of the team: it stops and never uses another team's" no_identity_of_the_team
case_ "NOTARIZE=0 signs and checks without sending anything to Apple" a_dry_run
case_ "Apple refuses the app: it stops before the .dmg" apple_refuses
case_ "a runtime that is not the pinned file is refused" not_the_pinned_file
case_ "an app with another bundle identifier is refused" a_wrong_bundle
case_ "off a Mac it stops" not_a_mac
case_ "an app made before is signed as it is: no program of the release runs, and only the run's own keychain is used" a_ready_app
case_ "an app made before with another program in it is refused" another_program_in_the_app
case_ "an app made before with another bundle identifier is refused" another_app
case_ "an app made before for another version is refused" the_app_of_another_version
case_ "an app that is not there is not made on the spot" no_app_there

echo "$((cases - failures))/$cases passed"
[ "$failures" = 0 ]
