#!/usr/bin/env bash
# The Phase 13 gate's project, built through the CLI doors (docs/TESTING.md, src/ops/gate13_tests.zig): a platformer with an east
# walkway and a guard on it. The walkway is Platform 1 duplicated and scaled
# three times along X with the gizmo, so its Collider -- `scaled` off, sized
# for the 3 m platform -- covers only the middle third of what is drawn, and the
# guard falls through the visible floor the moment it walks off that third.
#
#   project.sh <zigame> <dir>            the game as the bug was reported
#   project.sh <zigame> <dir> --fixed    ...and the fix the agent made
#
# The same five files the gate test embeds are the only inputs, so the CI job
# and `zig build test` can never be about two different games.
set -euo pipefail

zigame="$1"
dir="$2"
fixed="${3:-}"
here="$(cd "$(dirname "$0")" && pwd)"

"$zigame" new "$dir" --template platformer >/dev/null
# The template's own behaviours live in packages/ since D32, so a new
# platformer has no scripts/ folder to copy into.
mkdir -p "$dir/scripts"
cp "$here/enemy.lua" "$dir/scripts/enemy.lua"
cp "$here/enemy_test.lua" "$dir/tests/enemy.lua"
walkway=$("$zigame" scene "$dir" spawn Walkway "$(cat "$here/walkway.json")" | sed -n 's/^spawned \([0-9][0-9]*\) .*/\1/p')
"$zigame" scene "$dir" spawn Enemy "$(cat "$here/enemy.json")" >/dev/null
if [ -z "$walkway" ]; then
  echo "project.sh: the walkway was not spawned" >&2
  exit 1
fi
if [ "$fixed" = "--fixed" ]; then
  "$zigame" scene "$dir" set "$walkway" Collider "$(cat "$here/fix.json")" >/dev/null
fi
echo "gate 13 project: $dir (walkway $walkway${fixed:+, fixed})"
