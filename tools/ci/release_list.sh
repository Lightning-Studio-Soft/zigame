#!/usr/bin/env bash
# The signed list an installed zigame updates itself from, zigame-update.json, in release.yml's
# `update` job (docs/PACKAGING.md -> "What signs a release"):
#
#   tools/ci/release_list.sh gather <tag>    fetch what the list has to name, and check each file
#   tools/ci/release_list.sh sign <tag>      let this release's zigame write and sign it
#   tools/ci/release_list.sh attach <tag>    put it on the release, and a pre-release's on channel-pre
#
# Three steps of the job, so that the key and the token that may change a release are never in one:
#
#   gather    GH_TOKEN; HAS_KEY=true|false; MAC_SIGNED, the `mac` job's answer: true, or false when
#             there was no certificate, or empty when the job failed, and then there is no list
#   sign      ZIGAME_UPDATE_KEY, the text of the file that `zigame update new-key` wrote
#   attach    GH_TOKEN
#
# Only files that this run made are listed: each job wrote down the SHA-256 of what it attached, and what
# the release holds now has to match. Those files come by their artifacts' numbers (the `sums-*`, here in
# $RUNNER_TEMP/update/sums), under which no other job can put its own. The same goes for the zigame that
# signs: it is the release's Linux runtime, started only when its SHA-256 is the one runtimes.json pins.
#
# A download that should be there and is not means no list at all: a list without it would tell
# those installs of a version they cannot get. The Mac's alone may be left out, when the release
# has no certificate to sign it with. Without the key there is one notice and no list.
#
# $GH names another gh (tools/ci/release_list_test.sh has a stand-in for it).
set -euo pipefail

usage() { echo "usage: tools/ci/release_list.sh gather | sign | attach <tag>" >&2; exit 2; }
[ $# = 2 ] || usage
verb="$1"
tag="$2"
version="${tag#v}"
gh="${GH:-gh}"
here="$(cd "$(dirname "$0")" && pwd)"
: "${RUNNER_TEMP:?}" "${GITHUB_REPOSITORY:?}"
work="$RUNNER_TEMP/update"
files="$work/files"
runtime="zigame-linux-x86_64"
flags="$("$here/release_flags.sh" "$tag")"

die() {
    echo "::error title=The update list is not signed::$*" >&2
    exit 1
}

digest() { sha256sum < "$1" | cut -d' ' -f1; }

# The SHA-256 that the job which made <name> wrote down, or nothing when no job did.
made() { # <name>
    cat "$work"/sums/*.txt 2> /dev/null | awk -v name="$1" '{ sub(/^\*/, "", $2) } $2 == name { print $1; exit }'
}

# Fetch one of the release's files, and see that it is the one this run made.
fetch() { # <name> <folder>
    local want
    want="$(made "$1")"
    [ -n "$want" ] || return 1
    "$gh" release download "$tag" --repo "$GITHUB_REPOSITORY" --pattern "$1" --dir "$2" > /dev/null 2>&1 || return 1
    [ "$(digest "$2/$1")" = "$want" ] || die "$1 on $tag is not the file this run made: something replaced it since. Build the release again"
}

gather() {
    if [ "${HAS_KEY:-}" != true ]; then
        echo "::notice title=The update list is not signed::The environment \`release\` has no ZIGAME_UPDATE_KEY, so $tag has no zigame-update.json and no installed zigame updates itself to it (docs/PACKAGING.md -> Signing a release's list)."
        echo "ready=false" >> "$GITHUB_OUTPUT"
        return 0
    fi
    rm -rf "$files"
    mkdir -p "$files"
    local downloads name missing="" pinned
    downloads=(zigame-windows-x86_64.zip zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz)
    # Windows Installer takes numbers only, so a pre-release has no MSI.
    case "$flags" in *--prerelease*) ;; *) downloads+=(zigame-windows-x86_64.msi) ;; esac
    case "${MAC_SIGNED:-}" in
        true) downloads+=(zigame-macos-aarch64.app.tar.gz) ;;
        false) echo "::notice title=The update list has no Mac download::This release's is unsigned, and an installed zigame takes only a signed one. On a Mac it shows that $version is out, with a link." ;;
        # The app on the release, if there is one, is an earlier attempt's, and may have failed its try.
        *) missing=zigame-macos-aarch64.app.tar.gz ;;
    esac
    for name in "${downloads[@]}"; do
        if fetch "$name" "$files"; then echo "$name: as this run made it"; else missing="$missing${missing:+, }$name"; fi
    done
    [ -z "$missing" ] || die "$tag has no $missing that this run vouches for: the job that makes it failed, or it was taken away since. Build the release again: gh run rerun ${GITHUB_RUN_ID:-<run>} --repo $GITHUB_REPOSITORY"

    fetch "$runtime" "$work" || die "$tag has no $runtime, the zigame that signs the list"
    "$gh" release download "$tag" --repo "$GITHUB_REPOSITORY" --pattern runtimes.json --dir "$work" --clobber > /dev/null 2>&1 \
        || die "$tag has no runtimes.json"
    pinned="$(jq -r '.targets["linux-x86_64"].sha256 // ""' "$work/runtimes.json")"
    [ "$(digest "$work/$runtime")" = "$pinned" ] || die "$runtime is not the file runtimes.json pins, so it is not started"
    chmod +x "$work/$runtime"
    echo "$runtime: the file runtimes.json pins"
    echo "ready=true" >> "$GITHUB_OUTPUT"
}

# This one program of ours sees the key. It gets nothing else: no token, and none of the job's
# environment.
sign() {
    : "${ZIGAME_UPDATE_KEY:?}"
    local key="$work/key" text="$ZIGAME_UPDATE_KEY" wanted listed name
    unset ZIGAME_UPDATE_KEY
    # shellcheck disable=SC2064 # the path as it is now
    trap "rm -f '$key'" EXIT
    (umask 077 && printf '%s' "$text" > "$key")
    # zigame checks what it signed with the public half built into it, and writes nothing when the key
    # is another.
    env -i HOME="$work" "$work/$runtime" update sign "$files" "$version" "$key" \
        || die "zigame did not sign it (above: why). ZIGAME_UPDATE_KEY has to be the key whose public half is in src/package/update_release_key.zig. The first release with a new key in it is signed by hand, with the old key, by the zigame of the release before (docs/PACKAGING.md -> Signing a release's list)"
    rm -f "$key"

    # It names every file that was fetched, by the address people get it from, and nothing else.
    wanted="$(cd "$files" && for name in zigame-*; do
        [ "$name" = zigame-update.json ] || echo "$(digest "$name") https://github.com/$GITHUB_REPOSITORY/releases/download/$tag/$name"
    done | sort)"
    listed="$(jq -r '.targets[] | "\(.sha256) \(.url)"' "$files/zigame-update.json" | sort)"
    if [ "$listed" != "$wanted" ]; then
        printf 'the list names:\n%s\nthe release has:\n%s\n' "$listed" "$wanted"
        rm -f "$files/zigame-update.json"
        die "it does not name this release's files (above). A copy of the repository changes \`release_repository\` in src/package/runtimes.zig"
    fi
}

attach() {
    [ -f "$files/zigame-update.json" ] || die "there is none to attach"
    "$gh" release upload "$tag" "$files/zigame-update.json" --repo "$GITHUB_REPOSITORY" --clobber
    echo "zigame-update.json is on $tag"
    case "$flags" in
        *--prerelease*) ;;
        # Nobody has tried its downloads yet: a person makes it the latest, and points the
        # pre-release channel at it, once they have (the run's summary says how).
        *) return 0 ;;
    esac
    # Who chose pre-releases gets this one from now on.
    local said
    if said="$("$here/../release/channel_pre.sh" "$tag" --repo "$GITHUB_REPOSITORY" 2>&1)"; then
        echo "$said"
    else
        case "$said" in
            *"newer than $version: nothing changed"*) echo "::notice title=channel-pre stays as it is::$said" ;;
            *) echo "::error title=The pre-release channel does not name $tag::$said" >&2; exit 1 ;;
        esac
    fi
}

case "$verb" in
    gather) gather ;;
    sign) sign ;;
    attach) attach ;;
    *) usage ;;
esac
