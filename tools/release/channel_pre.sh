#!/usr/bin/env bash
# Point zigame's pre-release update channel at a release (docs/PACKAGING.md -> "Signing a
# release's list").
#
#   tools/release/channel_pre.sh <tag> [--repo <owner/name>]
#
# zigame's pre-release channel (`zigame update channel pre-release`, Settings -> General ->
# Privacy) reads the files of one fixed release, `channel-pre` (src/package/engine_release.zig,
# `pre_release_tag`). This copies <tag>'s signed zigame-update.json there, then its runtimes.json,
# so a pre-release install's check and update see that release. Run it for every release, full
# ones too, once its signed list is attached (and again after a list is signed anew). It makes
# `channel-pre` the first time, as a GitHub pre-release that is never "latest", so every
# releases/latest/... URL keeps naming the newest full release.
#
# It needs no key: the list is signed already, and zigame believes it only by its signature and
# expiry. It refuses, and changes nothing, when the files name another version than <tag>, the
# list is not zigame's or is past its expiry, or `channel-pre` names a newer version already
# (SemVer: 1.1.0-rc.1 < 1.1.0-rc.2 < 1.1.0).
#
# Needs gh (signed in, allowed to write releases) and jq. $GH names another gh (the tests' fake).
set -euo pipefail
# Byte order for the pre-release identifiers SemVer compares as text.
export LC_ALL=C

channel_tag="channel-pre"
repo="Lightning-Studio-Soft/zigame"
gh="${GH:-gh}"

usage() { echo "usage: tools/release/channel_pre.sh <tag> [--repo <owner/name>]" >&2; exit 2; }

tag=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) [ $# -ge 2 ] || usage; repo="$2"; shift 2 ;;
        -*) usage ;;
        *) [ -z "$tag" ] || usage; tag="$1"; shift ;;
    esac
done
[ -n "$tag" ] || usage
[ "$tag" != "$channel_tag" ] || { echo "channel_pre: name the release to copy, not $channel_tag" >&2; exit 2; }

version="${tag#v}"
if ! [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ ]]; then
    echo "channel_pre: $tag is not a release tag (v1.2.3 or v1.2.3-rc.1)" >&2
    exit 2
fi

# newer <a> <b>: true when version a is newer than b by SemVer's precedence, as zigame compares
# them (src/package/update.zig, `isNewer`).
newer() {
    local a_core="${1%%-*}" b_core="${2%%-*}" a_pre="" b_pre=""
    [ "$a_core" = "$1" ] || a_pre="${1#*-}"
    [ "$b_core" = "$2" ] || b_pre="${2#*-}"
    local IFS=.
    local -a a_numbers=($a_core) b_numbers=($b_core)
    local i
    for i in 0 1 2; do
        if [ "${a_numbers[$i]}" -ne "${b_numbers[$i]}" ]; then
            [ "${a_numbers[$i]}" -gt "${b_numbers[$i]}" ]
            return
        fi
    done
    # The same numbers: a release beats its pre-releases.
    if [ -z "$a_pre" ] && [ -z "$b_pre" ]; then return 1; fi
    if [ -z "$a_pre" ]; then return 0; fi
    if [ -z "$b_pre" ]; then return 1; fi
    local -a a_ids=($a_pre) b_ids=($b_pre)
    local count="${#a_ids[@]}"
    [ "${#b_ids[@]}" -ge "$count" ] || count="${#b_ids[@]}"
    for ((i = 0; i < count; i++)); do
        local x="${a_ids[$i]}" y="${b_ids[$i]}"
        [ "$x" != "$y" ] || continue
        if [[ "$x" =~ ^[0-9]+$ ]] && [[ "$y" =~ ^[0-9]+$ ]]; then
            [ "$((10#$x))" -gt "$((10#$y))" ]
            return
        fi
        # A number sorts before letters; letters by their bytes.
        if [[ "$x" =~ ^[0-9]+$ ]]; then return 1; fi
        if [[ "$y" =~ ^[0-9]+$ ]]; then return 0; fi
        [[ "$x" > "$y" ]]
        return
    done
    # Every identifier matched: the one with more is newer.
    [ "${#a_ids[@]}" -gt "${#b_ids[@]}" ]
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/new" "$work/old"

if ! "$gh" release download "$tag" --repo "$repo" --pattern zigame-update.json --pattern runtimes.json --dir "$work/new" >/dev/null 2>&1; then
    echo "channel_pre: could not download $tag's zigame-update.json and runtimes.json" >&2
    exit 1
fi
for file in zigame-update.json runtimes.json; do
    [ -s "$work/new/$file" ] || { echo "channel_pre: $tag has no $file: sign and attach its list first (zigame update sign)" >&2; exit 1; }
done

list="$work/new/zigame-update.json"
if [ "$(jq -r '.product // ""' "$list")" != "zigame" ] || [ "$(jq -r '.signature // ""' "$list")" = "" ]; then
    echo "channel_pre: $tag's zigame-update.json is not zigame's signed list" >&2
    exit 1
fi
listed="$(jq -r '.version // ""' "$list")"
pinned="$(jq -r '.engine // ""' "$work/new/runtimes.json")"
if [ "$listed" != "$version" ] || [ "$pinned" != "$version" ]; then
    echo "channel_pre: $tag's files name ${listed:-no version} (zigame-update.json) and ${pinned:-no version} (runtimes.json), not $version" >&2
    exit 1
fi
expires="$(jq -r '.expires // 0' "$list")"
if ! [[ "$expires" =~ ^[0-9]+$ ]] || [ "$expires" -le "$(date +%s)" ]; then
    echo "channel_pre: $tag's list is past its signed expiry: sign it again (zigame update sign) and attach it" >&2
    exit 1
fi

if "$gh" release view "$channel_tag" --repo "$repo" >/dev/null 2>&1; then
    if "$gh" release download "$channel_tag" --repo "$repo" --pattern runtimes.json --dir "$work/old" >/dev/null 2>&1 &&
        [ -s "$work/old/runtimes.json" ]; then
        current="$(jq -r '.engine // ""' "$work/old/runtimes.json")"
        if [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] && newer "$current" "$version"; then
            echo "channel_pre: $channel_tag names $current, newer than $version: nothing changed" >&2
            exit 1
        fi
    fi
else
    "$gh" release create "$channel_tag" --repo "$repo" --prerelease --latest=false \
        --title "zigame pre-release channel" \
        --notes "What zigame's pre-release update channel reads: copies of the newest release's zigame-update.json and runtimes.json, full or pre-release (tools/release/channel_pre.sh). Download zigame from the releases themselves." >/dev/null
fi

# The list first: a check that sees the new version can then find its download.
"$gh" release upload "$channel_tag" "$work/new/zigame-update.json" --repo "$repo" --clobber >/dev/null
"$gh" release upload "$channel_tag" "$work/new/runtimes.json" --repo "$repo" --clobber >/dev/null
echo "$channel_tag now names zigame $version"
