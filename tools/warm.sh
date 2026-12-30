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
  # build writes there when it checked one, so each tree has its own.
  cp -al "$from/o" "$tmp/o" 2>/dev/null || { rm -rf "$tmp/o"; cp -a "$from/o" "$tmp/o"; }
  cp -a "$from/h" "$tmp/h"
  mkdir -p "$cache/o" "$cache/tmp" # Zig makes tmp only when it compiles the build script, which is here already
  mv -n "$tmp"/o/* "$cache/o/"
  # Last, for a build looks up everything here: before its results are in place it finds nothing.
  [[ -e "$cache/h" ]] || mv "$tmp/h" "$cache/h"
  exit 0
fi

for word in "$@"; do case "$word" in -D*) ;; *) sed -n '5,7p' "$0" | sed 's/^# *//' >&2; exit 64 ;; esac; done
key="$(pins)"
mkdir -p "$store/$key"
ZIG_LOCAL_CACHE_DIR="$store/$key" tools/zig build libraries "$@"
# A watch runs with zigame-zig, which takes nothing that stock Zig compiled. Never with -fincremental here: that
# writes into finished results, and trees share them.
own="$(tools/zig --where -fincremental "$@" 2>/dev/null)"
[[ "$own" == "$(tools/zig --where -Doptimize=Debug "$@" 2>/dev/null)" ]] || ZIG_PINNED="$own" ZIG_LOCAL_CACHE_DIR="$store/$key" tools/zig build libraries "$@"
touch "$store/$key"
# The pins move on: the two newest stores stay.
newest | tail -n +3 | while read -r old; do rm -rf "$old"; done
echo "kept: $store/$key ($(du -sh "$store/$key" | cut -f1))"
