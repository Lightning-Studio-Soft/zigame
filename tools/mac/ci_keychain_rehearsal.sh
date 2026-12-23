#!/usr/bin/env bash
# Rehearse the signing keychain of a release on one of GitHub's Macs, without a secret: release.yml's
# `rehearsal` job, in every trial. ci_keychain_test.sh runs tools/mac/ci_keychain.sh against stubs of
# Apple's tools; here the same script meets the real `security` and `codesign`, before a tag needs it.
#
#   tools/mac/ci_keychain_rehearsal.sh
#
# It makes a certificate of the moment, with a password in which every character could be misread,
# and trusts it on this machine. A wrong password must be refused. With the right one codesign must
# be able to sign the way sign_release.sh does, without asking on a screen that no one sees. After
# `remove` nothing of the keychain may be left. Apple's notary refuses a key that is none, so an
# `xcrun` of this script's own answers for it.
#
# Only for a machine that GitHub throws away: the certificate stays trusted there. bash 3.2.
set -euo pipefail

fail() { echo "::error title=The Mac's signing keychain does not work::$*" >&2; exit 1; }
if [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ] || [ "$(uname -s)" != Darwin ]; then
    echo "tools/mac/ci_keychain_rehearsal.sh: only on one of GitHub's own Macs: it trusts a certificate made here" >&2
    exit 2
fi
here="$(cd "$(dirname "$0")" && pwd)"
work="$RUNNER_TEMP/rehearsal"
rm -rf "$work"
mkdir -p "$work/bin"
name="Developer ID Application: Rehearsal (0000000000)"
password="re\"hearsal \\ of \$HOME 'and' #1 "

echo "== a certificate of the moment, trusted on this machine"
cat > "$work/request.cnf" <<CNF
[req]
distinguished_name = names
x509_extensions = extensions
prompt = no
[names]
CN = $name
[extensions]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
# macOS's own: `security` cannot read every .p12 that a newer openssl writes.
openssl="${OPENSSL:-/usr/bin/openssl}"
"$openssl" req -x509 -newkey rsa:2048 -nodes -days 2 -config "$work/request.cnf" -keyout "$work/key.pem" -out "$work/certificate.pem"
REHEARSAL_PASSWORD="$password" "$openssl" pkcs12 -export -name "$name" -inkey "$work/key.pem" -in "$work/certificate.pem" \
    -passout env:REHEARSAL_PASSWORD -out "$work/certificate.p12"
sudo security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$work/certificate.pem"

cat > "$work/bin/xcrun" <<'XCRUN'
#!/bin/sh
[ "$1 $2 $4" = "notarytool store-credentials --key" ] && [ -s "$5" ] && echo "(the notary's part is not rehearsed)"
XCRUN
chmod +x "$work/bin/xcrun"

set_up() { # <the certificate's password>
    : > "$work/env"
    : > "$work/output"
    env PATH="$work/bin:$PATH" GITHUB_ENV="$work/env" GITHUB_OUTPUT="$work/output" \
        MACOS_CERT_P12="$(base64 < "$work/certificate.p12")" MACOS_CERT_PASSWORD="$1" APPLE_SIGN_IDENTITY="$name" \
        ASC_KEY_P8="not a key" ASC_KEY_ID=NONE ASC_ISSUER_ID=none "$here/ci_keychain.sh" set-up
}
before="$(security list-keychains -d user)"
remove() {
    "$here/ci_keychain.sh" remove
    [ ! -e "$RUNNER_TEMP/zigame-signing" ] || fail "\`remove\` left $RUNNER_TEMP/zigame-signing"
    local after line
    after="$(security list-keychains -d user)"
    ! grep -qF zigame-signing <<< "$after" || fail "\`remove\` left the keychain on the search list: $after"
    while IFS= read -r line; do
        grep -qF -- "$line" <<< "$after" || fail "the search list lost $line"
    done <<< "$before"
}

echo "== a wrong password"
if said="$(set_up "another password" 2>&1)"; then fail "a wrong password for the certificate was taken: $said"; fi
grep -qF "the certificate was not imported" <<< "$said" || fail "a wrong password stopped it somewhere else: $said"
[ ! -s "$work/env" ] || fail "a wrong password left something for the next step: $(cat "$work/env")"
remove

echo "== the right one"
set_up "$password" || fail "the keychain could not be made"
grep -qx "ready=true" "$work/output" || fail "it did not say ready=true"
while IFS= read -r line; do export "${line?}"; done < "$work/env"
security show-keychain-info "$SIGN_KEYCHAIN" || fail "the keychain is not open"
echo "== codesign, with the key in it"
cp "$(command -v ls)" "$work/program"
codesign --force --sign "$SIGN_IDENTITY" --keychain "$SIGN_KEYCHAIN" --options runtime --timestamp=none --identifier dev.zigame \
    --entitlements "$here/zigame.entitlements" "$work/program" || fail "codesign could not sign with the key"
codesign --verify --strict --verbose=2 "$work/program"
details="$(codesign -dvv "$work/program" 2>&1)"
echo "$details"
grep -qF "Authority=$name" <<< "$details" || fail "the signature is not the certificate's"
grep -qF "flags=0x10000(runtime)" <<< "$details" || fail "the signature has no hardened runtime"
remove
echo "the signing keychain works on this Mac: $(sw_vers -productVersion)"
