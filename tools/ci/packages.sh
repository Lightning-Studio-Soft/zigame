#!/usr/bin/env bash
# CI's own copy of the pinned packages (docs/TESTING.md -> "CI").
#
#   tools/ci/packages.sh list [zig-pkg]        every package the manifests reach, sorted
#   tools/ci/packages.sh name                  the asset that holds them: zig-pkg-<digest>.tar.gz
#   tools/ci/packages.sh pack <zig-pkg> <out>  write that asset from a zig-pkg/ that has them
#   tools/ci/packages.sh verify [zig-pkg]      check each one against its hash, with Zig's own code
#   tools/ci/packages.sh restore               put the missing ones in zig-pkg/ from the asset
#
# The packages come from GitHub, Codeberg and tarball sites (FreeType's is GNU Savannah); when one
# is down and CI's cache misses, every job fails. So the release `ci-packages` of this repository
# holds one asset per set of pins, and `restore` takes what is missing from it.
#
# list: every `.hash` in build.zig.zon, in the folders it names by `.path`, and in the manifest of
# every package reached. A lazy one is listed when the zig-pkg/ holds it: a build fetches one only
# for a target or an option that asks for it (Windows' wgpu-native, Lua 5.4 but not Lua 5.1), and
# dvui names backends zigame never builds. So pack from a zig-pkg/ that builds for Linux, Windows
# and macOS have filled; the lazy ones it lacks are named on stderr. A missing package that is not
# lazy is an error.
#
# name: the digest is the SHA-256 of the sorted hashes the repository's own manifests name. A
# package's hash covers its own build.zig.zon, so those fix every package below them, and CI can
# name the asset before any package is here. A changed pin names another asset.
#
# pack: the package folders as Zig stores them, licences included, and the repository's
# THIRD_PARTY_NOTICES.md beside them, since some packages (wgpu-native's builds) carry none.
#
# restore: reads nothing when every package is here. Otherwise it takes the asset named for these
# pins (ZIGAME_CI_PACKAGES_FROM, a URL or a folder, says where from), and a package goes into
# zig-pkg/ only when Zig's own hash of it is its folder's name: Zig uses a package it finds there
# without hashing it again. `zig fetch --debug-hash <folder>` copies the folder, applies its
# manifest's `paths`, hashes what is left and prints every file it hashed, then the hash; a folder
# that holds a file outside that list is refused too, since Zig would have deleted it. Refused
# packages fail the run (exit 1) after the others are in. No asset for these pins, or one that
# cannot be read, is said and exits 0: the build then fetches from the network as before. ZIG names
# the Zig that hashes (tools/zig by default).
set -uo pipefail
# Git Bash's own find, sort and tar: on a Windows runner System32's come first, and are others.
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) PATH="/usr/bin:$PATH" ;; esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
zig="${ZIG:-$root/tools/zig}"
from="${ZIGAME_CI_PACKAGES_FROM:-https://github.com/Lightning-Studio-Soft/zigame/releases/download/ci-packages}"

usage() {
    echo "usage: tools/ci/packages.sh list [zig-pkg] | name | pack <zig-pkg> <out> | verify [zig-pkg] | restore" >&2
    exit 2
}

sha256() { if command -v sha256sum > /dev/null; then sha256sum; else shasum -a 256; fi | cut -c1-64; }

# The dependencies in the manifest in folder $1: `hash <h> lazy|eager` and `path <p> lazy|eager`.
# A dependency is the fields between a `{` and the next `}`; comments go first (a `//` at a line's
# start, or after a space with no quote behind it, so a URL's `://` stays).
deps_of() {
    [ -f "$1/build.zig.zon" ] || return 0
    sed -e 's|^[[:space:]]*//.*$||' -e 's|[[:space:]]//[^"]*$||' "$1/build.zig.zon" | tr '\r\n\t' '   ' | tr '}' '\n' |
        sed 's/.*{//' | awk '
            function value(field) {
                if (!match($0, "\\." field " *= *\"[^\"]*\"")) return ""
                v = substr($0, RSTART, RLENGTH)
                sub(/^[^"]*"/, "", v)
                sub(/"$/, "", v)
                return v
            }
            {
                lazy = ($0 ~ /\.lazy *= *true/) ? "lazy" : "eager"
                if ((h = value("hash")) != "") print "hash", h, lazy
                else if ((p = value("path")) != "") print "path", p, lazy
            }'
}

# walk [zig-pkg]: from the repository's manifest, every package reached, entering each one the
# zig-pkg/ holds: `here <h>` once for each held, `missing <h> lazy|eager` for each time an absent one
# is named. With no zig-pkg it stays in the repository and prints `root <h>` for each hash its own
# manifests name.
walk() {
    local pkgs="${1:-}" queue=("$root") seen=" " dirs=" " i=0 dir kind value lazy next
    while [ "$i" -lt "${#queue[@]}" ]; do
        dir="${queue[$i]}"
        i=$((i + 1))
        while read -r kind value lazy; do
            if [ "$kind" = path ]; then
                # Zig keeps a path inside its package; so does this.
                case "/$value/" in //* | */../*) continue ;; esac
                next="$dir/$value"
                [[ "$dirs" == *" $next "* ]] && continue
                dirs="$dirs$next "
                [ -d "$next" ] && queue+=("$next")
                continue
            fi
            # A hash names a folder: letters, digits and `_.+-`, never starting with a dot.
            [[ "$value" =~ ^[A-Za-z0-9_][A-Za-z0-9_.+-]*$ ]] || { echo "not a package hash: '$value' in $dir/build.zig.zon" >&2; continue; }
            if [ -z "$pkgs" ]; then
                [[ "$seen" == *" $value "* ]] || echo "root $value"
            elif [ ! -d "$pkgs/$value" ]; then
                echo "missing $value $lazy"
            elif [[ "$seen" != *" $value "* ]]; then
                echo "here $value"
                queue+=("$pkgs/$value")
            fi
            seen="$seen$value "
        done < <(deps_of "$dir")
    done
}


cmd_list() {
    local pkgs="${1:-$root/zig-pkg}" found eager lazy
    found="$(walk "$pkgs")"
    eager="$(awk '$1 == "missing" && $3 == "eager" { print $2 }' <<< "$found" | LC_ALL=C sort -u)"
    if [ -n "$eager" ]; then
        echo "$pkgs lacks these, which are not lazy:" >&2
        sed 's/^/  /' <<< "$eager" >&2
        return 1
    fi
    lazy="$(awk '$1 == "missing" && $3 == "lazy" { print $2 }' <<< "$found" | LC_ALL=C sort -u)"
    if [ -n "$lazy" ]; then
        echo "lazy, and not in $pkgs (no build there asked for them), so not listed:" >&2
        sed 's/^/  /' <<< "$lazy" >&2
    fi
    awk '$1 == "here" { print $2 }' <<< "$found" | LC_ALL=C sort
}

asset_name() {
    echo "zig-pkg-$(walk | cut -d' ' -f2 | LC_ALL=C sort | sha256 | cut -c1-16).tar.gz"
}

cmd_pack() {
    [ $# = 2 ] || usage
    local pkgs="$1" out="$2" list owner=() notices="THIRD_PARTY_NOTICES.md"
    list="$(cmd_list "$pkgs")" || { echo "pack: not every package is in $pkgs, so $out is not written" >&2; return 1; }
    if [ ! -f "$root/$notices" ]; then
        echo "pack: $root/$notices is not there, so $out is not written" >&2
        return 1
    fi
    # No user or group name of the machine that packed it.
    case "$(tar --version 2> /dev/null)" in *GNU*) owner=(--owner=0 --group=0 --numeric-owner) ;; esac
    # The notices go last, from the root: $root is absolute, and a relative -C would count from the
    # one before it.
    # shellcheck disable=SC2086 # one hash per word
    tar -czf "$out.part" ${owner[@]+"${owner[@]}"} -C "$pkgs" $list -C "$root" "$notices" || {
        rm -f "$out.part"
        return 1
    }
    mv "$out.part" "$out"
    echo "$out: $(wc -l <<< "$list" | tr -d ' ') packages and $notices, $(du -h "$out" | cut -f1)"
}

# verify_one <folder> <hash>: whether the folder is the package named <hash>; prints why not.
verify_one() {
    local dir="$1" want="$2" report got hashed held out errors
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        echo "is not a folder"
        return 1
    fi
    # The report is stdout, so a warning on stderr is not taken for the hash. It goes to a file:
    # on Windows the build runner `zig fetch` starts fails partway (exit 3) through a long report
    # written to a pipe.
    out="$(mktemp)"
    errors="$(mktemp)"
    if ! "$zig" fetch --debug-hash "$dir" > "$out" 2> "$errors"; then
        echo "could not be hashed: $(tail -2 "$errors" | tr '\n' ' ')"
        rm -f "$out" "$errors"
        return 1
    fi
    report="$(tr -d '\r' < "$out")"
    rm -f "$out" "$errors"
    got="$(tail -1 <<< "$report")"
    if [ "$got" != "$want" ]; then
        echo "hashes to $got"
        return 1
    fi
    hashed="$(sed -nE 's/^(file|link): [0-9a-f]+: //p' <<< "$report" | LC_ALL=C sort)"
    held="$(cd "$dir" && find . \( -type f -o -type l \) | sed 's|^\./||' | LC_ALL=C sort)"
    if [ "$hashed" != "$held" ]; then
        local extra
        extra="$(not_in "$hashed" "$held")"
        if [ -n "$extra" ]; then
            echo "holds files its hash leaves out: $extra"
        else
            echo "holds fewer files than its hash names: $(not_in "$held" "$hashed")"
        fi
        return 1
    fi
}

# not_in <list> <lines>: the first three of <lines> that are not in <list>, on one line. No process
# substitution and no reader that stops early: Git Bash on Windows can hang on either.
not_in() {
    local list
    list="$(mktemp)"
    printf '%s\n' "$1" > "$list"
    printf '%s\n' "$2" | grep -vxF -f "$list" | sed -n '1,3p' | tr '\n' ' '
    rm -f "$list"
}

# Zig's global cache, where `zig fetch` leaves each package it hashed as p/<hash>.tar.gz.
global_cache() {
    local dir
    dir="$("$zig" env 2> /dev/null | sed -nE 's/^[[:space:]]*\.global_cache_dir = "(.*)",$/\1/p' | sed 's/\\\\/\\/g')"
    if [ -n "$dir" ] && command -v cygpath > /dev/null; then dir="$(cygpath -u "$dir")"; fi
    echo "$dir"
}

# The hashing goes through the runner's own global cache, so the build that follows reuses the
# build runner it compiled; what it left there is taken out again.
cache_before=""
cache_dir=""
note_cache() {
    cache_dir="$(global_cache)"
    [ -n "$cache_dir" ] && cache_before="$(ls "$cache_dir/p" 2> /dev/null)"
}
tidy_cache() {
    local f
    [ -n "$cache_dir" ] && [ -d "$cache_dir/p" ] || return 0
    for f in $(ls "$cache_dir/p"); do
        [[ "$f" == *.tar.gz ]] && ! grep -qxF "$f" <<< "$cache_before" && rm -f "$cache_dir/p/$f"
    done
}

cmd_verify() {
    local pkgs="${1:-$root/zig-pkg}" list h why bad=0
    list="$(cmd_list "$pkgs")" || return 1
    note_cache
    for h in $list; do
        if why="$(verify_one "$pkgs/$h" "$h")"; then echo "ok $h"; else echo "::error::$h $why"; bad=1; fi
    done
    tidy_cache
    return "$bad"
}

# fetch_asset <name> <file>: the asset into <file>; says why not and fails when there is none.
fetch_asset() {
    local code
    case "$from" in
        http://* | https://*)
            code="$(curl -sSL --retry 3 --retry-delay 5 --connect-timeout 20 -w '%{http_code}' -o "$2" "$from/$1" 2> "$2.err")"
            case "$code" in
                200) return 0 ;;
                404) echo "no $1 in $from: the build fetches the packages itself" ;;
                *) echo "::warning::$from/$1 could not be downloaded (HTTP $code $(head -1 "$2.err")); the build fetches the packages itself" ;;
            esac
            return 1
            ;;
        *)
            if [ -f "$from/$1" ]; then cp "$from/$1" "$2"; return 0; fi
            echo "no $1 in $from: the build fetches the packages itself"
            return 1
            ;;
    esac
}

tmp=""
cmd_restore() {
    local pkgs="$root/zig-pkg" missing name h why moved refused=0
    mkdir -p "$pkgs"
    missing="$(walk "$pkgs" | awk '$1 == "missing" { print $2 }' | LC_ALL=C sort -u)"
    if [ -z "$missing" ]; then
        echo "every package is here"
        return 0
    fi
    name="$(asset_name)"
    echo "$(wc -l <<< "$missing" | tr -d ' ') package(s) missing, and any they name; taking them from $name"
    # In zig-pkg/ itself, so a package moves in by a rename.
    tmp="$(mktemp -d "$pkgs/.restore-XXXXXX")" || return 1
    trap 'rm -rf "$tmp"' EXIT
    fetch_asset "$name" "$tmp/asset.tar.gz" || return 0
    mkdir "$tmp/x"
    # A package may hold a link (HarfBuzz does); Zig makes it a real one on Windows too.
    case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) export MSYS="${MSYS:+$MSYS }winsymlinks:nativestrict" ;; esac
    if ! tar -xzf "$tmp/asset.tar.gz" -C "$tmp/x" 2> "$tmp/tar.err"; then
        echo "::warning::$name could not be unpacked ($(grep -m1 . "$tmp/tar.err")); the build fetches the packages itself"
        return 0
    fi
    rm -f "$tmp/asset.tar.gz"
    note_cache
    # A package that comes in may name more; walk again until nothing more comes from the asset.
    moved=1
    while [ "$moved" = 1 ]; do
        moved=0
        for h in $(walk "$pkgs" | awk '$1 == "missing" { print $2 }' | LC_ALL=C sort -u); do
            [ -e "$tmp/x/$h" ] || [ -L "$tmp/x/$h" ] || continue
            if why="$(verify_one "$tmp/x/$h" "$h")"; then
                mv "$tmp/x/$h" "$pkgs/$h" && echo "restored $h" && moved=1
            else
                echo "::error::refused $h from $name: it $why"
                rm -rf "${tmp:?}/x/$h"
                refused=1
            fi
        done
    done
    tidy_cache
    missing="$(walk "$pkgs" | awk '$1 == "missing" { print $2 }' | LC_ALL=C sort -u)"
    [ -z "$missing" ] || echo "$(wc -l <<< "$missing" | tr -d ' ') package(s) still not here (lazy ones no build here asked for, or new pins): the build fetches any it needs"
    return "$refused"
}

case "${1:-}" in
    list) shift; [ $# -le 1 ] || usage; cmd_list "$@" ;;
    name) [ $# = 1 ] || usage; asset_name ;;
    pack) shift; cmd_pack "$@" ;;
    verify) shift; [ $# -le 1 ] || usage; cmd_verify "$@" ;;
    restore) [ $# = 1 ] || usage; cmd_restore ;;
    *) usage ;;
esac
