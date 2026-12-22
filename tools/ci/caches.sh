#!/usr/bin/env bash
# Whether main lacks the cache that pull requests use, for these packages (docs/TESTING.md -> "CI").
#
#   GH_TOKEN=<token with actions: read> bash tools/ci/caches.sh <hash of .zigversion> <hash of the pins>
#
# .github/actions/zig-setup names a build cache zig-cache-<os>-checks-<zig>-<pins>-<commit> and the
# packages zig-pkg-<os>-<pins>. A pull request restores Linux's two; a push to main saves them when
# one is missing for its pins, and the nightly run saves every system's. The repository holds 10 GB:
# saved on every push they pushed each other out, so a job found none and fetched and compiled it
# all again.
#
# Prints fill_linux=true|false for $GITHUB_OUTPUT. When it cannot tell, true: a cache too many
# costs less than one that is never saved. ZIGAME_CI_GH runs another gh (tools/ci/caches_test.sh).
set -uo pipefail

save() {
    echo "the cache is saved: $*" >&2
    echo fill_linux=true
    exit 0
}
zig="${1:-}"
pins="${2:-}"
repo="${GITHUB_REPOSITORY:-}"
[[ "$zig" =~ ^[0-9a-f]{64}$ && "$pins" =~ ^[0-9a-f]{64}$ ]] || save "'$zig' and '$pins' are not two hashes"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || save "'$repo' is not a repository"

keys="$("${ZIGAME_CI_GH:-gh}" api --paginate "repos/$repo/actions/caches?ref=refs/heads/main&key=zig-&per_page=100" \
    -q '.actions_caches[].key')" || save "the call failed with exit code $?"

missing=""
grep -qxF -- "zig-pkg-Linux-$pins" <<< "$keys" || missing="packages"
grep -qF -- "zig-cache-Linux-checks-$zig-$pins-" <<< "$keys" || missing="${missing:+$missing, }checks"
[ -z "$missing" ] || save "no cache on main for these packages: $missing"
echo fill_linux=false
