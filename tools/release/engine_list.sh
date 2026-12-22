#!/usr/bin/env bash
# Make zigame's signed list of every release, zigame-engines.json (docs/PACKAGING.md -> "The list
# of every release").
#
#   tools/release/engine_list.sh <secret-key-file> [--replaced <version>/<platform>]...
#                                [--out <dir>] [--repo <owner/name>]
#
# A zigame knows the releases older than itself from its own pins. The list is how it learns of
# one made later, such as 1.0.1 after 1.1.0, so a project that names that version can have its
# engine. This gathers one pin a release: the published runtimes.json of every release on GitHub,
# pre-releases too, and the pin committed in src/package/runtimes/ where a release has none. Then
# `zigame update sign-engines` makes the list of them and signs it with the release key, into
# <dir> (default: zig-out/engine-list). It uploads nothing: it prints the commands that do.
#
# It stops, and signs nothing, when a release's runtimes.json or the list published before could not
# be read; when a runtimes.json names another version than its tag, or another program than its
# committed pin; and when a release in the list published before is gone or changed (`sign-engines`
# checks that). A release is never taken back and never changed. The one way past that is for a
# release's file that was replaced on purpose after its list was published, as signing the Mac files
# late does: `--replaced 1.0.1/macos-aarch64` takes that one file as it is now, and prints the
# digest it had and the one it has.
#
# Needs gh (signed in) and jq, and a zigame that has the command: $ZIGAME, else the one built here.
# $GH names another gh (the tests' fake).
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/../.."

repo="Lightning-Studio-Soft/zigame"
channel_tag="channel-pre"
list_name="zigame-engines.json"
pins="${PINS:-src/package/runtimes}"
gh="${GH:-gh}"
out="zig-out/engine-list"
key=""
replaced=""

usage() {
    echo "usage: tools/release/engine_list.sh <secret-key-file> [--replaced <version>/<platform>]... [--out <dir>] [--repo <owner/name>]" >&2
    exit 2
}
stop() { echo "engine_list: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --repo) [ $# -ge 2 ] || usage; repo="$2"; shift 2 ;;
        --out) [ $# -ge 2 ] || usage; out="$2"; shift 2 ;;
        --replaced) [ $# -ge 2 ] || usage; replaced="${replaced:+$replaced,}$2"; shift 2 ;;
        -*) usage ;;
        *) [ -z "$key" ] || usage; key="$1"; shift ;;
    esac
done
[ -n "$key" ] || usage
[ -f "$key" ] || stop "no key at $key"

zigame="${ZIGAME:-}"
if [ -z "$zigame" ]; then
    for built in zig-out-release/bin/zigame zig-out/bin/zigame; do
        [ ! -x "$built" ] || { zigame="$built"; break; }
    done
fi
[ -n "$zigame" ] || stop "build zigame first (tools/zig build), or name one with ZIGAME=<path>"

# has_file <tag> <name>: whether the release holds that file. A release that cannot be read stops
# this.
has_file() {
    "$gh" release view "$1" --repo "$repo" --json assets --jq '.assets[].name' < /dev/null > "$work/assets" ||
        stop "$1's files could not be listed"
    grep -qxF -- "$2" "$work/assets"
}
# digest_of <runtimes.json> <platform>
digest_of() { jq -r --arg target "$2" '.targets[$target].sha256 // "none"' "$1"; }
# fetch <tag> <name> <dir>: a file the release holds.
fetch() {
    "$gh" release download "$1" --repo "$repo" --pattern "$2" --dir "$3" < /dev/null > /dev/null 2>&1 &&
        [ -s "$3/$2" ] || stop "$1's $2 could not be downloaded"
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/pins" "$work/published" "$work/before"
cp "$pins"/*.json "$work/pins/"

# One release at a time. What is wrong with one stops the list: a release quietly left out would
# tell a project that its version was never made.
"$gh" release list --repo "$repo" --limit 1000 --json tagName,isDraft \
    --jq '.[] | select(.isDraft | not) | .tagName' > "$work/tags" || stop "the releases of $repo could not be listed"
while IFS= read -r tag; do
    [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ ]] || continue
    version="${tag#v}"
    pin="$work/pins/$version.json"
    if ! has_file "$tag" runtimes.json; then
        [ -f "$pin" ] || echo "engine_list: $tag has no runtimes.json, so $version is not in the list" >&2
        continue
    fi
    rm -f "$work/published/runtimes.json"
    fetch "$tag" runtimes.json "$work/published"
    published="$work/published/runtimes.json"
    named="$(jq -r '.engine // ""' "$published")" || stop "$tag's runtimes.json is not JSON"
    [ "$named" = "$version" ] || stop "$tag's runtimes.json is of ${named:-no version}, not of $version"
    if [ -f "$pin" ]; then
        changed="$(jq -rn --slurpfile pin "$pin" --slurpfile now "$published" '
            $pin[0].targets | to_entries[]
            | select(.value.size != $now[0].targets[.key].size or .value.sha256 != $now[0].targets[.key].sha256)
            | .key')"
        for target in $changed; do
            [[ ",$replaced," = *",$version/$target,"* ]] ||
                stop "$tag's program for $target is not the one $pins/$version.json pins: a release is never changed. If that file was replaced on purpose: --replaced $version/$target"
            echo "engine_list: $tag's program for $target was replaced: SHA-256 $(digest_of "$pin" "$target") is now $(digest_of "$published" "$target")" >&2
        done
    fi
    cp "$published" "$pin"
done < "$work/tags"

# What was published before, from the place that has the later one: `sign-engines` holds the new
# list to it. One that is there and does not come stops this: it is not the same as none.
latest="$("$gh" release view --repo "$repo" --json tagName --jq .tagName)" || stop "$repo's newest full release could not be read"
newest=0
for tag in "$latest" "$channel_tag"; do
    grep -qxF -- "$tag" "$work/tags" || continue
    has_file "$tag" "$list_name" || continue
    rm -f "$work/before/$list_name"
    fetch "$tag" "$list_name" "$work/before"
    expires="$(jq -r '.expires // 0' "$work/before/$list_name")" || stop "$tag's $list_name is not JSON"
    [[ "$expires" =~ ^[0-9]+$ ]] || stop "$tag's $list_name has no expiry"
    [ "$expires" -gt "$newest" ] || continue
    newest="$expires"
    cp "$work/before/$list_name" "$work/pins/$list_name"
done

"$zigame" update sign-engines "$work/pins" "$out" "$key" ${replaced:+--replaced "$replaced"}
[ -s "$out/$list_name" ] || stop "$out/$list_name was not written"

echo
echo "Nothing is uploaded. Every zigame asks these two places, in this order:"
printf '  gh release upload %q %q --repo %q --clobber\n' "$latest" "$out/$list_name" "$repo"
printf '  gh release upload %q %q --repo %q --clobber\n' "$channel_tag" "$out/$list_name" "$repo"
