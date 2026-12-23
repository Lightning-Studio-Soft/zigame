#!/usr/bin/env bash
# Tests tools/mac/ci_keychain.sh, and its rehearsal on GitHub's Macs, on any machine. PATH holds
# stubs of Apple's tools and wrappers of the few others the scripts start, and nothing else: nothing
# here touches a keychain, a real certificate or the network. Each stub and wrapper notes the arguments
# and the environment it was started with, which is where another process could read a secret.
#
#   tools/mac/ci_keychain_test.sh          prints one line per case, exits 0 when all pass
#
# The stubs' bodies are single-quoted on purpose: they expand when a stub runs.
# shellcheck disable=SC2016
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
failures=0
cases=0

# ── Stubs ────────────────────────────────────────────────────────────────────────────────
stubs="$root/stubs"
mkdir -p "$stubs"
seen='{ printf "%s" "${0##*/}"; printf " [%s]" "$@"; echo; } >>"$CALLS"; env >>"$ENVS"'
stub() { printf '#!%s\n%s\n%s\n' "$BASH" "$seen" "$2" >"$stubs/$1"; chmod +x "$stubs/$1"; }
# The real tool gets the real PATH back: on some machines it is a script that looks there itself.
for tool in base64 sed rm mkdir; do
    stub "$tool" "PATH=$(printf %q "$PATH"); exec $tool \"\$@\""
done
ln -s "$BASH" "$stubs/bash"
for tool in cat env stat chmod ls dirname grep cp; do ln -s "$(command -v "$tool")" "$stubs/$tool"; done

stub openssl 'case "$1" in
    rand)
        [ "$*" = "rand -hex 32" ] || exit 2
        random="$RANDOM$RANDOM$RANDOM-of-this-run"
        printf "%s" "$random" >"$STATE/random"
        echo "$random" ;;
    req | pkcs12) # the certificate of a rehearsal
        for ((i = 1; i < $#; i++)); do
            case "${!i}" in -out | -keyout) next=$((i + 1)); echo "made by openssl $1" >"${!next}" ;; esac
        done
        [ "$1" = req ] || printf "%s" "$REHEARSAL_PASSWORD" >"$STATE/p12-password" ;;
    *) exit 2 ;;
esac'

# `security -i` reads one command a line and splits it as Apple's does (split_line in
# SecurityTool's security.c): a word in quotes ends at the same quote, and a backslash takes the
# next character as it is. A command in it is run by this same stub.
stub security '
if [ "$1" = -i ]; then
    result=0
    while IFS= read -r line; do
        words=(); word=""; in=""; escaped=""; quote=""; i=0
        while [ $i -lt ${#line} ]; do
            c="${line:$i:1}"; i=$((i + 1))
            if [ -n "$escaped" ]; then word="$word$c"; escaped=""; continue; fi
            if [ -z "$in" ]; then
                case "$c" in " ") continue ;; "\"" | "'"'"'") in=1; quote="$c"; continue ;; *) in=1; quote="" ;; esac
            fi
            if [ "$c" = "\\" ]; then escaped=1; continue; fi
            if { [ -n "$quote" ] && [ "$c" = "$quote" ]; } || { [ -z "$quote" ] && [ "$c" = " " ]; }; then
                words+=("$word"); word=""; in=""; continue
            fi
            word="$word$c"
        done
        [ -z "$in" ] || words+=("$word")
        result=0
        FROM_STDIN=1 CALLS=/dev/null ENVS=/dev/null "$0" "${words[@]}" || result=$?
        [ "$result" = 0 ] || echo "${words[0]}: returned $result" >&2
    done
    exit "$result"
fi
command="$1"; shift
printf "%s\n" "$command $*" >>"$STATE/commands"
password=""; keychain="${!#}"; arguments=("$@")
option() { # the value after <option> among the arguments
    local i
    for ((i = 0; i < ${#arguments[@]} - 1; i++)); do
        if [ "${arguments[$i]}" = "$1" ]; then printf "%s" "${arguments[$((i + 1))]}"; return; fi
    done
}
opens() { # <password>: is it the keychain own?
    [ "$1" = "$(cat "$STATE/random")" ] || { echo "security: The user name or passphrase you entered is not correct." >&2; exit 51; }
}
case "$command" in
    create-keychain)
        [ ! -e "$keychain" ] || { echo "security: SecKeychainCreate $keychain: A keychain with the same name already exists." >&2; exit 48; }
        opens "$(option -p)"
        : >"$keychain" ;;
    set-keychain-settings) [ $# = 1 ] && echo "no time limit" >"$STATE/settings" ;;
    unlock-keychain) opens "$(option -p)"; echo open >"$STATE/open" ;;
    list-keychains)
        if [ "$3" = -s ]; then shift 3; printf "%s\n" "$@" >"$STATE/list"; else while IFS= read -r line; do echo "    \"$line\""; done <"$STATE/list"; fi ;;
    import)
        [ -e "$(option -k)" ] || { echo "security: SecKeychainOpen: no such keychain" >&2; exit 50; }
        cat "$1" >"$STATE/imported"
        stat -c %a "$1" >"$STATE/mode" 2>/dev/null || stat -f %Lp "$1" >"$STATE/mode"
        if [ "$(option -P)" != "${P12_PASSWORD-$(cat "$STATE/p12-password")}" ] && [ -z "${ANY_PASSWORD:-}" ]; then
            echo "security: SecKeychainItemImport: MAC verification failed during PKCS12 import (wrong password?)" >&2; exit 1
        fi
        option -T >"$STATE/trusted-program"
        echo "1 identity imported." ;;
    set-key-partition-list)
        opens "$(option -k)"
        option -S >"$STATE/partitions"
        echo "keychain: \"$keychain\""; echo "    0x00000001 <blob>=\"what every item in it is\"" ;;
    find-identity)
        [ -s "$STATE/trusted-program" ] || { echo "     0 valid identities found"; exit 0; }
        if [ "$1" = -v ]; then printf "%s\n" "$IDENTITIES"; else echo "  1) 9999 \"Developer ID Application: It Ran Out (TEAM000000)\" (CSSMERR_TP_CERT_EXPIRED)"; fi
        echo "     1 valid identities found" ;;
    delete-keychain) # it goes from the search list too
        rm "$keychain"
        if [ -z "${STAYS_LISTED:-}" ]; then left="$(grep -vxF "$keychain" "$STATE/list")" || true; printf "%s\n" "$left" >"$STATE/list"; fi
        echo "deleted" >>"$STATE/deleted" ;;
    show-keychain-info) [ -s "$STATE/open" ] ;;
    add-trusted-cert) [ -s "$keychain" ] && echo "$*" >"$STATE/trusted-certificate" ;;
    *) echo "security: unknown command \"$command\"" >&2; exit 1 ;;
esac'

# notarytool asks Apple about the key before it stores it.
stub xcrun '[ "$1 $2" = "notarytool store-credentials" ] || { echo "xcrun stub: $*" >&2; exit 2; }
ls "$RUNNER_TEMP/zigame-signing" >"$STATE/files-then"
for ((i = 1; i <= $#; i++)); do
    if [ "${!i}" = --key ]; then i=$((i + 1)); cat "${!i}" >"$STATE/notary-key"; fi
done
echo "Validating your credentials..."
if [ -n "${NOTARY_REFUSES:-}" ]; then echo "Error: HTTP status code: 401. Unauthenticated. Request is missing or has invalid authentication credentials." >&2; exit 69; fi
echo "Success. Credentials validated."
echo "$3" >"$STATE/profile"'

# What only the rehearsal starts. codesign without leave to use the key asks for it on the screen.
stub uname 'echo Darwin'
stub sw_vers 'echo 26.1'
stub sudo '"$@"'
stub codesign 'case "$1" in
    --force) [ -s "$STATE/partitions" ] && [ -z "${CODESIGN_ASKS:-}" ] || { echo "${!#}: errSecInternalComponent" >&2; exit 1; } ;;
    -dvv) printf "%s\n" "CodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1+7" "Authority=Developer ID Application: Rehearsal (0000000000)" >&2 ;;
esac'

# ── What the environment `release` holds ─────────────────────────────────────────────────
certificate='a certificate with its key'
p12="$(printf '%s' "$certificate" | base64)"
# Each character that a shell or `security -i` could take for something else.
p12_password='pa ss"w\ord $(id) `id` '"'"'q'"'"' %s \\ #'
notary_key=$'-----BEGIN TEST KEY-----\nMIGTnotAkeyLineOne\nMIGTnotAkeyLineTwo\n-----END TEST KEY-----'
name="Developer ID Application: A Studio (TEAM000000)"
identities='  1) AAAA1111 "Developer ID Application: Another Studio (TEAM111111)"
  2) BBBB2222 "Developer ID Application: A Studio (TEAM000000)"
  3) CCCC3333 "Developer ID Application: A Studio (TEAM000000)"'
every=("MACOS_CERT_P12=$p12" "MACOS_CERT_PASSWORD=$p12_password" "APPLE_SIGN_IDENTITY=$name"
    "ASC_KEY_P8=$notary_key" ASC_KEY_ID=KEY1234567 ASC_ISSUER_ID=0000-issuer)

# A machine of its own for each case, with a login keychain on its search list.
machine() {
    out="$root/case$cases"
    mkdir -p "$out/temp" "$out/state" "$out/home"
    printf '%s\n' "/Users/runner/Library/Keychains/login.keychain-db" >"$out/state/list"
    : >"$out/env"
    : >"$out/output"
    log="$out/log"
    : >"$log"
    folder="$out/temp/zigame-signing"
}

# Runs the script as a job's step does; sets $status and adds to $log.
script() { # <set-up|remove> <env assignments...>
    local verb="$1"
    shift
    status=0
    env -i PATH="$stubs" HOME="$out/home" CALLS="$out/calls" ENVS="$out/envs" STATE="$out/state" \
        P12_PASSWORD="$p12_password" IDENTITIES="$identities" \
        RUNNER_TEMP="$out/temp" GITHUB_ENV="$out/env" GITHUB_OUTPUT="$out/output" "$@" \
        "$here/ci_keychain.sh" "$verb" >>"$log" 2>&1 || status=$?
}

check() { # <name> <condition...>
    local what="$1"
    shift
    if ! "$@"; then
        echo "  FAIL: $what" >&2
        failed=1
    fi
}

has() { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
lacks() { [ ! -f "$1" ] || ! grep -qF -- "$2" "$1"; }

# No secret in the log, in what a later step gets, or in the arguments and the environment of any
# program the script started. (The stubs are told the .p12's password under a name of their own.)
nothing_leaks() {
    local file secret random=""
    [ ! -f "$out/state/random" ] || random="$(cat "$out/state/random")"
    if [ -f "$out/envs" ]; then grep -v '^P12_PASSWORD=' "$out/envs" >"$out/envs.given" || true; fi
    for file in log env output calls envs.given; do
        for secret in "$p12" "$p12_password" MIGTnotAkeyLineOne MIGTnotAkeyLineTwo ${random:+"$random"}; do
            check "$file holds no secret" lacks "$out/$file" "$secret"
        done
    done
    # A certificate or key file never outlives set-up, however it ended.
    check "the .p12 is gone" [ ! -e "$folder/certificate.p12" ]
    check "the .p8 is gone" [ ! -e "$folder/AuthKey.p8" ]
}

# Nothing that a next step would take for a keychain that can sign.
nothing_to_sign_with() {
    check "it fails" [ "$status" = 1 ]
    check "the next step gets no keychain" [ ! -s "$out/env" ]
    check "it does not say ready=true" lacks "$out/output" "ready=true"
}

case_() { # <name> <function>
    cases=$((cases + 1))
    failed=0
    machine
    "$2"
    if [ "$failed" = 0 ]; then
        echo "ok   $1"
    else
        echo "FAIL $1 (log: below)"
        sed 's/^/     | /' "$log" | tail -30
        failures=$((failures + 1))
    fi
}

# ── Cases ────────────────────────────────────────────────────────────────────────────────
every_secret() {
    script set-up "${every[@]}"
    check "exits 0" [ "$status" = 0 ]
    check "says ready=true" [ "$(cat "$out/output")" = "ready=true" ]
    check "the next step gets the keychain, the identity's fingerprint and the notary's profile" [ "$(cat "$out/env")" = \
        "SIGN_KEYCHAIN=$folder/release.keychain-db"$'\n'"SIGN_IDENTITY=BBBB2222"$'\n'"NOTARY_KEYCHAIN=$folder/release.keychain-db"$'\n'"NOTARY_PROFILE=zigame-release" ]
    check "the keychain is there" [ -e "$folder/release.keychain-db" ]
    check "it is open" has "$out/state/open" open
    check "it does not close by itself" has "$out/state/settings" "no time limit"
    check "it is first on the search list, before what was there" [ "$(cat "$out/state/list" 2>/dev/null)" = \
        "$folder/release.keychain-db"$'\n'"/Users/runner/Library/Keychains/login.keychain-db" ]
    check "the certificate went in as it was" [ "$(cat "$out/state/imported" 2>/dev/null)" = "$certificate" ]
    check "only this user could read its file" has "$out/state/mode" 600
    check "codesign alone may use the key" [ "$(cat "$out/state/trusted-program" 2>/dev/null)" = /usr/bin/codesign ]
    check "no program may use it unasked" lacks "$out/state/commands" " -A"
    check "codesign is not asked about it on the screen" has "$out/state/partitions" "apple-tool:,apple:"
    check "the .p12 was gone before anything else ran" [ "$(cat "$out/state/files-then" 2>/dev/null)" = "AuthKey.p8"$'\n'"release.keychain-db" ]
    check "notarytool read the key's text" [ "$(cat "$out/state/notary-key" 2>/dev/null)" = "$notary_key" ]
    check "its profile is in this keychain" has "$out/calls" "[store-credentials] [zigame-release] [--key] [$folder/AuthKey.p8] [--key-id] [KEY1234567] [--issuer] [0000-issuer] [--keychain] [$folder/release.keychain-db]"
    nothing_leaks
}

pasted_with_a_line_break() {
    script set-up "MACOS_CERT_P12=$p12"$'\n' "MACOS_CERT_PASSWORD=$p12_password"$'\n' "APPLE_SIGN_IDENTITY=$name"$'\n' \
        "ASC_KEY_P8=$notary_key"$'\n' ASC_KEY_ID=KEY1234567$'\n' ASC_ISSUER_ID=0000-issuer$'\n'
    check "exits 0" [ "$status" = 0 ]
    check "says ready=true" has "$out/output" "ready=true"
    check "notarytool gets the bare names" has "$out/calls" "[--key-id] [KEY1234567] [--issuer] [0000-issuer]"
    nothing_leaks
}

no_secret() {
    script set-up
    check "exits 0" [ "$status" = 0 ]
    check "says ready=false" [ "$(cat "$out/output")" = "ready=false" ]
    check "one notice" [ "$(grep -c '^::' "$log")" = 1 ]
    check "a notice, not a warning or an error" has "$log" "::notice"
    for name_ in MACOS_CERT_P12 MACOS_CERT_PASSWORD APPLE_SIGN_IDENTITY ASC_KEY_P8 ASC_KEY_ID ASC_ISSUER_ID; do
        check "it names $name_" has "$log" "$name_"
    done
    check "it says what the release lacks" has "$log" "zigame-macos-aarch64.dmg"
    check "nothing is made" [ ! -e "$folder" ]
    check "no keychain tool runs" lacks "$out/calls" security
    script remove
    check "remove has nothing to do and passes" [ "$status" = 0 ]
}

some_secrets() {
    script set-up "MACOS_CERT_P12=$p12" "MACOS_CERT_PASSWORD=$p12_password" "APPLE_SIGN_IDENTITY=$name" "ASC_KEY_P8=$notary_key" ASC_KEY_ID=
    nothing_to_sign_with
    check "it names the two that are missing" has "$log" "but not ASC_KEY_ID, ASC_ISSUER_ID."
    check "nothing is made" [ ! -e "$folder" ]
    nothing_leaks
}

a_wrong_password() {
    script set-up "${every[@]}" MACOS_CERT_PASSWORD=wrong-one
    nothing_to_sign_with
    check "it says which secret to look at" has "$log" "::error::tools/mac/ci_keychain.sh: the certificate was not imported: MACOS_CERT_PASSWORD is not its password"
    check "nor the wrong password" lacks "$log" wrong-one
    check "notarytool never ran" lacks "$out/calls" notarytool
    nothing_leaks
    script remove
    check "remove passes" [ "$status" = 0 ]
    check "the keychain is deleted, which takes it off the search list" has "$out/state/deleted" deleted
    check "nothing is left of it" [ ! -e "$folder" ]
}

a_password_of_two_lines() {
    # `security -i` would read its second line as a command.
    script set-up "${every[@]}" MACOS_CERT_PASSWORD=$'one\ndelete-keychain /Users/runner/Library/Keychains/login.keychain-db'
    nothing_to_sign_with
    check "it says why" has "$log" "MACOS_CERT_PASSWORD has a line break in it"
    check "no keychain tool runs" lacks "$out/calls" security
}

not_base64() {
    script set-up "${every[@]}" "MACOS_CERT_P12=%%% not base64 %%%"
    nothing_to_sign_with
    check "it says so" has "$log" "MACOS_CERT_P12 is not base64"
    nothing_leaks
}

no_such_identity() {
    script set-up "${every[@]}" "APPLE_SIGN_IDENTITY=Developer ID Application: Nobody (TEAM222222)"
    nothing_to_sign_with
    check "it says what is wrong" has "$log" "holds no valid identity that APPLE_SIGN_IDENTITY names"
    check "it lists what the certificate is, with why it is not valid" has "$log" "CSSMERR_TP_CERT_EXPIRED"
    check "notarytool never ran" lacks "$out/calls" notarytool
    nothing_leaks
}

apple_refuses_the_key() {
    script set-up "${every[@]}" NOTARY_REFUSES=1
    nothing_to_sign_with
    check "Apple's answer is shown" has "$log" "HTTP status code: 401"
    check "it says which secrets to look at" has "$log" "ASC_KEY_P8, ASC_KEY_ID and ASC_ISSUER_ID have to belong together"
    nothing_leaks
    script remove
    check "nothing is left" [ ! -e "$folder" ]
}

remove_after_signing() {
    script set-up "${every[@]}"
    script remove
    check "exits 0" [ "$status" = 0 ]
    check "the keychain was deleted" has "$out/state/deleted" deleted
    check "nothing is left" [ ! -e "$folder" ]
    script remove
    check "a second time is no failure" [ "$status" = 0 ]
    nothing_leaks
}

a_machine_used_twice() {
    # A runner of one's own keeps RUNNER_TEMP's folder from a run that was killed.
    mkdir -p "$folder"
    echo "an old run's" >"$folder/certificate.p12"
    script set-up "${every[@]}"
    check "exits 0" [ "$status" = 0 ]
    check "says ready=true" has "$out/output" "ready=true"
    nothing_leaks
}

outside_github() {
    status=0
    env -i PATH="$stubs" CALLS="$out/calls" ENVS="$out/envs" STATE="$out/state" "${every[@]}" "$here/ci_keychain.sh" set-up >"$log" 2>&1 || status=$?
    check "it stops" [ "$status" != 0 ]
    check "it says where it runs" has "$log" "RUNNER_TEMP"
    check "it touched no keychain" lacks "$out/calls" security
    script sign
    check "another word is refused" [ "$status" = 2 ]
}

# Runs the rehearsal as its job does; sets $status and adds to $log.
rehearse() { # <env assignments...>
    status=0
    env -i PATH="$stubs" HOME="$out/home" CALLS="$out/calls" ENVS="$out/envs" STATE="$out/state" RUNNER_TEMP="$out/temp" \
        IDENTITIES='  1) DDDD4444 "Developer ID Application: Rehearsal (0000000000)"' OPENSSL="$stubs/openssl" "$@" \
        "$here/ci_keychain_rehearsal.sh" >>"$log" 2>&1 || status=$?
}

a_rehearsal() {
    rehearse RUNNER_ENVIRONMENT=github-hosted
    check "exits 0" [ "$status" = 0 ]
    check "it trusts the certificate it made" has "$out/state/trusted-certificate" "$out/temp/rehearsal/certificate.pem"
    check "codesign signs as sign_release.sh does" has "$out/calls" \
        "codesign [--force] [--sign] [DDDD4444] [--keychain] [$folder/release.keychain-db] [--options] [runtime]"
    check "it made two keychains and deleted both" [ "$(grep -c deleted "$out/state/deleted")" = 2 ]
    check "the search list is what it was" [ "$(cat "$out/state/list")" = "/Users/runner/Library/Keychains/login.keychain-db" ]
}

a_rehearsal_goes_wrong() {
    local wrong
    for wrong in "ANY_PASSWORD=a wrong password for the certificate was taken" "CODESIGN_ASKS=codesign could not sign with the key" \
        "STAYS_LISTED=\`remove\` left the keychain on the search list"; do
        rm -rf "$out"
        machine
        rehearse RUNNER_ENVIRONMENT=github-hosted "${wrong%%=*}=1"
        check "${wrong%%=*}: it fails" [ "$status" = 1 ]
        check "${wrong%%=*}: it says why" has "$log" "::error title=The Mac's signing keychain does not work::${wrong#*=}"
    done
}

a_rehearsal_elsewhere() {
    rehearse
    check "it refuses" [ "$status" = 2 ]
    rehearse RUNNER_ENVIRONMENT=self-hosted
    check "a runner of one's own too" [ "$status" = 2 ]
    check "it made and trusted nothing" lacks "$out/calls" security
    check "nor a folder" [ ! -e "$out/temp/rehearsal" ]
}

case_ "all six secrets: an open keychain with the certificate for codesign and the notary's profile, and no secret left behind" every_secret
case_ "secrets pasted with a line break at the end work" pasted_with_a_line_break
case_ "no secret: one notice names the six, nothing is made, the step passes" no_secret
case_ "some of the secrets: it stops and names the others" some_secrets
case_ "a wrong password for the certificate: it stops, and remove deletes the keychain" a_wrong_password
case_ "a password of two lines is refused before it reaches security" a_password_of_two_lines
case_ "a certificate that is not base64" not_base64
case_ "a certificate without the identity that signs, or past its end" no_such_identity
case_ "Apple's notary refuses the key: it stops, and remove deletes the keychain" apple_refuses_the_key
case_ "remove deletes the keychain and its folder, and may run again" remove_after_signing
case_ "what a killed run left is cleared first" a_machine_used_twice
case_ "outside a GitHub job it stops" outside_github
case_ "the rehearsal makes a keychain from a certificate of the moment, signs with it and removes it" a_rehearsal
case_ "the rehearsal fails when a wrong password is taken, codesign has to ask, or the keychain stays listed" a_rehearsal_goes_wrong
case_ "the rehearsal trusts no certificate anywhere but on GitHub's own Macs" a_rehearsal_elsewhere

echo "$((cases - failures))/$cases passed"
[ "$failures" = 0 ]
