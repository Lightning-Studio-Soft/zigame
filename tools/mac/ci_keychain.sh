#!/usr/bin/env bash
# A keychain of one GitHub run's own, which signs that release's Mac files (release.yml's `mac` job;
# docs/PACKAGING.md -> "What signs a release"):
#
#   tools/mac/ci_keychain.sh set-up    make it from the secrets below, and open it
#   tools/mac/ci_keychain.sh remove    delete it and everything it was made from, however far set-up came
#
# The six secrets are in set-up's environment, where the GitHub environment `release` puts them:
#
#   MACOS_CERT_P12         the Developer ID certificate with its key, a .p12 in base64
#   MACOS_CERT_PASSWORD    the .p12's password
#   APPLE_SIGN_IDENTITY    the identity in it that signs ("Developer ID Application: … (TEAM)")
#   ASC_KEY_P8             the App Store Connect key that Apple's notary asks for, the .p8's text
#   ASC_KEY_ID             that key's ID
#   ASC_ISSUER_ID          its issuer's ID
#
# With none of them (a fork) it makes nothing, says so in one notice and passes. With only some of
# them it fails, so a release meant to be signed is never left unsigned without a word. It writes
# `ready=true` or `ready=false` to $GITHUB_OUTPUT, and what tools/mac/sign_release.sh takes to
# $GITHUB_ENV: SIGN_KEYCHAIN, SIGN_IDENTITY, NOTARY_KEYCHAIN and NOTARY_PROFILE.
#
# No secret is printed, and none is an argument, which any process on the machine may list. The
# passwords go to `security` on its stdin (`security -i` reads commands there). notarytool alone
# leaves no choice: it takes ASC_KEY_ID and ASC_ISSUER_ID as arguments and nowhere else. They name
# the key and open nothing without it.
#
# bash 3.2, the one a Mac has. tools/mac/ci_keychain_test.sh runs it with every Apple tool a stub.
set -euo pipefail

secrets="MACOS_CERT_P12 MACOS_CERT_PASSWORD APPLE_SIGN_IDENTITY ASC_KEY_P8 ASC_KEY_ID ASC_ISSUER_ID"
profile="zigame-release"

usage() { echo "usage: tools/mac/ci_keychain.sh set-up | remove" >&2; exit 2; }
die() { echo "::error::tools/mac/ci_keychain.sh: $*" >&2; exit 1; }

: "${RUNNER_TEMP:?tools/mac/ci_keychain.sh is for a GitHub job (release.yml), which has a RUNNER_TEMP}"
folder="$RUNNER_TEMP/zigame-signing"
keychain="$folder/release.keychain-db"
certificate="$folder/certificate.p12"
notary_key="$folder/AuthKey.p8"

# $1 as one word of a `security -i` command: in double quotes, a backslash before a quote or a backslash.
word() { printf '"%s"' "$(printf '%s' "$1" | LC_ALL=C sed 's/[\\"]/\\&/g')"; }

# One `security` command that holds a password, given on stdin.
security_in() { printf '%s\n' "$1" | security -i; }

remove() {
    # It leaves the search list with this too.
    if [ -e "$keychain" ]; then security delete-keychain "$keychain" || true; fi
    rm -rf "$folder"
    [ ! -e "$folder" ] || die "$folder could not be deleted"
    echo "the run's keychain is gone"
}

set_up() {
    : "${GITHUB_ENV:?}" "${GITHUB_OUTPUT:?}"
    local name missing="" there=0
    for name in $secrets; do
        if [ -n "${!name:-}" ]; then there=$((there + 1)); else missing="$missing${missing:+, }$name"; fi
    done
    if [ "$there" = 0 ]; then
        echo "::notice title=The Mac download is not signed::The environment \`release\` has none of $missing. So this release has its Mac runtime unsigned, and no zigame-macos-aarch64.dmg or zigame-macos-aarch64.app.tar.gz (docs/PACKAGING.md -> What signs a release)."
        echo "ready=false" >> "$GITHUB_OUTPUT"
        return 0
    fi
    [ -z "$missing" ] || die "the environment \`release\` has some of the secrets that sign the Mac's files, but not $missing. Add them and run this job again (or take all six away for a release without a signed Mac download)"

    # From here on they are this shell's alone: the tools it starts do not get them. A line break at
    # the end came with the paste.
    local p12="$MACOS_CERT_P12" p8="$ASC_KEY_P8" p12_password wanted key_id issuer_id
    p12_password="$(printf '%s' "$MACOS_CERT_PASSWORD")"
    wanted="$(printf '%s' "$APPLE_SIGN_IDENTITY")"
    key_id="$(printf '%s' "$ASC_KEY_ID")"
    issuer_id="$(printf '%s' "$ASC_ISSUER_ID")"
    # shellcheck disable=SC2086 # one name per word
    unset $secrets
    # `security -i` takes one command a line: the rest of such a password would be a command to it.
    case "$p12_password" in *$'\n'*) die "MACOS_CERT_PASSWORD has a line break in it" ;; esac

    umask 077
    rm -rf "$folder"
    mkdir -p "$folder"
    trap 'rm -f "$certificate" "$notary_key"' EXIT

    # Its password is random and written nowhere: nothing opens it again once it is closed.
    local password
    password="$(openssl rand -hex 32)"
    [ -n "$password" ] || die "openssl made no random password"
    security_in "create-keychain -p $(word "$password") $(word "$keychain")" || die "the run's keychain could not be made"
    # No time limit: a keychain closes after five minutes by itself, and Apple's notary takes longer.
    security set-keychain-settings "$keychain"
    security_in "unlock-keychain -p $(word "$password") $(word "$keychain")" || die "the run's keychain could not be opened"
    # `--keychain` tells codesign where the identity is, but the certificates between it and Apple's
    # root are looked for on the user's search list (man codesign), so this one goes on it.
    local listed line
    listed=()
    while IFS= read -r line; do
        line="${line#*\"}"
        line="${line%\"*}"
        [ -z "$line" ] || listed+=("$line")
    done <<< "$(security list-keychains -d user)"
    security list-keychains -d user -s "$keychain" ${listed[@]+"${listed[@]}"}

    # The certificate, for codesign and no other program.
    printf '%s' "$p12" | base64 --decode > "$certificate" 2> /dev/null || die "MACOS_CERT_P12 is not base64"
    [ -s "$certificate" ] || die "MACOS_CERT_P12 is not base64"
    security_in "import $(word "$certificate") -k $(word "$keychain") -f pkcs12 -P $(word "$p12_password") -T /usr/bin/codesign" \
        || die "the certificate was not imported: MACOS_CERT_PASSWORD is not its password, or MACOS_CERT_P12 is not a .p12"
    rm -f "$certificate"
    # Without this macOS asks, on a screen no one sees, before codesign may use the key.
    security_in "set-key-partition-list -S apple-tool:,apple: -s -k $(word "$password") $(word "$keychain")" > /dev/null \
        || die "codesign could not be allowed to use the key"

    # By its fingerprint: a renewed certificate has the same name as the one before.
    local identities fingerprint rest identity=""
    identities="$(security find-identity -v -p codesigning "$keychain")"
    while read -r _ fingerprint rest; do
        case "$fingerprint $rest" in *"$wanted"*) ;; *) continue ;; esac
        identity="$fingerprint"
        break
    done <<< "$identities"
    if [ -z "$identity" ]; then
        # With what is wrong with each (expired, not trusted); a certificate's name is no secret.
        security find-identity -p codesigning "$keychain" || true
        die "MACOS_CERT_P12 holds no valid identity that APPLE_SIGN_IDENTITY names (above: what it holds)"
    fi

    # notarytool asks Apple whether the key is good before it stores it.
    printf '%s\n' "$p8" > "$notary_key"
    xcrun notarytool store-credentials "$profile" --key "$notary_key" --key-id "$key_id" --issuer "$issuer_id" --keychain "$keychain" \
        || die "Apple's notary does not take the key: ASC_KEY_P8, ASC_KEY_ID and ASC_ISSUER_ID have to belong together, and the key must not be revoked"
    rm -f "$notary_key"

    printf '%s\n' "SIGN_KEYCHAIN=$keychain" "SIGN_IDENTITY=$identity" "NOTARY_KEYCHAIN=$keychain" "NOTARY_PROFILE=$profile" >> "$GITHUB_ENV"
    echo "ready=true" >> "$GITHUB_OUTPUT"
    echo "a keychain of this run's own is open: codesign may use the certificate in it, and notarytool the key"
}

[ $# = 1 ] || usage
case "$1" in
    set-up) set_up ;;
    remove) remove ;;
    *) usage ;;
esac
