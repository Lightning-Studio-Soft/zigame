#!/usr/bin/env bash
# Tests for tools/release/engine_list.sh: one pin for every release, from GitHub and from the ones
# committed, reaches `zigame update sign-engines`, and a release that is missing, changed or cannot
# be read stops it before anything is signed. GitHub is a fake gh over a folder of releases and
# zigame a stand-in that keeps what it was given; nothing reaches the network and no key is read
# (src/package/engine_list_publish_tests.zig tests the signing itself).
#
#   bash tools/ci/engine_list_test.sh
set -uo pipefail
export LC_ALL=C
cd "$(dirname "$0")/../.." || exit 2

command -v jq >/dev/null || { echo "tools/ci/engine_list_test.sh: skipped, no jq on PATH"; exit 0; }

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export RELEASES="$scratch/releases" GIVEN="$scratch/given" PINS="$scratch/committed"
mkdir -p "$RELEASES" "$PINS"
echo "not read by the script" > "$scratch/key"

# The fake gh: `release list|view|download` over $RELEASES/<tag>/. $BROKEN names a file whose
# download fails, or `<tag>/files` for a release whose files are not listed; `upload`, `create` and
# the rest are errors, as the script only reads.
cat > "$scratch/gh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$RELEASES/calls.log"
[ "$1" = release ] || exit 3
action="$2"
shift 2
tag="" filter="" dir="" pattern=""
while [ $# -gt 0 ]; do
    case "$1" in
        --jq) filter="$2"; shift 2 ;;
        --dir) dir="$2"; shift 2 ;;
        --pattern) pattern="$2"; shift 2 ;;
        --repo | --limit | --json) shift 2 ;;
        *) tag="$1"; shift ;;
    esac
done
case "$action" in
    list) (cd "$RELEASES" && for each in */; do
        each="${each%/}"
        draft=false
        [ ! -e "$each/.draft" ] || draft=true
        jq -n --arg t "$each" --argjson d "$draft" '{tagName: $t, isDraft: $d}'
    done) | jq -s . | jq -r "$filter" ;;
    view)
        [ -n "$tag" ] || { jq -n --arg t "$(cat "$RELEASES/latest")" '{tagName: $t}' | jq -r "$filter"; exit; }
        [ -d "$RELEASES/$tag" ] && [ "$tag/files" != "${BROKEN:-}" ] || exit 1
        (cd "$RELEASES/$tag" && ls | jq -R '{name: .}') | jq -s '{assets: .}' | jq -r "$filter" ;;
    download)
        [ "$tag/$pattern" != "${BROKEN:-}" ] || exit 1
        [ -f "$RELEASES/$tag/$pattern" ] || exit 1
        cp "$RELEASES/$tag/$pattern" "$dir/" ;;
    *) exit 3 ;;
esac
FAKE
cat > "$scratch/zigame" <<'FAKE'
#!/usr/bin/env bash
[ "$1 $2" = "update sign-engines" ] || exit 3
rm -rf "$GIVEN"
cp -r "$3" "$GIVEN"
echo "${@:6}" > "$GIVEN.options"
mkdir -p "$4"
echo '{"signed": true}' > "$4/zigame-engines.json"
echo "signed with $5"
FAKE
chmod +x "$scratch/gh" "$scratch/zigame"
export GH="$scratch/gh" ZIGAME="$scratch/zigame"

digest() { printf '%064d' "$1"; }
# pin <file> <version> <digest number> [target]: a runtimes.json with one program.
pin() {
    jq -n --arg v "$2" --arg s "$(digest "$3")" --arg t "${4:-linux-x86_64}" \
        '{zigame_runtimes: 1, engine: $v, release: "", targets: {($t): {url: ("https://example.invalid/" + $v), size: 10, sha256: $s}}}' > "$1"
}
# release <tag> [digest number] [version its runtimes.json names]
release() {
    mkdir -p "$RELEASES/$1"
    pin "$RELEASES/$1/runtimes.json" "${3:-${1#v}}" "${2:-1}"
}
list() { jq -n --argjson e "$1" '{zigame_engines: 1, product: "zigame", expires: $e, releases: {}, signature: "c2ln"}'; }

passed=0
failed=0
check() {
    local name="$1"
    shift
    if "$@"; then passed=$((passed + 1)); else echo "FAIL $name"; failed=$((failed + 1)); fi
}
# run <name> <exit code> [words it must say [option...]]
run() {
    local name="$1" want="$2" words="${3:-}" code
    rm -rf "$GIVEN" "$scratch/out"
    bash tools/release/engine_list.sh "$scratch/key" --out "$scratch/out" "${@:4}" > "$scratch/said" 2>&1
    code=$?
    if [ "$code" = "$want" ] && grep -qF -- "$words" "$scratch/said"; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code, want $want and \"$words\""
        sed 's/^/  | /' "$scratch/said" | tail -6
        failed=$((failed + 1))
    fi
    [ "$want" = 0 ] || check "$name: nothing was signed" [ ! -e "$GIVEN" ]
}
given() { jq -r ".targets[\"linux-x86_64\"].sha256 // \"\"" "$GIVEN/$1.json" 2>/dev/null; }

# 1.0.0 is pinned; 1.0.1 came later on its line; 1.1.0's committed pin names no program yet.
pin "$PINS/1.0.0.json" 1.0.0 100
jq -n '{zigame_runtimes: 1, engine: "1.1.0", release: "", targets: {}}' > "$PINS/1.1.0.json"
release v1.0.0 100
release v1.0.1 101
release v1.1.0-rc.1 109
release v1.1.0 110
release v1.2.0 120
mkdir -p "$RELEASES/channel-pre" "$RELEASES/v0.9.0"
pin "$RELEASES/channel-pre/runtimes.json" 1.1.0 110
touch "$RELEASES/v0.9.0/notes.txt" "$RELEASES/v1.2.0/.draft"
echo v1.1.0 > "$RELEASES/latest"

run "every release is given to the signing" 0 "signed with $scratch/key"
check "the pinned one, the fix, the candidate and the release, and no draft" diff \
    <(ls "$GIVEN") <(printf '1.0.0.json\n1.0.1.json\n1.1.0-rc.1.json\n1.1.0.json\n')
check "a pin with no program takes what the release published" [ "$(given 1.1.0)" = "$(digest 110)" ]
check "a release with no runtimes.json is named" grep -q "v0.9.0 has no runtimes.json" "$scratch/said"
check "the newest full release is asked first" grep -q "gh release upload v1.1.0 $scratch/out/zigame-engines.json" "$scratch/said"
check "then the channel's" grep -q "gh release upload channel-pre $scratch/out/zigame-engines.json" "$scratch/said"
check "nothing was uploaded or made" [ "$(grep -c '^release \(upload\|create\|edit\|delete\)' "$RELEASES/calls.log")" = 0 ]

# The list published before goes to the signing too: the later of the two places'.
list 1000 > "$RELEASES/v1.1.0/zigame-engines.json"
list 2000 > "$RELEASES/channel-pre/zigame-engines.json"
run "a list published before is held to" 0
check "the later one" [ "$(jq .expires "$GIVEN/zigame-engines.json")" = 2000 ]
list 3000 > "$RELEASES/v1.1.0/zigame-engines.json"
run "whichever place has it" 0
check "the later one, on the newest release" [ "$(jq .expires "$GIVEN/zigame-engines.json")" = 3000 ]
# A list that is there but does not come is not "there is none": the new one would be held to nothing.
for place in v1.1.0 channel-pre; do
    export BROKEN=$place/zigame-engines.json
    run "a published list that does not download stops it, on $place" 1 "$place's zigame-engines.json could not be downloaded"
    export BROKEN=$place/files
    run "and so does a place whose files are not listed, $place" 1 "$place's files could not be listed"
done
unset BROKEN
mv "$RELEASES/channel-pre" "$scratch/channel-pre"
run "with no channel release yet, the newest release's list is the one" 0
check "the only one" [ "$(jq .expires "$GIVEN/zigame-engines.json")" = 3000 ]
mv "$scratch/channel-pre" "$RELEASES/channel-pre"

# A Mac program attached after the pin was committed only adds.
jq --arg s "$(digest 7)" '.targets["macos-aarch64"] = {url: "https://example.invalid/mac", size: 11, sha256: $s}' \
    "$RELEASES/v1.0.0/runtimes.json" > "$scratch/more" && mv "$scratch/more" "$RELEASES/v1.0.0/runtimes.json"
run "a program added to a pinned release is taken" 0
check "both programs are there" [ "$(jq '.targets | length' "$GIVEN/1.0.0.json")" = 2 ]

release v1.0.0 999
run "a release that was built again is refused" 1 "v1.0.0's program for linux-x86_64 is not the one"
check "and the way to say it was replaced is named" grep -qF -- "--replaced 1.0.0/linux-x86_64" "$scratch/said"
run "another release's file, or another platform's, lets nothing through" 1 "v1.0.0's program for linux-x86_64 is not the one" \
    --replaced 1.0.1/linux-x86_64 --replaced 1.0.0/macos-aarch64
run "a file that was replaced is taken once it is named" 0 "v1.0.0's program for linux-x86_64 was replaced" --replaced 1.0.0/linux-x86_64
check "with the digest it had and the one it has" grep -qF "$(digest 100) is now $(digest 999)" "$scratch/said"
check "the list is made with the new one" [ "$(given 1.0.0)" = "$(digest 999)" ]
check "and the signing is told, as it holds the list published before" [ "$(cat "$GIVEN.options")" = "--replaced 1.0.0/linux-x86_64" ]
run "several are named one by one" 0 "" --replaced 1.0.0/linux-x86_64 --replaced 1.0.1/macos-aarch64
check "and reach the signing together" [ "$(cat "$GIVEN.options")" = "--replaced 1.0.0/linux-x86_64,1.0.1/macos-aarch64" ]
release v1.0.0 100
run "nothing named, nothing said" 0
check "to the signing" [ -z "$(cat "$GIVEN.options")" ]
release v1.0.1 101 1.0.2
run "a runtimes.json of another version is refused" 1 "v1.0.1's runtimes.json is of 1.0.2, not of 1.0.1"
release v1.0.1 101
export BROKEN=v1.0.1/runtimes.json
run "a release that could not be read is not left out in silence" 1 "v1.0.1's runtimes.json could not be downloaded"
unset BROKEN
echo "<html>" > "$RELEASES/channel-pre/zigame-engines.json"
run "a list published before that is not one stops it" 1 "channel-pre's zigame-engines.json is not JSON"
rm "$RELEASES/channel-pre/zigame-engines.json"

bash tools/release/engine_list.sh > "$scratch/said" 2>&1
check "no key named is a usage error" [ $? = 2 ]
bash tools/release/engine_list.sh "$scratch/none" > "$scratch/said" 2>&1
check "a key that is not there is refused" [ $? = 1 ]

echo "tools/ci/engine_list_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
