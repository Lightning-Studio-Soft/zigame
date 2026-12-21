#!/usr/bin/env bash
# Tests for tools/release/channel_pre.sh: a release's signed list and runtimes.json reach the
# fixed `channel-pre` release zigame's pre-release channel reads, newest first by SemVer. GitHub
# is a fake gh over a folder of releases; nothing reaches the network.
#
#   bash tools/ci/channel_pre_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

command -v jq >/dev/null || { echo "tools/ci/channel_pre_test.sh: skipped, no jq on PATH"; exit 0; }

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
releases="$scratch/releases"
mkdir -p "$releases"

# The fake gh: `release view|create|download|upload` over $RELEASES/<tag>/, every call logged.
cat > "$scratch/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$RELEASES/calls.log"
[ "$1" = release ] || exit 3
action="$2" tag="$3"
shift 3
case "$action" in
    view) [ -d "$RELEASES/$tag" ] ;;
    create)
        [ ! -d "$RELEASES/$tag" ] || exit 1
        mkdir -p "$RELEASES/$tag"
        echo "$*" > "$RELEASES/$tag/.created" ;;
    download)
        [ -d "$RELEASES/$tag" ] || exit 1
        dir="" patterns=()
        while [ $# -gt 0 ]; do
            case "$1" in
                --pattern) patterns+=("$2"); shift 2 ;;
                --dir) dir="$2"; shift 2 ;;
                --repo) shift 2 ;;
                *) shift ;;
            esac
        done
        found=0
        for pattern in "${patterns[@]}"; do
            if [ -f "$RELEASES/$tag/$pattern" ]; then cp "$RELEASES/$tag/$pattern" "$dir/"; found=1; fi
        done
        [ "$found" = 1 ] ;;
    upload)
        [ -d "$RELEASES/$tag" ] || exit 1
        while [ $# -gt 0 ]; do
            case "$1" in
                --repo) shift 2 ;;
                --clobber) shift ;;
                *) cp "$1" "$RELEASES/$tag/"; echo "$tag $(basename "$1")" >> "$RELEASES/uploads.log"; shift ;;
            esac
        done ;;
    *) exit 3 ;;
esac
EOF
chmod +x "$scratch/gh"
export GH="$scratch/gh" RELEASES="$releases"

far_future=4102444800
# release <tag> [list version] [runtimes version] [expires] [product]: a release with a signed
# list and a runtimes.json (a signature is only text here: zigame checks it, the script does not).
release() {
    local tag="$1" version="${1#v}"
    local listed="${2:-$version}" pinned="${3:-$version}" expires="${4:-$far_future}" product="${5:-zigame}"
    mkdir -p "$releases/$tag"
    jq -n --arg v "$listed" --arg p "$product" --argjson e "$expires" \
        '{zigame_update: 1, product: $p, expires: $e, version: $v, notes: "", targets: {}, signature: "c2lnbmVk"}' \
        > "$releases/$tag/zigame-update.json"
    jq -n --arg v "$pinned" --arg t "$tag" \
        '{zigame_runtimes: 1, engine: $v, release: ("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/" + $t), targets: {}}' \
        > "$releases/$tag/runtimes.json"
}

channel() { jq -r '.engine' "$releases/channel-pre/runtimes.json" 2>/dev/null; }
listed() { jq -r '.version' "$releases/channel-pre/zigame-update.json" 2>/dev/null; }

passed=0
failed=0
# expect <name> <exit code> <channel-pre's version after, or "none"> <tag>
expect() {
    local name="$1" want_code="$2" want="$3" code got
    shift 3
    bash tools/release/channel_pre.sh "$@" > "$scratch/out" 2>&1
    code=$?
    got="$(channel)"
    [ -n "$got" ] || got=none
    if [ "$code" = "$want_code" ] && [ "$got" = "$want" ] && { [ "$want" = none ] || [ "$(listed)" = "$want" ]; }; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code, channel-pre names $got (list $(listed)); want exit $want_code, $want"
        sed 's/^/  | /' "$scratch/out" | tail -6
        failed=$((failed + 1))
    fi
}

check() {
    local name="$1"
    shift
    if "$@"; then passed=$((passed + 1)); else echo "FAIL $name"; failed=$((failed + 1)); fi
}

release v1.1.0-rc.1
expect "the first release candidate makes channel-pre" 0 1.1.0-rc.1 v1.1.0-rc.1
check "channel-pre is a pre-release that is never latest" grep -q -- "--prerelease --latest=false" "$releases/channel-pre/.created"
check "the list goes up before runtimes.json" diff <(cat "$releases/uploads.log") <(printf 'channel-pre zigame-update.json\nchannel-pre runtimes.json\n')
check "the first run created it once" [ "$(grep -c '^release create channel-pre' "$releases/calls.log")" = 1 ]

release v1.1.0-rc.2
expect "rc.2 replaces rc.1" 0 1.1.0-rc.2 v1.1.0-rc.2
check "an existing channel-pre is not made again" [ "$(grep -c '^release create' "$releases/calls.log")" = 1 ]
expect "the same release again (a list signed anew) is copied" 0 1.1.0-rc.2 v1.1.0-rc.2

release v1.1.0-rc.1
expect "an older release candidate is refused" 1 1.1.0-rc.2 v1.1.0-rc.1

release v1.1.0
expect "the full release replaces its release candidates" 0 1.1.0 v1.1.0
release v1.1.0-rc.9
expect "a release candidate of a release out already is refused" 1 1.1.0 v1.1.0-rc.9

release v1.2.0-rc.9
expect "the next minor's rc.9 replaces 1.1.0" 0 1.2.0-rc.9 v1.2.0-rc.9
release v1.2.0-rc.10
expect "rc.10 is newer than rc.9 (numbers, not text)" 0 1.2.0-rc.10 v1.2.0-rc.10
release v1.2.0-beta.20
expect "a beta is older than any rc" 1 1.2.0-rc.10 v1.2.0-beta.20

release v1.3.0 1.2.9
expect "a list naming another version is refused" 1 1.2.0-rc.10 v1.3.0
release v1.3.0 1.3.0 1.2.9
expect "a runtimes.json naming another version is refused" 1 1.2.0-rc.10 v1.3.0
release v1.3.0 1.3.0 1.3.0 1000
expect "an expired list is refused" 1 1.2.0-rc.10 v1.3.0
release v1.3.0 1.3.0 1.3.0 "$far_future" game
expect "a game's list is refused" 1 1.2.0-rc.10 v1.3.0
rm "$releases/v1.3.0/zigame-update.json"
expect "a release with no signed list yet is refused" 1 1.2.0-rc.10 v1.3.0
expect "a missing release is refused" 1 1.2.0-rc.10 v9.9.9
expect "a name that is not a version is refused" 2 1.2.0-rc.10 nightly
expect "channel-pre itself is refused" 2 1.2.0-rc.10 channel-pre

release v1.3.0
expect "a newer full release is copied" 0 1.3.0 v1.3.0

echo "tools/ci/channel_pre_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
