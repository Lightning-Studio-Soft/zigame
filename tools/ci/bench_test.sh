#!/usr/bin/env bash
# Tests for tools/ci/bench.sh: the benches make the projects they measure, so they run whether or
# not the play tests (tools/ci/harness.sh) ran before them in the job. zigame and zig are stand-ins.
#
#   bash tools/ci/bench_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/root/tools/ci"
cp tools/ci/bench.sh "$scratch/root/tools/ci/"

# As zigame does: `new` refuses a folder that is there, `bench` one that is not. A bench prints
# the counts of the two scenes and says on $BENCHED what it ran on.
cat > "$scratch/bin/zigame" <<'EOF2'
#!/usr/bin/env bash
case "$1" in
new)
    if [ -e "$2" ]; then echo "zigame: $2 is there already" >&2; exit 1; fi
    mkdir "$2" || exit 1
    ;;
bench)
    if [ ! -d "$2" ]; then echo "zigame: no such directory: $2" >&2; exit 1; fi
    echo "$2" >> "$BENCHED"
    case "$*" in
    *scenes/scale.json*) entities=10502 frames=120 ;;
    *) entities="${PLATFORMER_ENTITIES:-25}" frames=300 ;;
    esac
    echo "{\"frames\": $frames, \"entities\": $entities, \"regressed\": false, \"allocations_per_frame\": 1.5, \"ms_per_frame\": 2.5,"
    echo " \"physics\": 1, \"scripts\": 1, \"animation\": 1, \"particles\": 1, \"audio\": 1, \"render\": 1, \"ui\": 1}"
    ;;
*) echo "zigame: no such command: $1" >&2; exit 2 ;;
esac
EOF2
# `zig build fixtures ... -- --scale <project>` writes a scene into a project that is there.
cat > "$scratch/bin/zig" <<'EOF2'
#!/usr/bin/env bash
for project in "$@"; do :; done
[ -d "$project" ] || { echo "fixtures: no such directory: $project" >&2; exit 1; }
EOF2
chmod +x "$scratch/bin/zigame" "$scratch/bin/zig"

passed=0
failed=0

# expect <name> <exit code>: run the benches as the job would, from what is in $scratch/root.
expect() {
    local code
    BENCHED="$scratch/benched" PATH="$scratch/bin:$PATH" \
        bash "$scratch/root/tools/ci/bench.sh" "$scratch/bin/zigame" > "$scratch/out" 2>&1
    code=$?
    if [ "$code" -eq "$2" ]; then passed=$((passed + 1)); return; fi
    failed=$((failed + 1))
    echo "FAIL $1: exit $code, expected $2"
    tail -5 "$scratch/out"
}

expect "in a clean checkout, with no play tests before" 0
expect "a second time over what the first left" 0
rm -rf "$scratch/root/ci-projects"
mkdir -p "$scratch/root/ci-projects/platformer" "$scratch/root/ci-projects/empty"
touch "$scratch/root/ci-projects/platformer/ci.replay"
expect "after the play tests" 0
if [ -e "$scratch/root/ci-projects/platformer/ci.replay" ] && ! grep -qx "ci-projects/platformer" "$scratch/benched"; then
    passed=$((passed + 1))
else
    failed=$((failed + 1))
    echo "FAIL the play tests' own projects are left alone"
fi
PLATFORMER_ENTITIES=24 expect "a count that moved still fails" 1

echo "tools/ci/bench_test.sh: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
