#!/usr/bin/env bash
# Which runners' caches main is missing for these packages (docs/TESTING.md -> "CI").
#
#   GH_TOKEN=<token with actions: read> bash tools/ci/caches.sh <hash of .zigversion> <hash of the pins>
#
# .github/actions/zig-setup names a build cache zig-cache-<os>-<kind>-<zig>-<pins>-<commit> and the
# packages zig-pkg-<os>-<pins>. A push to main saves a runner's caches only when one of them is
# missing for its pins: together they are over 6 GB, the repository holds 10, and saved on every
# push they pushed each other out, so a job found none and fetched and compiled it all again.
#
# Prints fill_linux, fill_windows and fill_macos, each true or false, for $GITHUB_OUTPUT. When it
# cannot tell, true: a cache too many costs less than one that is never saved. ZIGAME_CI_GH runs
# another gh (tools/ci/caches_test.sh).
set -uo pipefail

all() {
    echo "every cache is saved: $*" >&2
    printf 'fill_linux=true\nfill_windows=true\nfill_macos=true\n'
    exit 0
}
zig="${1:-}"
pins="${2:-}"
repo="${GITHUB_REPOSITORY:-}"
[[ "$zig" =~ ^[0-9a-f]{64}$ && "$pins" =~ ^[0-9a-f]{64}$ ]] || all "'$zig' and '$pins' are not two hashes"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || all "'$repo' is not a repository"

keys="$("${ZIGAME_CI_GH:-gh}" api --paginate "repos/$repo/actions/caches?ref=refs/heads/main&key=zig-&per_page=100" \
    -q '.actions_caches[].key')" || all "the call failed with exit code $?"

# fill <os as the key names it> <kinds>
fill() {
    local kind missing=""
    grep -qxF -- "zig-pkg-$1-$pins" <<< "$keys" || missing="packages"
    for kind in $2; do
        grep -qF -- "zig-cache-$1-$kind-$zig-$pins-" <<< "$keys" || missing="${missing:+$missing, }$kind"
    done
    if [ -n "$missing" ]; then
        echo "$1: no cache on main for these packages: $missing" >&2
        echo true
    else
        echo false
    fi
}
printf 'fill_linux=%s\n' "$(fill Linux "core rest checks fuzz")"
printf 'fill_windows=%s\n' "$(fill Windows "core rest checks")"
printf 'fill_macos=%s\n' "$(fill macOS "core rest checks")"
