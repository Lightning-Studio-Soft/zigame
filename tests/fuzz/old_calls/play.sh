#!/bin/sh
# zigame scene game shift 3 1 0 2
set -e
GAME="$PWD/game"
zigame scene "$GAME" shift 3 1 0 2 --fixed   # not today's: zigame picture game
"$HOME/zigame/zigame" scene 'my game' \
  shift 3 1 0 2 && zigame picture game; echo zigame scene shift
ci/zigame.exe picture game --out "a b.png" | tee log
sh -c 'zigame picture game' "zigame scene game move 3 1 0 2" "it's fine"
out=$(zigame picture game) || exit 1
