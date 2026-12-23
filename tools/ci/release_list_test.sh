#!/usr/bin/env bash
# Tests for tools/ci/release_list.sh, which gathers, signs and attaches a release's update list.
# GitHub is a fake gh over a folder of releases (tools/ci/release_fake_gh.sh), and the zigame that
# signs is a script which writes the list the way `zigame update sign` does (that has its own tests,
# src/package/update_engine_publish_tests.zig). No key is one, and nothing reaches the network.
#
#   bash tools/ci/release_list_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

command -v jq > /dev/null || { echo "tools/ci/release_list_test.sh: skipped, no jq on PATH"; exit 0; }
command -v sha256sum > /dev/null || { echo "tools/ci/release_list_test.sh: skipped, no sha256sum on PATH"; exit 0; }

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export GH="$PWD/tools/ci/release_fake_gh.sh"
script="$PWD/tools/ci/release_list.sh"

passed=0
failed=0
check() { # <name> <condition...>
    local name="$1"
    shift
    if "$@"; then passed=$((passed + 1)); else
        echo "FAIL $scene: $name"
        sed 's/^/  | /' "$log" | tail -8
        failed=$((failed + 1))
    fi
}
has() { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
lacks() { [ ! -f "$1" ] || ! grep -qF -- "$2" "$1"; }

key='{"zigame_update_key":1,"algorithm":"ed25519","seed":"not a key"}'
token=not-a-token
number=0

# A run that made every file of release <tag>, in a scratch folder of its own: the release on
# GitHub, the digests its jobs wrote down, and the zigame that signs.
a_run() { # <name> <tag>
    scene="$1" tag="$2"
    number=$((number + 1))
    at="$scratch/run$number"
    temp="$at/temp" notes="$at/notes" release="$at/releases/$tag"
    log="$at/log"
    mkdir -p "$temp/update/sums" "$notes" "$release"
    export RELEASES="$at/releases"
    : > "$log"
    : > "$at/output"
    local name
    for name in zigame-windows-x86_64.zip zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz zigame-macos-aarch64.app.tar.gz; do
        echo "the bytes of $name" > "$release/$name"
    done
    case "$tag" in *-*) ;; *) echo "the bytes of the msi" > "$release/zigame-windows-x86_64.msi" ;; esac
    # It notes what it was given, and lists what is in the folder.
    cat > "$release/zigame-linux-x86_64" << EOF
#!$BASH
export PATH="$PATH"
echo "\$*" >> "$notes/arguments"
env >> "$notes/environment"
[ "\$1 \$2" = "update sign" ] || exit 2
cat "\$5" > "$notes/key"
{ stat -c %a "\$5" 2> /dev/null || stat -f %Lp "\$5"; } > "$notes/mode"
if [ -f "$notes/refuses" ]; then echo "zigame: zigame-update.json was not written"; exit 1; fi
base="\$(cat "$notes/base" 2> /dev/null || echo "https://github.com/o/r/releases/download")"
for file in "\$3"/zigame-*; do
    jq -n --arg name "\${file##*/}" --arg url "\$base/v\$4/\${file##*/}" --arg sha256 "\$(sha256sum < "\$file" | cut -d' ' -f1)" '{(\$name): {\$url, size: 1, \$sha256}}'
done | jq -s --arg version "\$4" '{zigame_update: 1, product: "zigame", expires: 4102444800, \$version, notes: "", targets: add, signature: "c2lnbmVk"}' > "$notes/list"
mv "$notes/list" "\$3/zigame-update.json"
echo "wrote \$3/zigame-update.json, signed"
EOF
    # What the jobs wrote down, one file each, one of them in sha256sum's other form.
    (cd "$release" && sha256sum zigame-linux-x86_64 zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz) > "$temp/update/sums/sums-linux-x86_64.txt"
    (cd "$release" && sha256sum zigame-macos-aarch64.app.tar.gz) > "$temp/update/sums/sums-macos-aarch64.txt"
    (cd "$release" && sha256sum --binary zigame-windows-x86_64.zip) > "$temp/update/sums/sums-windows-x86_64.txt"
    [ ! -f "$release/zigame-windows-x86_64.msi" ] || (cd "$release" && sha256sum zigame-windows-x86_64.msi) > "$temp/update/sums/sums-msi.txt"
    jq -n --arg engine "${tag#v}" --arg sha256 "$(sha256sum < "$release/zigame-linux-x86_64" | cut -d' ' -f1)" \
        '{zigame_runtimes: 1, $engine, targets: {"linux-x86_64": {$sha256}}}' > "$release/runtimes.json"
}

# One step of the job; sets $status. The variables it may have are the ones the workflow gives it.
step() { # <gather|sign|attach> <env assignments...>
    local verb="$1"
    shift
    status=0
    env -u GH_TOKEN -u ZIGAME_UPDATE_KEY RUNNER_TEMP="$temp" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=77 GITHUB_OUTPUT="$at/output" "$@" \
        bash "$script" "$verb" "$tag" >> "$log" 2>&1 || status=$?
}
the_job() { # <the `mac` job's answer>
    step gather GH_TOKEN="$token" HAS_KEY=true MAC_SIGNED="$1"
    [ "$status" = 0 ] || return 0
    step sign ZIGAME_UPDATE_KEY="$key"
    [ "$status" = 0 ] || return 0
    step attach GH_TOKEN="$token"
}
listed() { jq -r '.targets[].url | sub(".*/"; "")' "$1" 2> /dev/null | LC_ALL=C sort | paste -sd' '; }
no_list() {
    check "the release has no list" [ ! -e "$release/zigame-update.json" ]
    check "nor has channel-pre" [ ! -e "$RELEASES/channel-pre" ]
}

a_run "a full release" v1.1.0
the_job true
check "every step passes" [ "$status" = 0 ]
check "the list names all five downloads" [ "$(listed "$release/zigame-update.json")" = \
    "zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz zigame-macos-aarch64.app.tar.gz zigame-windows-x86_64.msi zigame-windows-x86_64.zip" ]
check "channel-pre waits for a person" [ ! -e "$RELEASES/channel-pre" ]
check "zigame got the key's text as it is" [ "$(cat "$notes/key")" = "$key" ]
check "in a file that only this user can read" [ "$(cat "$notes/mode")" = 600 ]
check "the key's file is gone" [ ! -e "$temp/update/key" ]
check "the key is no argument" lacks "$notes/arguments" "ed25519"
check "the key is not in zigame's environment" lacks "$notes/environment" "ed25519"
check "nor is anything of GitHub's" lacks "$notes/environment" "GITHUB_"
check "the key is not in the log" lacks "$log" "ed25519"
check "zigame ran once" [ "$(grep -c . "$notes/arguments")" = 1 ]
check "the version has no v" has "$notes/arguments" "/files 1.1.0 "

a_run "a pre-release" v1.1.0-rc.4
the_job true
check "every step passes" [ "$status" = 0 ]
check "the list names four downloads, and no MSI" [ "$(listed "$release/zigame-update.json")" = \
    "zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz zigame-macos-aarch64.app.tar.gz zigame-windows-x86_64.zip" ]
check "channel-pre has the same list" cmp -s "$release/zigame-update.json" "$RELEASES/channel-pre/zigame-update.json"
check "and the same pin" cmp -s "$release/runtimes.json" "$RELEASES/channel-pre/runtimes.json"
check "the release had its list first" [ "$(head -n 2 "$RELEASES/uploads.log" | paste -sd,)" = "$tag zigame-update.json,channel-pre zigame-update.json" ]

a_run "a pre-release of an older line" v1.1.1-rc.1
mkdir -p "$RELEASES/channel-pre"
echo '{"engine":"1.2.0-rc.1"}' > "$RELEASES/channel-pre/runtimes.json"
the_job true
check "every step passes" [ "$status" = 0 ]
check "it has its list" [ -f "$release/zigame-update.json" ]
check "channel-pre keeps the newer version" [ "$(cat "$RELEASES/channel-pre/runtimes.json")" = '{"engine":"1.2.0-rc.1"}' ]
check "and a notice says so" has "$log" "::notice title=channel-pre stays as it is::channel_pre: channel-pre names 1.2.0-rc.1, newer than 1.1.1-rc.1"

a_run "channel-pre cannot be written" v1.1.0-rc.4
step gather GH_TOKEN="$token" HAS_KEY=true MAC_SIGNED=true
step sign ZIGAME_UPDATE_KEY="$key"
step attach GH_TOKEN="$token" GH_FAILS="upload channel-pre"
check "the step fails" [ "$status" = 1 ]
check "and says so" has "$log" "::error title=The pre-release channel does not name v1.1.0-rc.4::"

a_run "no key" v1.1.0
step gather GH_TOKEN="$token" HAS_KEY=false MAC_SIGNED=true
check "the step passes" [ "$status" = 0 ]
check "it says ready=false" [ "$(cat "$at/output")" = "ready=false" ]
check "one notice" [ "$(grep -c '^::' "$log")" = 1 ]
check "which names the secret" has "$log" "::notice title=The update list is not signed::The environment \`release\` has no ZIGAME_UPDATE_KEY"
check "no zigame ran" [ ! -e "$notes/arguments" ]
no_list

a_run "no certificate for the Mac" v1.1.0
rm "$release/zigame-macos-aarch64.app.tar.gz" "$temp/update/sums/sums-macos-aarch64.txt"
the_job false
check "every step passes" [ "$status" = 0 ]
check "the list names the other four" [ "$(listed "$release/zigame-update.json")" = \
    "zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz zigame-windows-x86_64.msi zigame-windows-x86_64.zip" ]
check "a notice says that the Mac's is left out" has "$log" "::notice title=The update list has no Mac download::"

a_run "an unsigned Mac download that lies on the release" v1.1.0
the_job false
check "it is not listed" lacks "$release/zigame-update.json" macos

a_run "the Mac's files could not be signed" v1.1.0
rm "$release/zigame-macos-aarch64.app.tar.gz" "$temp/update/sums/sums-macos-aarch64.txt"
the_job ""
check "the step fails" [ "$status" = 1 ]
check "it names the missing download" has "$log" "v1.1.0 has no zigame-macos-aarch64.app.tar.gz that this run vouches for"
check "and the way to repair it" has "$log" "gh run rerun 77 --repo o/r"
no_list

# Every job was run again, and this time Apple's notary failed. The app that the first attempt
# attached is still there, and so is its digest, but it can be one that failed its try.
a_run "the Mac's signing failed, and an earlier attempt's app is still there" v1.1.0
the_job ""
check "the step fails" [ "$status" = 1 ]
check "it names the app" has "$log" "v1.1.0 has no zigame-macos-aarch64.app.tar.gz that this run vouches for"
check "it does not say ready=true" lacks "$at/output" "ready=true"
check "no zigame ran" [ ! -e "$notes/arguments" ]
no_list

a_run "no Windows files" v1.1.0
rm "$release/zigame-windows-x86_64.zip" "$release/zigame-windows-x86_64.msi" "$temp"/update/sums/sums-{windows-x86_64,msi}.txt
the_job true
check "the step fails" [ "$status" = 1 ]
check "it names both in one message" has "$log" "v1.1.0 has no zigame-windows-x86_64.zip, zigame-windows-x86_64.msi that this run vouches for"
check "it does not say ready=true" lacks "$at/output" "ready=true"
no_list

a_run "a download that no job of this run made" v1.1.0
rm "$temp/update/sums/sums-msi.txt"
the_job true
check "the step fails" [ "$status" = 1 ]
check "it names the file" has "$log" "v1.1.0 has no zigame-windows-x86_64.msi"
no_list

a_run "a download that was replaced after this run attached it" v1.1.0
echo "someone else's bytes" > "$release/zigame-windows-x86_64.zip"
the_job true
check "the step fails" [ "$status" = 1 ]
check "it names the file" has "$log" "zigame-windows-x86_64.zip on v1.1.0 is not the file this run made"
check "no zigame ran" [ ! -e "$notes/arguments" ]
no_list

a_run "a Linux runtime that was replaced" v1.1.0
echo "# another program" >> "$release/zigame-linux-x86_64"
the_job true
check "the step fails" [ "$status" = 1 ]
check "it is never started" [ ! -e "$notes/arguments" ]
no_list

a_run "a pin that names another Linux runtime" v1.1.0
jq '.targets["linux-x86_64"].sha256 = "00"' "$release/runtimes.json" > "$at/pin" && mv "$at/pin" "$release/runtimes.json"
the_job true
check "the step fails" [ "$status" = 1 ]
check "it says why" has "$log" "zigame-linux-x86_64 is not the file runtimes.json pins, so it is not started"
check "it is never started" [ ! -e "$notes/arguments" ]
no_list

a_run "zigame refuses the key" v1.1.0
touch "$notes/refuses"
the_job true
check "the step fails" [ "$status" = 1 ]
check "it says which secret to look at" has "$log" "ZIGAME_UPDATE_KEY has to be the key whose public half is in src/package/update_release_key.zig"
check "and who signs the first release with a new key" has "$log" "is signed by hand, with the old key, by the zigame of the release before (docs/PACKAGING.md"
check "the key's file is gone" [ ! -e "$temp/update/key" ]
check "the key is not in the log" lacks "$log" "ed25519"
no_list

a_run "a zigame that names another repository's downloads" v1.1.0
echo "https://github.com/someone/else/releases/download" > "$notes/base"
the_job true
check "the step fails" [ "$status" = 1 ]
check "it says what a copy of the repository changes" has "$log" "\`release_repository\` in src/package/runtimes.zig"
check "nothing is left to attach" [ ! -e "$temp/update/files/zigame-update.json" ]
no_list

# A download that zigame learns to update itself from has to be gathered here too.
scene="the downloads zigame knows"
log=/dev/null
known="$(sed -n '/pub fn assetName/,/^    }/ s/.*=> "\(zigame-[^"]*\)".*/\1/p' src/package/update_engine.zig | LC_ALL=C sort)"
gathered="$(grep -oE 'zigame-(windows|linux|macos)-[a-z0-9_]+\.(zip|msi|AppImage|tar\.gz|app\.tar\.gz)' tools/ci/release_list.sh | LC_ALL=C sort -u)"
check "are the ones it gathers ($(paste -sd' ' <<< "$known"))" [ -n "$known" -a "$known" = "$gathered" ]

echo "tools/ci/release_list_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
