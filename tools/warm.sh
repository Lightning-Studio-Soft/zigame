#!/usr/bin/env bash
# A new worktree's first build without compiling the C libraries again (docs/COMMANDS.md -> "Build, test and
# the toolchain"): Jolt, SDL, Lua, FreeType and the rest are most of a first build, and the same in every tree.
#
#   tools/warm.sh [-D<option>...]   # fills this machine's store: once, and again when a dependency changed. With
#                                   # -Dtarget=x86_64-windows-gnu it adds what that build links
#   tools/warm.sh --into <cache>    # what tools/zig does by itself before the first build of a tree
#
# The store is an ordinary build cache in ~/.cache/zigame/warm (or $ZIGAME_WARM) with the `libraries` step's
# results alone, one for each set of pins. A build that starts from it still checks the content of every
# source file against what the store's results were made from, so an old store costs time and nothing else.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
store="${ZIGAME_WARM:-${XDG_CACHE_HOME:-$HOME/.cache}/zigame/warm}"
pins() { { cat .zigversion tools/zigame_zig.txt build.zig.zon vendor/*/build.zig.zon 2>/dev/null || true; } | git hash-object --stdin | cut -c1-16; }
newest() { ls -1dt "$store"/*/ 2>/dev/null || true; }

if [[ "${1:-}" == --into ]]; then
  cache="$2"
  from="$store/$(pins)"
  [[ -d "$from/h" ]] || from="$(newest | head -1)"
  [[ -n "$from" && -d "$from/h" && ! -e "$cache/h" ]] || exit 0
  mkdir -p "$cache"
  tmp="$(mktemp -d "$cache/warm.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  # Finished results are never written again, so they are linked, not copied. The manifests in h/ are: a
  # build writes there when it checked one, so each tree has its own. In c/ are the configurations Zig keeps
  # when a build script allows it; h/ names them too.
  cp -a "$from/h" "$tmp/h"
  [[ ! -d "$from/c" ]] || cp -a "$from/c" "$tmp/c"
  cp -al "$from/o" "$tmp/o" 2>/dev/null || { rm -rf "$tmp/o"; cp -a "$from/o" "$tmp/o"; }
  mkdir -p "$cache/o" "$cache/tmp" # Zig makes tmp only when it compiles the build script, which is here already
  [[ ! -d "$tmp/c" || -e "$cache/c" ]] || mv "$tmp/c" "$cache/c"
  mv -n "$tmp"/o/* "$cache/o/"
  # Last, for a build looks up everything here: before its results are in place it finds nothing.
  [[ -e "$cache/h" ]] || mv "$tmp/h" "$cache/h"
  exit 0
fi

for word in "$@"; do case "$word" in -D*) ;; *) sed -n '5,7p' "$0" | sed 's/^# *//' >&2; exit 64 ;; esac; done
key="$(pins)"
# Filled under a name nobody looks for, and put in its place when it is whole: a tree that starts meanwhile
# would take manifests that name what isn't there yet, and never build again. It is always the same name, for
# SDL's objects are kept under the path of the cache they were made in.
new="$store/.filling"
mkdir -p "$store"
find "$new" -maxdepth 0 -mmin +60 -exec rm -rf {} + 2>/dev/null || true # left by one that was killed
mkdir "$new" 2>/dev/null || { echo "another tools/warm.sh fills the store; if none runs, remove $new" >&2; exit 1; }
trap 'rm -rf "$new" "$new.old"' EXIT
[[ ! -d "$store/$key/h" ]] || tools/warm.sh --into "$new"
export ZIG_LOCAL_CACHE_DIR="$new"
ZIGAME_WARM=/nowhere tools/zig build libraries "$@"
# A watch runs with zigame-zig, which takes nothing that stock Zig compiled. Never with -fincremental here: that
# writes into finished results, and trees share them.
own="$(tools/zig --where -fincremental "$@" 2>/dev/null)"
[[ "$own" == "$(tools/zig --where -Doptimize=Debug "$@" 2>/dev/null)" ]] || ZIG_PINNED="$own" tools/zig build libraries "$@"
[[ ! -d "$store/$key" ]] || mv "$store/$key" "$new.old"
mv "$new" "$store/$key"
touch "$store/$key"
# The pins move on: the two newest stores stay.
newest | tail -n +3 | while read -r old; do rm -rf "$old"; done
echo "kept: $store/$key ($(du -sh "$store/$key" | cut -f1))"
