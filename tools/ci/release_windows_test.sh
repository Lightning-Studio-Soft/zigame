#!/usr/bin/env bash
# Tests for tools/ci/release_windows.sh, which says what of a release's Windows files is signed, whether this
# repository can, and attaches them. GitHub is a fake gh over a folder of releases
# (tools/ci/release_fake_gh.sh). What Windows makes of a signature, and signing itself, are tried on Windows
# (tools/windows/sign_rehearsal.ps1).
#
#   bash tools/ci/release_windows_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

command -v jq > /dev/null || { echo "tools/ci/release_windows_test.sh: skipped, no jq on PATH"; exit 0; }

scratch="$(mktemp -d)" || exit 2
trap 'rm -rf "${scratch:?}"' EXIT
export GH="$PWD/tools/ci/release_fake_gh.sh"
digest() { if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d' ' -f1; }

passed=0
failed=0
check() { # <name> <condition...>
    local name="$1"
    shift
    if "$@"; then passed=$((passed + 1)); else
        echo "FAIL $scene: $name"
        sed 's/^/  | /' "$log" | tail -6
        failed=$((failed + 1))
    fi
}
says() { grep -qF -- "$1" "$log"; }
program() { printf 'MZ\220\000%s' "$2" > "$1"; }                         # as a Windows program starts
installer() { printf '\320\317\021\340\241\261\032\341%s' "$2" > "$1"; } # and as an installer does

number=0
a_job() { # <name> [<folder's name>]: a release on GitHub, and the files that the runtime job handed over
    scene="$1"
    number=$((number + 1))
    at="$scratch/job$number"
    log="$at/log"
    temp="$at/${2:-temp}"
    files="$temp/windows"
    export RELEASES="$at/releases"
    release="$RELEASES/v1.1.0"
    mkdir -p "$files/zigame" "$release"
    : > "$at/output"
    program "$files/zigame-windows-x86_64.exe" "a runtime"
    program "$files/zigame/zigame.exe" "a stamped runtime"
    echo "a licence, which is no program" > "$files/zigame/LICENSE"
    echo "PK a zip" > "$files/zigame-windows-x86_64.zip"
}
run() { # <verb> <arguments and NAME=value...>
    local names=() words=() word
    for word in "${@:2}"; do case "$word" in [A-Z]*=*) names+=("$word") ;; *) words+=("$word") ;; esac done
    status=0
    env GH_TOKEN=not-a-token RUNNER_TEMP="$temp" GITHUB_REPOSITORY=o/r GITHUB_OUTPUT="$at/output" ${names[@]+"${names[@]}"} \
        bash tools/ci/release_windows.sh "$1" ${words[@]+"${words[@]}"} > "$log" 2>&1 || status=$?
}

# ── What is signed ───────────────────────────────────────────────────────────────────────
a_job "the files of a release"
installer "$files/zigame-windows-x86_64.msi" "an installer"
run programs "$files"
check "the programs and the installer are named" [ "$status" = 0 -a "$(paste -sd' ' "$log")" = "zigame-windows-x86_64.exe zigame-windows-x86_64.msi zigame/zigame.exe" ]

a_job "a new library in the download"
program "$files/zigame/new.dll" "a library"
run programs "$files"
check "stops the run" [ "$status" = 1 ]
check "and is named, with where to name it" says "::error title=A program in the Windows files is not on the list of what is signed::zigame/new.dll. Name it in tools/windows/signed.txt"

a_job "a new program under another kind of name"
program "$files/zigame/helper.bin" "a program"
run programs "$files"
check "stops the run too" [ "$status" = 1 ]
check "by what it is" says "zigame/helper.bin"

# Its first two bytes make a Windows program. The two after them are 90 00 in most, and any in the rest.
for bytes in '\000\000' '\001\000' '\120\000' ''; do
    a_job "a program that starts with MZ and then $bytes"
    printf "MZ$bytes" > "$files/zigame/odd.exe"
    run programs "$files"
    check "is a program" [ "$status" = 1 ]
    check "and is named" says "zigame/odd.exe"
done
for bytes in 'M' 'ZM\220\000' '\177ELF'; do
    a_job "a file that starts with $bytes"
    printf "$bytes" > "$files/zigame/odd"
    run programs "$files"
    check "is none" [ "$status" = 0 ]
done

a_job "somebody else's library, which comes signed"
program "$files/zigame/theirs.dll" "a library"
printf '%s\r\n' "zigame-windows-x86_64.exe" "zigame/zigame.exe" "zigame/theirs.dll by Somebody Else" > "$at/list"
printf 'zigame-windows-x86_64.msi' >> "$at/list"
run programs "$files" SIGNED_LIST="$at/list"
check "is known, and not signed again" [ "$status" = 0 -a "$(paste -sd' ' "$log")" = "zigame-windows-x86_64.exe zigame/zigame.exe" ]
installer "$files/zigame-windows-x86_64.msi" "an installer"
run programs "$files" SIGNED_LIST="$at/list"
check "the list's last line counts without a line break" says zigame-windows-x86_64.msi

a_job "no program at all"
rm "${files:?}/zigame-windows-x86_64.exe" "${files:?}/zigame/zigame.exe"
run programs "$files"
check "is a failure" [ "$status" = 1 ]
run programs "$at/nowhere"
check "and so is no folder" [ "$status" = 1 ]

# ── The installer, out of what its job handed over ───────────────────────────────────────
came() { from="$temp/msi"; mkdir -p "$from"; installer "$from/zigame-windows-x86_64.msi" "an installer"; }
a_job "an installer that came alone"
came
run installer "$from" "$files"
check "is taken" [ "$status" = 0 -a -s "$files/zigame-windows-x86_64.msi" -a ! -e "$from/zigame-windows-x86_64.msi" ]
run installer "$from" "$files"
check "once" [ "$status" = 1 ]
came
run installer "$from" "$files"
check "and never over another" [ "$status" = 1 ]
check "which it says" says "there is one in $files already"
for beside in zigame-windows-x86_64.exe zigame/zigame.exe zigame-windows-x86_64.zip .hidden "a note"; do
    a_job "an installer that came with $beside"
    came
    mkdir -p "$(dirname "$from/$beside")"
    program "$from/$beside" "another program"
    run installer "$from" "$files"
    check "stops the run" [ "$status" = 1 ]
    check "which names it" says "it handed over: "
    check "by its name" says "$beside"
    check "the real runtime stays" [ "$(cat "$files/zigame-windows-x86_64.exe")" = "$(program /dev/stdout "a runtime")" -a ! -e "$files/zigame-windows-x86_64.msi" ]
done
a_job "another file in the installer's place"
mkdir -p "$temp/msi"
program "$temp/msi/zigame-windows-x86_64.exe" "another program"
run installer "$temp/msi" "$files"
check "stops the run" [ "$status" = 1 ]
rm "${temp:?}/msi/zigame-windows-x86_64.exe"
mkdir "$temp/msi/zigame-windows-x86_64.msi"
run installer "$temp/msi" "$files"
check "and so does a folder of its name" [ "$status" = 1 ]
run installer "$at/nowhere" "$files"
check "and nothing at all" [ "$status" = 1 ]
check "with a reason" says "::error title=The installer is not taken over::"

# ── Whether it can be signed ─────────────────────────────────────────────────────────────
variables=(AZURE_CLIENT_ID=client AZURE_TENANT_ID=tenant WINDOWS_SIGNING_ENDPOINT=https://weu.codesigning.azure.net
    WINDOWS_SIGNING_ACCOUNT=account WINDOWS_SIGNING_PROFILE=profile "WINDOWS_SIGNING_PUBLISHER=A Studio LLC")
a_job "a repository with the variables"
run ready "$files" "${variables[@]}"
check "it signs" [ "$status" = 0 -a "$(head -1 "$at/output")" = "ready=true" ]
check "both programs, by their whole paths" [ "$(sed -n 's/^files=//p' "$at/output")" = "$files/zigame-windows-x86_64.exe,$files/zigame/zigame.exe" ]
check "the zip of the unsigned ones is gone" [ ! -e "$files/zigame-windows-x86_64.zip" ]

a_job "a repository without them, as a fork"
run ready "$files"
check "it passes" [ "$status" = 0 -a "$(cat "$at/output")" = "ready=false" ]
check "with one notice" [ "$(grep -c '^::' "$log")" = 1 ]
check "that says what is missing" says "::notice title=The Windows files are not signed::The repository has none of the variables AZURE_CLIENT_ID, AZURE_TENANT_ID, WINDOWS_SIGNING_ENDPOINT, WINDOWS_SIGNING_ACCOUNT, WINDOWS_SIGNING_PROFILE, WINDOWS_SIGNING_PUBLISHER."
check "the zip stays" [ -e "$files/zigame-windows-x86_64.zip" ]

for left_out in "${variables[@]%%=*}"; do
    a_job "a repository that lacks $left_out"
    some=()
    for variable in "${variables[@]}"; do [ "${variable%%=*}" = "$left_out" ] || some+=("$variable"); done
    run ready "$files" "${some[@]}"
    check "is not taken for one that signs nothing" [ "$status" = 1 -a ! -s "$at/output" ]
    check "and it says which" says "but not $left_out."
done

a_job "an endpoint that is none"
for endpoint in http://weu.codesigning.azure.net https://example.com https://weu.codesigning.azure.net.example.com; do
    run ready "$files" "${variables[@]}" WINDOWS_SIGNING_ENDPOINT="$endpoint"
    check "$endpoint is refused" [ "$status" = 1 -a ! -s "$at/output" ]
done
run ready "$files" "${variables[@]}" WINDOWS_SIGNING_PUBLISHER=$'A Studio\nfiles=x'
check "and so is a variable with a line break in it" [ "$status" = 1 -a ! -s "$at/output" ]

a_job "a new library, and the variables"
program "$files/zigame/new.dll" "a library"
run ready "$files" "${variables[@]}"
check "nothing is signed" [ "$status" = 1 -a ! -s "$at/output" ]

# ── Attached ─────────────────────────────────────────────────────────────────────────────
entry() { echo "{\"target\":\"windows-x86_64\",\"asset\":\"zigame-windows-x86_64.exe\",\"size\":$(wc -c < "$1" | tr -d '[:space:]'),\"sha256\":\"$(digest "$1")\"}"; }
pinned() { cat "$temp/pin/windows-x86_64.json" 2> /dev/null; }
sums() { cat "$temp/sums/sums-windows-x86_64.txt" 2> /dev/null; }
nothing_named() {
    check "the step fails" [ "$status" = 1 ]
    check "no pin entry" [ ! -e "$temp/pin/windows-x86_64.json" ]
    check "no digests for the update list" [ ! -e "$temp/sums/sums-windows-x86_64.txt" ]
}
three="zigame-windows-x86_64.exe zigame-windows-x86_64.zip zigame-windows-x86_64.msi"

# A Windows runner's RUNNER_TEMP has backslashes, and sha256sum marks a name that has one.
for folder in temp 'D:\a\_temp'; do
    a_job "signed files under $folder" "$folder"
    installer "$files/zigame-windows-x86_64.msi" "an installer"
    echo "a pin of the first time" > "$release/runtimes.json"
    run attach v1.1.0 "$files" PUBLISH=true SIGNED=true
    check "the step passes" [ "$status" = 0 ]
    check "the release has the three files, and no older pin" [ "$(cd "$release" && echo *)" = "zigame-windows-x86_64.exe zigame-windows-x86_64.msi zigame-windows-x86_64.zip" ]
    check "the pin names the runtime" [ "$(pinned)" = "$(entry "$files/zigame-windows-x86_64.exe")" ]
    check "which is what the release has" [ "$(jq -r .sha256 <<< "$(pinned)")" = "$(digest "$release/zigame-windows-x86_64.exe")" ]
    check "each file's digest is written down" [ "$(sums)" = "$(for name in $three; do echo "$(digest "$files/$name")  $name"; done)" ]
    check "the log says that they are signed" says "on v1.1.0, signed: $three"
done

a_job "no installer"
installer "$release/zigame-windows-x86_64.msi" "one of the first time"
run attach v1.1.0 "$files" PUBLISH=true SIGNED=false
check "the other two are attached, and one of an earlier try goes" [ "$status" = 0 -a "$(cd "$release" && echo *)" = "zigame-windows-x86_64.exe zigame-windows-x86_64.zip" ]
check "the log says that they are not signed" says "on v1.1.0, unsigned: "

for publish in PUBLISH=false PUBLISH= NOTHING=said; do
    a_job "a trial ($publish)"
    run attach trial "$files" "$publish"
    check "writes down what they are" [ "$status" = 0 -a "$(pinned)" = "$(entry "$files/zigame-windows-x86_64.exe")" -a -n "$(sums)" ]
    check "and asks GitHub nothing" [ ! -e "$RELEASES/calls.log" ]
done

for name in zigame-windows-x86_64.exe zigame-windows-x86_64.zip; do
    a_job "$name is missing"
    rm "${files:?}/${name:?}"
    run attach v1.1.0 "$files" PUBLISH=true
    nothing_named
    check "nothing is attached" [ -z "$(ls -A "$release")" ]
    check "it names the file" says "there is no $name in"
done

a_job "a finished release"
echo "a signed list" > "$release/zigame-update.json"
echo "the runtime that the list's release has" > "$release/zigame-windows-x86_64.exe"
run attach v1.1.0 "$files" PUBLISH=true
nothing_named
check "it is left as it is" grep -qxF "the runtime that the list's release has" "$release/zigame-windows-x86_64.exe"
check "it says why" says "v1.1.0 already has its signed update list: this release is finished"

for fails in "release view" upload; do
    a_job "GitHub fails at $fails"
    mkdir -p "$temp/pin" "$temp/sums"
    echo "an entry of an earlier try" > "$temp/pin/windows-x86_64.json"
    echo "a digest of an earlier try" > "$temp/sums/sums-windows-x86_64.txt"
    run attach v1.1.0 "$files" PUBLISH=true GH_FAILS="$fails"
    nothing_named
done

a_job "a wrong call"
run sign "$files"
check "is refused" [ "$status" = 2 ]

echo "tools/ci/release_windows_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
