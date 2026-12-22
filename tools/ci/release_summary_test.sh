#!/usr/bin/env bash
# Tests for tools/ci/release_summary.sh, what the page of a release's run says. GitHub is a fake gh
# over a folder of releases (tools/ci/release_fake_gh.sh).
#
#   bash tools/ci/release_summary_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

command -v jq > /dev/null || { echo "tools/ci/release_summary_test.sh: skipped, no jq on PATH"; exit 0; }

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export GH="$PWD/tools/ci/release_fake_gh.sh"

passed=0
failed=0
check() { # <name> <condition...>
    local name="$1"
    shift
    if "$@"; then passed=$((passed + 1)); else
        echo "FAIL $scene: $name"
        sed 's/^/  | /' "$page"
        failed=$((failed + 1))
    fi
}
says() { check "says \"$1\"" grep -qF -- "$1" "$page"; }
says_not() { check "does not say \"$1\"" [ -z "$(grep -F -- "$1" "$page")" ]; }

no_mac="zigame-windows-x86_64.exe zigame-windows-x86_64.zip zigame-windows-x86_64.msi zigame-linux-x86_64 zigame-linux-x86_64.AppImage
    zigame-linux-x86_64.tar.gz zigame.wasm libzigame-web.a runtimes.json"
unsigned="$no_mac zigame-macos-aarch64"
everything="$unsigned zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz"
number=0
a_release() { # <name> <tag> <files, space-separated>: every job passed, each file is there, no list yet
    scene="$1" tag="$2"
    number=$((number + 1))
    export RELEASES="$scratch/run$number"
    release="$RELEASES/$tag" page="$RELEASES/page"
    mkdir -p "$release"
    local name
    for name in $3; do head -c 1234567 /dev/zero > "$release/$name"; done
    needs="$(jq -n '{release: {result: "success", outputs: {publish: "true", from_tag: "true"}}, web: {result: "success"}, runtime: {result: "success"},
        mac: {result: "success", outputs: {signed: "true"}}, "try-mac": {result: "success"}, msi: {result: "success"}, pin: {result: "success"}, update: {result: "success"}}')"
}
a_list() { # <release folder> <version> <files it names, space-separated>
    mkdir -p "$1"
    jq -n --arg version "$2" --arg names "$3" '{$version, targets: ($names | split(" ") | map({key: ., value: {url: ("https://github.com/o/r/releases/download/v/" + .)}}) | from_entries)}' > "$1/zigame-update.json"
}
but() { needs="$(jq "$1" <<< "$needs")"; } # <jq>: how the jobs ended otherwise
summary() {
    status=0
    env GH_TOKEN=not-a-token GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=77 NEEDS="$needs" bash tools/ci/release_summary.sh "$tag" > "$page" 2>&1 || status=$?
    check "exits 0" [ "$status" = 0 ]
    check "it changes nothing" [ -z "$(grep -E 'release (create|upload|edit|delete)' "$RELEASES/calls.log")" ]
}
all_five="zigame-windows-x86_64.zip zigame-windows-x86_64.msi zigame-macos-aarch64.app.tar.gz zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz"

a_release "a full release" v1.1.0 "$everything"
a_list "$release" 1.1.0 "$all_five"
summary
says "| \`zigame-macos-aarch64.dmg\` | the Mac download, signed and notarized | 1.2 MB |"
says "the Mac runtime, signed and notarized"
says "The update list names \`zigame-windows-x86_64.zip\`, \`zigame-windows-x86_64.msi\`, \`zigame-macos-aarch64.app.tar.gz\`"
says_not "It does not name"
says_not "missing"
says_not "These jobs failed"
says "- [ ] Try the downloads"
says "\`gh release edit v1.1.0 --repo o/r --latest\`"
says "- [ ] And point the pre-release channel at it: \`tools/release/channel_pre.sh v1.1.0\`"
says "\`zigame runtimes pin v1.1.0 --out src/package/runtimes/1.1.0.json\`"

a_release "a pre-release" v1.1.0-rc.4 "${everything/zigame-windows-x86_64.msi/}"
a_list "$release" 1.1.0-rc.4 "${all_five/zigame-windows-x86_64.msi /}"
a_list "$RELEASES/channel-pre" 1.1.0-rc.4 "${all_five/zigame-windows-x86_64.msi /}"
summary
says "| \`zigame-windows-x86_64.msi\` | the Windows installer | a pre-release has none |"
says_not "missing"
says_not "It does not name"
says "- [x] The pre-release channel names 1.1.0-rc.4"
says_not "--latest"

a_release "a pre-release of an older line" v1.1.1-rc.1 "${everything/zigame-windows-x86_64.msi/}"
a_list "$release" 1.1.1-rc.1 "${all_five/zigame-windows-x86_64.msi /}"
a_list "$RELEASES/channel-pre" 1.2.0-rc.1 "$all_five"
summary
says "- [ ] The pre-release channel names 1.2.0-rc.1, not 1.1.1-rc.1."

a_release "no certificate" v1.1.0 "$unsigned"
a_list "$release" 1.1.0 "zigame-windows-x86_64.zip zigame-windows-x86_64.msi zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz"
but '.mac.outputs.signed = "false" | ."try-mac".result = "skipped"'
summary
says "| \`zigame-macos-aarch64.dmg\` | the Mac download, signed and notarized | **missing**: the environment \`release\` holds no certificate"
says "the Mac runtime, not signed"
says "**It does not name \`zigame-macos-aarch64.app.tar.gz\`**"
says "- [ ] Sign the Mac's files on a Mac, \`tools/mac/sign_release.sh v1.1.0\`, attach what it leaves, and sign the update list again with the app in it"
says_not "These jobs failed"

a_release "neither a certificate nor a key" v1.1.0 "$unsigned"
but '.mac.outputs.signed = "false" | ."try-mac".result = "skipped"'
summary
says "- [ ] Sign the Mac's files on a Mac, \`tools/mac/sign_release.sh v1.1.0\`, and attach what it leaves"
says "- [ ] Sign the update list, or no installed zigame updates to 1.1.0"

a_release "no key for the list" v1.1.0 "$everything"
summary
says "| \`zigame-update.json\` | the signed list that installed copies update from | **missing**: the environment \`release\` holds no ZIGAME_UPDATE_KEY |"
says "- [ ] Sign the update list, or no installed zigame updates to 1.1.0"
says_not "The update list names"

a_release "the Mac's files could not be signed" v1.1.0 "$no_mac"
but '.mac = {result: "failure", outputs: {}} | ."try-mac".result = "skipped" | .update.result = "failure"'
summary
says "| \`zigame-macos-aarch64.dmg\` | the Mac download, signed and notarized | **missing**: the job that makes it failed |"
says "| \`zigame-macos-aarch64\` | the Mac runtime, not signed | **missing**: the job that makes it failed |"
says "| \`zigame-update.json\` | the signed list that installed copies update from | **missing**: not signed, because a job before it failed or its own did |"
says "**These jobs failed: sign the Mac's files, zigame-update.json.**"
says "\`gh run rerun 77 --failed --repo o/r\`"
says_not "holds no certificate"
says_not "Sign the update list, or"

a_release "a run by hand from a branch" v1.1.0 "$unsigned"
but '.release.outputs.from_tag = "false" | .mac = {result: "skipped", outputs: {}} | ."try-mac".result = "skipped" | .update.result = "skipped"'
summary
says "**missing**: this run was not the tag's own, so it could not sign"
says "\`gh workflow run release.yml --repo o/r --ref v1.1.0 -f tag=v1.1.0\`"
says_not "These jobs failed"
says_not "holds no"

echo "tools/ci/release_summary_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
