#!/usr/bin/env bash
# What CI runs on a built zigame (docs/TESTING.md -> "CI"): the play tests of every template and
# example, the Phase 13 gate and the determinism check. It writes ci-projects/ at the root.
#
#   bash tools/ci/harness.sh zig-out/bin/zigame
#
# `CI` is set by GitHub Actions, and the harness reads it: frame budgets are MEASURED and logged
# here but never asserted, because a shared runner's scheduling stalls land inside whichever
# frame was unlucky (docs/TESTING.md -> "Performance"). Everything else is asserted as usual.
#
# Nothing here discards a stream. A silent `exit 1` cost a whole CI cycle: a run's own panic
# message was going to /dev/null, and the only clue left was the exit code. Keep every
# diagnostic, and print what the run actually said when it fails.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
ZIGAME="${1:?usage: tools/ci/harness.sh <zigame binary>}"

echo "::group::play tests"
rm -rf ci-projects && mkdir -p ci-projects
for template in empty sandbox3d platformer top_down_2d platformer_game; do
    echo "--- template $template"
    "$ZIGAME" new "ci-projects/$template" --template "$template" || exit 1
    "$ZIGAME" test "ci-projects/$template" || exit 1
done
# The finished example games the welcome sheet opens as a copy (docs/TEMPLATES.md ->
# "Examples"): each must check clean and pass its own play tests on a fresh copy.
for example in mushroom_forest sky_climb afterimage swarmfall; do
    echo "--- example $example"
    "$ZIGAME" new "ci-projects/$example" --example "$example" || exit 1
    "$ZIGAME" check "ci-projects/$example" || exit 1
    "$ZIGAME" test "ci-projects/$example" || exit 1
done
echo "::endgroup::"

# The Phase 13 gate's play test (docs/TESTING.md, src/ops/gate13_tests.zig): "the enemy
# sometimes falls through the floor". The same five files `zig build test` embeds build the same
# game through the CLI, twice: as reported, where the guard MUST fail and name the fall (a guard
# that passes on the bug guards nothing), and with the agent's fix, where every play test must
# pass. Both outputs are kept and printed when anything is off.
echo "::group::the Phase 13 gate"
bash src/ops/gate13/project.sh "$ZIGAME" ci-projects/gate13-bug || exit 1
if "$ZIGAME" test ci-projects/gate13-bug --filter enemy > gate13-bug.out 2>&1; then
    echo "::error::the guard passed on the broken walkway"; cat gate13-bug.out; exit 1
fi
if ! grep -q "the enemy fell through the floor" gate13-bug.out; then
    echo "::error::the guard failed, but not on the fall"; cat gate13-bug.out; exit 1
fi
bash src/ops/gate13/project.sh "$ZIGAME" ci-projects/gate13 --fixed || exit 1
if ! "$ZIGAME" test ci-projects/gate13 > gate13.out 2>&1; then
    echo "::error::the fixed game's play tests failed"; cat gate13.out; exit 1
fi
tail -3 gate13.out
echo "the guard fails on the bug and passes on the fix"
echo "::endgroup::"

# Determinism: the same replay, twice, must produce the same state digest on every frame. A
# divergence names the first frame that differs.
echo "::group::determinism"
cat > ci-projects/platformer/ci.replay << 'EOF'
{"zigame_replay":1,"scene":"scenes/main.json","seed":1,"step":0.016666668}
{"frame":0,"kind":"action","name":"right","phase":"hold"}
{"frame":30,"kind":"action","name":"jump","phase":"press","frames":1}
{"frame":120,"kind":"action","name":"up","phase":"hold"}
{"frame":200,"kind":"action","name":"right","phase":"release"}
EOF
replay_run() { # <run number>
    "$ZIGAME" run ci-projects/platformer --replay ci.replay --until 600 --digest \
        > "run$1.out" 2> "run$1.err"
    local code=$?
    if [ "$code" -ne 0 ]; then
        echo "::error::zigame run (replay $1) exited $code"
        echo "--- stderr ---"; cat "run$1.err"
        echo "--- stdout (first 20 lines) ---"; head -20 "run$1.out"
        return "$code"
    fi
    # An empty result is not grep's error to report: the line count below says it better,
    # with the run's own output next to it.
    grep -v '^info' < "run$1.out" > "run$1.txt" || true
}
replay_run 1 || exit 1
replay_run 2 || exit 1
lines=$(wc -l < run1.txt)
if [ "$lines" -lt 600 ]; then
    echo "::error::expected at least 600 digest lines, got $lines"
    echo "--- stdout ---"; head -20 run1.out
    echo "--- stderr ---"; cat run1.err
    exit 1
fi
if ! diff run1.txt run2.txt; then
    echo "::error::two runs of the same replay diverged"
    exit 1
fi
echo "600 frames, identical digests in both runs"
echo "::endgroup::"
