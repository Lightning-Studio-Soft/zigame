#!/usr/bin/env bash
# A `gh` for the tests of the release's scripts: `gh release view | create | upload | download |
# delete-asset | edit` over a folder of releases, $RELEASES/<tag>/<asset>. It reaches no network,
# and notes each call in $RELEASES/calls.log. What a release is beside its files is in dot files:
# `.created` holds the flags it was made with.
#
#   GH_FAILS="upload zigame-macos-aarch64.dmg"   makes the call with these words fail
#   GH_FAILS_ONCE=1                              the first one only
set -euo pipefail

echo "$*" >> "$RELEASES/calls.log"
[ -n "${GH_TOKEN:-}" ] || { echo "gh: To use GitHub CLI in a GitHub Actions workflow, set the GH_TOKEN environment variable." >&2; exit 4; }
if [ -n "${GH_FAILS:-}" ]; then
    all=1
    for word in $GH_FAILS; do case " $* " in *"$word"*) ;; *) all="" ;; esac done
    if [ -n "$all" ] && { [ -z "${GH_FAILS_ONCE:-}" ] || [ ! -e "$RELEASES/failed" ]; }; then
        touch "$RELEASES/failed"
        echo "gh: HTTP 502: Bad Gateway" >&2
        exit 1
    fi
fi
[ "$1" = release ] || { echo "gh stand-in: $*" >&2; exit 3; }
action="$2"
tag="$3"
shift 3

repo="" query="" fields="" folder="." patterns=() others=()
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --json) fields="$2"; shift 2 ;;
        -q | --jq) query="$2"; shift 2 ;;
        --dir) folder="$2"; shift 2 ;;
        --pattern) patterns+=("$2"); shift 2 ;;
        --title | --notes) others+=("$1"); shift 2 ;;
        *) others+=("$1"); shift ;;
    esac
done
[ -n "$repo" ] || { echo "gh stand-in: no --repo in: $action $tag" >&2; exit 3; }
release="$RELEASES/$tag"
if [ "$action" != create ] && [ ! -d "$release" ]; then echo "release not found" >&2; exit 1; fi

digest() { if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d' ' -f1; }

case "$action" in
    view)
        [ -n "$fields" ] || exit 0
        files="$(for file in "$release"/*; do
            [ -f "$file" ] || continue
            jq -n --arg name "${file##*/}" --argjson size "$(wc -c < "$file")" --arg digest "sha256:$(digest "$file")" '{$name, $size, $digest}'
        done | jq -s .)"
        jq -r -n --argjson assets "$files" --arg tag "$tag" --arg flags "$(cat "$release/.created" 2> /dev/null || true)" \
            '{$assets, tagName: $tag, isPrerelease: ($flags | contains("--prerelease")), url: ("https://github.com/o/r/releases/tag/" + $tag)}' \
            | jq -r "${query:-.}" ;;
    create)
        [ ! -d "$release" ] || { echo "a release with the same tag name already exists: $tag" >&2; exit 1; }
        mkdir -p "$release"
        echo "${others[*]-}" > "$release/.created" ;;
    upload)
        for file in ${others[@]+"${others[@]}"}; do
            [ "$file" != --clobber ] || continue
            cp "$file" "$release/"
            echo "$tag ${file##*/}" >> "$RELEASES/uploads.log"
        done ;;
    download)
        found=""
        mkdir -p "$folder"
        for pattern in ${patterns[@]+"${patterns[@]}"}; do
            if [ -f "$release/$pattern" ]; then cp "$release/$pattern" "$folder/"; found=1; fi
        done
        [ -n "$found" ] || { echo "no assets match the file pattern" >&2; exit 1; } ;;
    delete-asset) rm "$release/${others[0]}" ;;
    *) echo "gh stand-in: release $action" >&2; exit 3 ;;
esac
