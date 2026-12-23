#!/usr/bin/env bash
# Sign and notarize the macOS downloads of a zigame release, on a Mac.
#
#   tools/mac/sign_release.sh <tag>                             fetch the release's files
#   tools/mac/sign_release.sh <tag> <zigame-macos-aarch64> [<runtimes.json>]   use these
#
# <tag> is the engine's release tag (v1.0.0). Without files, `zigame-macos-aarch64` and
# `runtimes.json` are downloaded from the tag's GitHub Release (ZIGAME_REPO, default
# Lightning-Studio-Soft/zigame). The executable must be the one release.yml built: when a
# runtimes.json is there, its macos-aarch64 SHA-256 must be this file's.
#
# release.yml's `mac` job runs it for every version tag, with a keychain that is only that run's
# (tools/mac/ci_keychain.sh) and the zigame.app its runtime job made (UNSIGNED_APP). By hand it is
# for a release that came out unsigned, because the run had no certificate or was not the tag's own;
# then it needs a logged-in session, a Terminal window (over SSH the login keychain is locked).
#
# It makes both macOS downloads from that one file and leaves them in OUT_DIR (default
# dist-mac/<tag>):
#
#   zigame-macos-aarch64       the bare runtime, signed and notarized (a packaged game's
#                              launcher; Gatekeeper fetches its ticket from Apple, since a
#                              bare executable cannot be stapled)
#   zigame-macos-aarch64.dmg   what a person downloads: zigame.app (dev.zigame, written by
#                              the runtime's own `zigame runtimes bundle`) signed, notarized
#                              and stapled, beside a link to /Applications; the .dmg itself
#                              signed, notarized and stapled
#   zigame-macos-aarch64.app.tar.gz   the same stapled zigame.app alone, the download a Mac
#                              install of zigame updates itself from
#   runtimes.json              the release's pin with the macos-aarch64 size and sha256 of the
#                              signed runtime (the signature changes the bytes the pin names)
#   SHA256SUMS                 every file's digest
#
# Every signature is the Developer ID's, with the hardened runtime, a secure timestamp and
# tools/mac/zigame.entitlements. It checks each the way Gatekeeper will: `spctl -t exec` on the
# app, `spctl -t open --context context:primary-signature` on the .dmg. It uploads nothing and
# changes nothing on GitHub.
#
# Environment (Camstead's recipe: every call names its keychain, so codesign and notarytool
# never search the rest of the user's keychain list):
#   SIGN_IDENTITY    the signing identity (default: "Developer ID Application: Lightning Studio
#                    LLC (365XF65394)" in SIGN_KEYCHAIN; without it, the one other Developer ID
#                    of team 365XF65394 there, with a loud warning)
#   SIGN_KEYCHAIN    default: the login keychain
#   NOTARY_PROFILE   notarytool's keychain profile (default: camstead-notary, the studio's)
#   NOTARY_KEYCHAIN  default: the login keychain
#   UNSIGNED_APP     a zigame.app that `zigame runtimes bundle` made from this same executable.
#                    Without it this script starts the executable to make one; with it no
#                    program of the release runs here, beside the certificate's key
#   OUT_DIR          default: dist-mac/<tag>
#   NOTARIZE=0       sign and verify only; nothing is sent to Apple, nothing is stapled, and
#                    Gatekeeper refuses what it leaves (a dry run)
set -euo pipefail

team="365XF65394"
preferred="Developer ID Application: Lightning Studio LLC ($team)"
asset="zigame-macos-aarch64"
dmg="zigame-macos-aarch64.dmg"
app_tar="zigame-macos-aarch64.app.tar.gz"
target="macos-aarch64"
identifier="dev.zigame"
here="$(cd "$(dirname "$0")" && pwd)"
entitlements="$here/zigame.entitlements"

usage() { sed -n '2,10p' "$0" >&2; exit 2; }
die() { echo "sign_release: $*" >&2; exit 1; }

[ $# -ge 1 ] && [ $# -le 3 ] || usage
tag="$1"
case "$tag" in v[0-9]*) ;; *) die "the first argument is the release tag (v1.0.0), not \"$tag\"" ;; esac
[ "$(uname -s)" = Darwin ] || die "this runs on a Mac (codesign, notarytool and spctl are macOS tools)"
[ -f "$entitlements" ] || die "no $entitlements"
[ -x "$here/make_dmg.sh" ] || die "no $here/make_dmg.sh"

SIGN_KEYCHAIN="${SIGN_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
NOTARY_KEYCHAIN="${NOTARY_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
NOTARY_PROFILE="${NOTARY_PROFILE:-camstead-notary}"
NOTARIZE="${NOTARIZE:-1}"
OUT_DIR="${OUT_DIR:-dist-mac/$tag}"
repo="${ZIGAME_REPO:-Lightning-Studio-Soft/zigame}"
# The version Info.plist carries: the tag without its `v` or a pre-release (1.2.0-rc.1 -> 1.2.0).
short_version="${tag#v}"
short_version="${short_version%%-*}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# ── The workflow's file ─────────────────────────────────────────────────────────────────
if [ $# -ge 2 ]; then
    [ -f "$2" ] || die "no file $2"
    cp "$2" "$work/$asset"
    if [ $# -eq 3 ]; then
        [ -f "$3" ] || die "no file $3"
        cp "$3" "$work/runtimes.json"
    fi
else
    base="https://github.com/$repo/releases/download/$tag"
    echo "== downloading $asset and runtimes.json from $base"
    curl -fsSL -o "$work/$asset" "$base/$asset" || die "could not download $base/$asset (a private repository: download it with \`gh release download $tag -p $asset -p runtimes.json\` and pass the files)"
    curl -fsSL -o "$work/runtimes.json" "$base/runtimes.json" || die "could not download $base/runtimes.json"
fi
chmod +x "$work/$asset"
# A browser download carries the quarantine flag, and step 2 runs this file.
xattr -c "$work/$asset" 2>/dev/null || true

kind="$(file -b "$work/$asset")"
case "$kind" in
    *"Mach-O 64-bit executable arm64"*) ;;
    *) die "$asset is not an arm64 Mach-O executable: $kind" ;;
esac
unsigned_sha="$(shasum -a 256 "$work/$asset" | cut -d' ' -f1)"
if [ -f "$work/runtimes.json" ]; then
    pinned_sha="$(jq -r --arg t "$target" '.targets[$t].sha256 // empty' "$work/runtimes.json")"
    [ -n "$pinned_sha" ] || die "runtimes.json pins no $target runtime: the workflow's macOS job did not attach one"
    if [ "$pinned_sha" != "$unsigned_sha" ]; then
        if grep -q "^TeamIdentifier=$team$" <<< "$(codesign -dv "$work/$asset" 2>&1)"; then
            die "$asset is already signed by $team (its sha256 is not the one runtimes.json pins): nothing to do, or start from the workflow's file"
        fi
        die "$asset (sha256 $unsigned_sha) is not the file runtimes.json pins ($pinned_sha)"
    fi
    echo "== $asset is the workflow's file (sha256 $unsigned_sha)"
else
    echo "== no runtimes.json given: the file is not checked against the release's pin"
fi

# ── Preflight: the keychain, the identity, the key, the notary profile ──────────────────
if ! security show-keychain-info "$SIGN_KEYCHAIN" >/dev/null 2>&1; then
    die "$SIGN_KEYCHAIN is locked in this session (it always is over SSH): run this in a Terminal window on the Mac, or \`security unlock-keychain $SIGN_KEYCHAIN\` first"
fi
identities="$(security find-identity -v -p codesigning "$SIGN_KEYCHAIN")"
fallback=""
if [ -z "${SIGN_IDENTITY:-}" ]; then
    # The studio's own certificate first; any other Developer ID of the team only as a fallback.
    matches="$(printf '%s\n' "$identities" | grep -F "\"$preferred\"" || true)"
    if [ -z "$matches" ]; then
        matches="$(printf '%s\n' "$identities" | grep -F "\"Developer ID Application: " | grep -F "($team)\"" || true)"
        [ -n "$matches" ] || die "no valid \"$preferred\" (nor any other Developer ID of team $team) in $SIGN_KEYCHAIN (other keychains are not searched; SIGN_KEYCHAIN names another)"
        fallback=1
    fi
    [ "$(printf '%s\n' "$matches" | wc -l | tr -d ' ')" = 1 ] || die "several identities match in $SIGN_KEYCHAIN: name one with SIGN_IDENTITY=<its SHA-1>"$'\n'"$matches"
    SIGN_IDENTITY="$(printf '%s\n' "$matches" | awk '{print $2}')"
    name="$(printf '%s\n' "$matches" | sed 's/^[^"]*"\(.*\)"$/\1/')"
else
    line="$(printf '%s\n' "$identities" | grep -F "$SIGN_IDENTITY" | head -1 || true)"
    [ -n "$line" ] || die "no valid identity \"$SIGN_IDENTITY\" in $SIGN_KEYCHAIN"
    name="$(printf '%s\n' "$line" | sed 's/^[^"]*"\(.*\)"$/\1/')"
    [ "$name" = "$preferred" ] || fallback=1
fi
loud_warning() {
    {
        echo
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo "!! sign_release: WARNING: signing as \"$name\","
        echo "!! NOT \"$preferred\"."
        echo "!! Gatekeeper will show that name to everyone who opens zigame. Stop (Ctrl-C) unless you"
        echo "!! meant it; with the studio's certificate in $SIGN_KEYCHAIN it is chosen on its own."
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo
    } >&2
}
[ -z "$fallback" ] || loud_warning
echo "== signing as \"$name\" from $SIGN_KEYCHAIN"

sign() { codesign --force --sign "$SIGN_IDENTITY" --keychain "$SIGN_KEYCHAIN" "$@"; }
notary() { xcrun notarytool "$@" --keychain-profile "$NOTARY_PROFILE" --keychain "$NOTARY_KEYCHAIN"; }

# The first use of the key may ask on the screen: Always Allow lets codesign use it from then on.
cp "$work/$asset" "$work/sign-test"
sign "$work/sign-test" >"$work/sign-test.log" 2>&1 || {
    cat "$work/sign-test.log" >&2
    die "codesign cannot use the key in $SIGN_KEYCHAIN (errSecInternalComponent: the screen is locked, or macOS's question about the key was not answered with Always Allow)"
}
if [ "$NOTARIZE" != 0 ]; then
    notary history >/dev/null 2>&1 || die "notarytool cannot use the profile \"$NOTARY_PROFILE\" in $NOTARY_KEYCHAIN (stored once with \`xcrun notarytool store-credentials\`: Camstead's docs/qa/2026-10-27-mac-signing/README.md)"
fi

# Checks one signature: the team, a secure timestamp and, for code, the hardened runtime, the
# entitlements and the identifier.
check_signature() { # <path> <what: code|disk-image>
    local details
    details="$(codesign -dvv "$1" 2>&1)"
    printf '%s\n' "$details" | grep -E '^(Identifier|Authority|TeamIdentifier|Timestamp|CodeDirectory)' || true
    grep -q "^TeamIdentifier=$team$" <<< "$details" || die "$(basename "$1")'s signature's team is not $team"
    grep -q "^Timestamp=" <<< "$details" || die "$(basename "$1")'s signature has no secure timestamp"
    [ "$2" = code ] || return 0
    grep -q "^Identifier=$identifier$" <<< "$details" || die "$(basename "$1")'s signature's identifier is not $identifier"
    grep -q "flags=0x10000(runtime)" <<< "$details" || die "$(basename "$1")'s signature has no hardened runtime"
    grep -q "disable-library-validation" <<< "$(codesign -d --entitlements - "$1" 2>/dev/null)" \
        || die "$(basename "$1")'s signature does not carry zigame.entitlements"
}

# Sends one file to Apple and stops unless it is Accepted (printing the submission's log).
notarize() { # <file> <what>
    echo "== notarizing $2 (several minutes)"
    notary submit "$1" --wait 2>&1 | tee "$work/notary.log" || true
    local id
    id="$(sed -n 's/^ *id: *//p' "$work/notary.log" | tail -1)"
    if ! grep -q '^ *status: Accepted' "$work/notary.log"; then
        [ -z "$id" ] || notary log "$id" 2>&1 || true
        die "notarization of $2 failed${id:+ (submission $id)}"
    fi
    echo "== notarized $2: submission $id, Accepted"
}

# Gatekeeper's answer: must be "accepted" from a notarized Developer ID, or (NOTARIZE=0) shown.
gatekeeper() { # <what> <spctl arguments...>
    local what="$1" assessment
    shift
    assessment="$(spctl -a -vv "$@" 2>&1 || true)"
    printf '%s\n' "$assessment"
    if [ "$NOTARIZE" = 0 ]; then
        echo "== NOTARIZE=0: Gatekeeper's answer for $what above is not checked (it refuses what is not notarized)"
        return 0
    fi
    grep -q ": accepted" <<< "$assessment" || die "Gatekeeper does not accept $what (spctl $*)"
    grep -q "source=Notarized Developer ID" <<< "$assessment" || die "Gatekeeper does not see $what as notarized (spctl $*)"
}

# ── 1. The bare runtime ──────────────────────────────────────────────────────────────────
signed="$work/signed/$asset"
mkdir -p "$work/signed"
cp "$work/$asset" "$signed"
echo "== codesign $asset (hardened runtime, timestamp, $identifier, $(basename "$entitlements"))"
sign --options runtime --timestamp --identifier "$identifier" --entitlements "$entitlements" "$signed"
codesign --verify --strict --verbose=2 "$signed"
check_signature "$signed" code

# ── 2. zigame.app, written by the release's own runtime ─────────────────────────────────
# `runtimes bundle` copies the running executable into zigame.app with Info.plist (dev.zigame,
# this version), the icon and both licences (src/package/editor_downloads.zig). It runs the
# unsigned file itself, here or before (UNSIGNED_APP), so the app's program is exactly its bytes.
app="$work/bundle/zigame.app"
if [ -n "${UNSIGNED_APP:-}" ]; then
    echo "== zigame.app (made before: $UNSIGNED_APP)"
    [ -d "$UNSIGNED_APP" ] || die "no app $UNSIGNED_APP"
    mkdir -p "$work/bundle"
    ditto "$UNSIGNED_APP" "$app"
else
    echo "== zigame.app (zigame runtimes bundle)"
    "$work/$asset" runtimes bundle --out "$work/bundle" >"$work/bundle.log" 2>&1 || {
        cat "$work/bundle.log" >&2
        die "the release's $asset could not write zigame.app"
    }
fi
[ -f "$app/Contents/MacOS/zigame" ] || die "there is no zigame.app with a program in it (${UNSIGNED_APP:-\`$asset runtimes bundle\` wrote none})"
[ "$(shasum -a 256 "$app/Contents/MacOS/zigame" | cut -d' ' -f1)" = "$unsigned_sha" ] \
    || die "zigame.app's program is not the release's $asset"
[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" = "$identifier" ] \
    || die "zigame.app's bundle identifier is not $identifier"
plist_version="$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
[ "$plist_version" = "$short_version" ] || die "zigame.app says version $plist_version, the tag $tag"
echo "== codesign zigame.app (hardened runtime, timestamp, $(basename "$entitlements"))"
sign --options runtime --timestamp --entitlements "$entitlements" "$app"
codesign --verify --strict --verbose=2 "$app"
check_signature "$app" code

# ── 3. Notarize the runtime and the app together; staple the app ─────────────────────────
if [ "$NOTARIZE" != 0 ]; then
    mkdir -p "$work/submit"
    cp "$signed" "$work/submit/$asset"
    ditto "$app" "$work/submit/zigame.app"
    ditto -c -k --keepParent "$work/submit" "$work/notarize.zip"
    notarize "$work/notarize.zip" "$asset and zigame.app"
    xcrun stapler staple "$app"
    xcrun stapler validate "$app" || die "zigame.app holds no stapled ticket"
    echo "== $asset: a bare executable has nowhere to hold the ticket; Gatekeeper fetches it from Apple"
    codesign --verify --strict --check-notarization -R="notarized" --verbose=2 "$signed" \
        || die "codesign does not find Apple's notarization ticket for $asset"
    assessment="$(spctl -a -vv -t install "$signed" 2>&1 || true)"
    printf '%s\n' "$assessment"
    grep -q "source=Notarized Developer ID" <<< "$assessment" \
        || echo "sign_release: warning: spctl did not say \"Notarized Developer ID\" for $asset (above); codesign found the ticket" >&2
else
    echo "== NOTARIZE=0: nothing sent to Apple, nothing stapled"
fi
gatekeeper zigame.app -t exec "$app"

# ── 4. The .dmg: the stapled app beside /Applications, signed, notarized, stapled ────────
mkdir -p "$work/out"
"$here/make_dmg.sh" "$app" "$work/out/$dmg"
echo "== codesign $dmg (timestamp)"
sign --timestamp "$work/out/$dmg"
codesign --verify --verbose=2 "$work/out/$dmg"
check_signature "$work/out/$dmg" disk-image
if [ "$NOTARIZE" != 0 ]; then
    notarize "$work/out/$dmg" "$dmg"
    xcrun stapler staple "$work/out/$dmg"
    xcrun stapler validate "$work/out/$dmg" || die "$dmg holds no stapled ticket"
fi
gatekeeper "$dmg" -t open --context context:primary-signature "$work/out/$dmg"

# ── 5. The app for zigame's own updater: the stapled app alone, as a tarball ─────────────
# A downloaded zigame updates itself from it (docs/PACKAGING.md -> "zigame updates itself"),
# checking it the way the step above did. No AppleDouble files: macOS's tar leaves its
# metadata out; another tar has none to write.
tar_flags=()
if grep -q bsdtar <<< "$(tar --version 2>/dev/null)"; then tar_flags=(--no-mac-metadata); fi
COPYFILE_DISABLE=1 tar ${tar_flags[@]+"${tar_flags[@]}"} -czf "$work/out/$app_tar" -C "$(dirname "$app")" zigame.app
mkdir -p "$work/unpacked"
tar -xzf "$work/out/$app_tar" -C "$work/unpacked"
[ "$(ls -A "$work/unpacked")" = zigame.app ] || die "$app_tar holds more than zigame.app"
codesign --verify --strict --deep --verbose=2 "$work/unpacked/zigame.app"
gatekeeper "zigame.app from $app_tar" -t exec "$work/unpacked/zigame.app"

# ── What to upload ───────────────────────────────────────────────────────────────────────
mkdir -p "$OUT_DIR"
cp "$signed" "$OUT_DIR/$asset"
cp "$work/out/$dmg" "$OUT_DIR/$dmg"
cp "$work/out/$app_tar" "$OUT_DIR/$app_tar"
size="$(wc -c <"$OUT_DIR/$asset" | tr -d ' ')"
sha="$(shasum -a 256 "$OUT_DIR/$asset" | cut -d' ' -f1)"
rm -f "$OUT_DIR/runtimes.json"
if [ -f "$work/runtimes.json" ]; then
    jq --indent 2 --arg t "$target" --argjson size "$size" --arg sha "$sha" \
        '.targets[$t].size = $size | .targets[$t].sha256 = $sha' "$work/runtimes.json" >"$OUT_DIR/runtimes.json"
fi
if [ -f "$OUT_DIR/runtimes.json" ]; then
    (cd "$OUT_DIR" && shasum -a 256 "$asset" "$dmg" "$app_tar" runtimes.json >SHA256SUMS)
else
    (cd "$OUT_DIR" && shasum -a 256 "$asset" "$dmg" "$app_tar" >SHA256SUMS)
fi
echo
echo "signed: $OUT_DIR/$asset  ($size bytes, sha256 $sha)"
echo "        $OUT_DIR/$dmg  (zigame.app $short_version, $identifier)"
echo "        $OUT_DIR/$app_tar  (the same app, for zigame's updater)"
[ -f "$OUT_DIR/runtimes.json" ] && echo "pin:    $OUT_DIR/runtimes.json  (macos-aarch64 now names the signed runtime)"
[ "$NOTARIZE" != 0 ] || echo "NOTARIZE=0: a dry run; Gatekeeper refuses these files, do not upload them"
[ -z "$fallback" ] || loud_warning
uploads="$OUT_DIR/$asset $OUT_DIR/$dmg $OUT_DIR/$app_tar"
[ -f "$OUT_DIR/runtimes.json" ] && uploads="$uploads $OUT_DIR/runtimes.json"
echo "next:   gh release upload $tag $uploads --repo $repo --clobber"
echo "        then \`zigame runtimes pin $tag\`"
