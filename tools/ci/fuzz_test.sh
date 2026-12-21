#!/usr/bin/env bash
# Tests for tools/ci/fuzz.sh: its seed (FUZZ_SEED, else the run number), and its coverage-guided
# runs: each target runs for its own budget, a run that ends its budget passes, one the clock stops
# passes with a warning that names it, and only a finding fails, printing its input and the command
# that runs it again. Zig is a fake here.
#
#   bash tools/ci/fuzz_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
passed=0
failed=0
ok() { passed=$((passed + 1)); }
fail() { # <name> [output file]
    echo "FAIL $1"
    [ -n "${2:-}" ] && sed 's/^/  | /' "$2" | tail -12
    failed=$((failed + 1))
}

# The real table names exactly the real targets.
real_targets="$(grep -o 'coverageGuided("[a-z0-9_]*")' src/fuzz/fuzz_tests.zig | sed 's/coverageGuided("\(.*\)")/\1/' | sort)"
real_budgets="$(grep -v '^[[:space:]]*\(#\|$\)' tools/ci/fuzz_budgets.txt | awk '{ print $1 }' | sort)"
if [ "$real_targets" = "$real_budgets" ] && [ -n "$real_targets" ]; then ok; else
    echo "FAIL tools/ci/fuzz_budgets.txt names every coverage-guided target once, and nothing else"
    diff <(echo "$real_targets") <(echo "$real_budgets") | sed 's/^/  | /'
    failed=$((failed + 1))
fi
if grep -v '^[[:space:]]*\(#\|$\)' tools/ci/fuzz_budgets.txt | awk 'NF < 2 || $2 !~ /^[0-9]+$/ || $2 < 1 { bad = 1 } END { exit !bad }'; then
    echo "FAIL every line of tools/ci/fuzz_budgets.txt is <target> <iterations>"
    failed=$((failed + 1))
else ok; fi

# A tree of its own: the script, a budget table and the list of targets.
tree="$scratch/tree"
mkdir -p "$tree/tools/ci" "$tree/src/fuzz" "$scratch/bin"
cp tools/ci/fuzz.sh "$tree/tools/ci/"
for target in alpha beta gamma delta; do
    echo "    try coverageGuided(\"$target\");"
done > "$tree/src/fuzz/fuzz_tests.zig"
cat > "$tree/tools/ci/fuzz_budgets.txt" <<'EOF'
# target iterations
alpha 5000
beta 5000
gamma 300
delta 300
EOF

# The fake zig: logs each call, and plays the fuzzer: a finding in FAKE_FIND, a run that outlives
# the clock in FAKE_SLOW, else a report. Like the pinned Zig's build runner under --fuzz=<limit>, it
# reports a finding and still exits 0 (only its words tell), and its report has one entry for the
# whole run, named after its first target, with counts kept from earlier runs (1000 runs before).
cat > "$scratch/bin/zig" <<'EOF'
#!/usr/bin/env bash
fuzz=""
for arg in "$@"; do case "$arg" in --fuzz=*) fuzz="${arg#--fuzz=}" ;; esac; done
echo "only=${ZIGAME_FUZZ_ONLY:-} fuzz=$fuzz" >> "$FAKE_LOG"
[ -z "$fuzz" ] && { echo "corpus seed=${ZIGAME_FUZZ_SEED:-}" >> "$FAKE_LOG"; echo "fuzz: alpha: 10 cases (5 accepted, 5 refused)"; exit 0; }
[ "$fuzz" = 1 ] && exit 0
for target in ${ZIGAME_FUZZ_ONLY:-}; do
    if [ "$target" = "${FAKE_FIND:-}" ]; then
        mkdir -p .zig-cache/f
        printf '\004\000\000\000BOOMtail' > .zig-cache/f/crash
        echo "fuzz: $target: oracle (a property the target checks failed)"
        echo "failed with error.FuzzFinding"
        echo "error: test 'fuzz.fuzz_tests.test.fuzz: $target, coverage-guided' exited with code 1; input saved to '$PWD/.zig-cache/f/crash'"
    fi
    [ "$target" = "${FAKE_SLOW:-}" ] && sleep 30
done
echo "======= FUZZING REPORT ======="
set -- ${ZIGAME_FUZZ_ONLY:-}
printf 'Step: run test fuzz\nFuzz test: "fuzz.fuzz_tests.test.fuzz: %s, coverage-guided" (1f)\nRuns: 1000 -> %s\nUnique runs: 0 -> 9\nCoverage: 90/400 -> 100/400 (25.00%%)\n------------------------------\n' "$1" "$((1000 + fuzz * $#))"
echo "Build Summary: 48/48 steps succeeded; 502/572 tests passed (70 skipped)"
EOF
chmod +x "$scratch/bin/zig"
# A Mac has no `timeout`, which the coverage-guided runs go through (CI runs them on Linux): a
# stand-in that runs the command without a limit, so the tests of everything else run there too.
# The clock test below needs the real one and skips without it.
if ! command -v timeout > /dev/null; then
    printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' > "$scratch/bin/timeout"
    chmod +x "$scratch/bin/timeout"
fi

# run <name>: fuzz.sh's coverage-guided runs in the tree, with the fake zig; sets $code and $out.
run() {
    export FAKE_LOG="$scratch/log-$1"
    out="$scratch/out-$1"
    : > "$FAKE_LOG"
    rm -rf "$tree/.zig-cache" "$tree"/fuzz-*
    PATH="$scratch/bin:$PATH" TARGETS=all ITERATIONS=10 GUIDED=true bash "$tree/tools/ci/fuzz.sh" > "$out" 2>&1
    code=$?
}

run budgets
if [ "$code" = 0 ] && grep -qx "only=alpha beta fuzz=5000" "$FAKE_LOG" && grep -qx "only=gamma delta fuzz=300" "$FAKE_LOG" &&
    [ "$(grep -c 'fuzz=5000\|fuzz=300' "$FAKE_LOG")" = 2 ]; then ok; else
    fail "the targets with the same budget run together, once, for that budget, and pass" "$out"; cat "$FAKE_LOG"
fi
if grep -qxF "  the group: 10000 runs, coverage 100/400 (25.00%)" "$out" && grep -qxF "  the group: 600 runs, coverage 100/400 (25.00%)" "$out"; then ok; else
    fail "a run that ends its budget prints each group's runs this time and its coverage" "$out"
fi

export FAKE_FIND=gamma
run finding
unset FAKE_FIND
if [ "$code" = 1 ] && grep -q "::error::the coverage-guided fuzzer found something in gamma" "$out"; then ok; else
    fail "a finding fails, naming its target" "$out"
fi
if grep -qx "$(printf 'BOOM' | base64)" "$out" && [ "$(cat "$tree/fuzz-finding-gamma.bin")" = BOOM ] &&
    grep -q "ZIGAME_FUZZ_ONLY=gamma ZIGAME_FUZZ_INPUT=fuzz-finding-gamma.bin zig build fuzz" "$out"; then ok; else
    fail "a finding prints its input as the target saw it (the length in front read, the bytes past it dropped) and the command that runs it again" "$out"
fi
if grep -qx "only=alpha beta fuzz=5000" "$FAKE_LOG"; then ok; else
    fail "the other targets still run after a finding" "$out"
fi

if [ ! -e "$scratch/bin/timeout" ]; then
    export FAKE_SLOW=alpha
    GUIDED_SECONDS=2 run slow
    unset FAKE_SLOW
    if [ "$code" = 0 ] && grep -q "::warning::the coverage-guided fuzzer did not finish alpha beta gamma delta" "$out"; then ok; else
        fail "a run the clock stops passes, with a warning that names every target that did not finish" "$out"
    fi
else
    echo "skip: no timeout command here, so the clock test does not run"
fi

# The seed: FUZZ_SEED when it is set (ci.yml fixes it on a pull request, in the merge queue and on
# main), else the run number; the command that reproduces a finding names the one that ran.
FUZZ_SEED=0x2160F022 GITHUB_RUN_NUMBER=77 run fixed-seed
if [ "$code" = 0 ] && grep -qx "corpus seed=0x2160F022" "$FAKE_LOG" && grep -q "ZIGAME_FUZZ_SEED=0x2160F022 " "$out"; then ok; else
    fail "a set FUZZ_SEED is the seed corpus mode runs and prints, not the run number" "$out"
fi
FUZZ_SEED= GITHUB_RUN_NUMBER=77 run run-number-seed
if [ "$code" = 0 ] && grep -qx "corpus seed=77" "$FAKE_LOG" && grep -q "ZIGAME_FUZZ_SEED=77 " "$out"; then ok; else
    fail "with FUZZ_SEED empty, the seed is the run number" "$out"
fi

printf 'alpha 5000\n' > "$tree/tools/ci/fuzz_budgets.txt"
run missing
if [ "$code" = 1 ] && grep -q "::error::tools/ci/fuzz_budgets.txt has no budget for: beta delta gamma" "$out"; then ok; else
    fail "a target with no budget fails before anything runs, by name" "$out"
fi

echo "tools/ci/fuzz_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
