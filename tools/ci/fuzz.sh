#!/usr/bin/env bash
# CI's fuzzing (docs/TESTING.md -> "Fuzzing"), as ci.yml's environment asks:
#
#   TARGETS         `all`, or target names (`.name` in src/fuzz/targets/*.zig), space-separated
#   ITERATIONS      variants of each target's corpus to run
#   GUIDED          `true`: then Zig's coverage-guided fuzzer (64-bit Linux only) over every target,
#                   each for the iterations tools/ci/fuzz_budgets.txt gives it
#   GUIDED_MINUTES  minutes from this script's start after which no coverage-guided run goes on
#                   (default 40); set it below the step's timeout, which is for a hang
#   FUZZ_SEED       where corpus mode starts (decimal or 0x...); unset or empty, the run number.
#                   ci.yml fixes it on a pull request, in the merge queue and on main, so a run
#                   there fails only for what its change brought; the nightly run explores
#
# Only a finding fails: a crash, a failed check, an input over its memory or time, a hang (the
# harness's watchdog ends a case after 60 s and names it). A coverage-guided run that ends its
# iterations passes. One still running at GUIDED_MINUTES is stopped and passes with a warning that
# names the targets that did not finish: a runner slower than the budgets assume is not a bug.
# The budgets are measured (the header of tools/ci/fuzz_budgets.txt says how).
#
# The seed is printed with the command that reproduces a finding. Nothing is discarded: a failing
# run's output is printed, with the input it failed on (a crash cannot report its own input: corpus
# mode keeps it in ZIGAME_FUZZ_CURRENT, Zig's fuzzer in .zig-cache/f/crash), and the command that
# runs that input again.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
targets="${TARGETS:?TARGETS: all, or target names}"
iterations="${ITERATIONS:?ITERATIONS: variants per target}"
seed="${FUZZ_SEED:-${GITHUB_RUN_NUMBER:-1}}"
script_started=$(date +%s)

corpus() { # [target]
    # `${only[@]+…}`: a Mac's bash 3.2 calls an empty array unbound under `set -u`.
    local only=(${1:+"ZIGAME_FUZZ_ONLY=$1"})
    echo "fuzz ${1:-every target}, seed $seed -- reproduce with: ${only[*]:+${only[*]} }ZIGAME_FUZZ_SEED=$seed ZIGAME_FUZZ_ITERATIONS=$iterations zig build fuzz"
    if ! env ${only[@]+"${only[@]}"} ZIGAME_FUZZ_SEED="$seed" ZIGAME_FUZZ_ITERATIONS="$iterations" \
        ZIGAME_FUZZ_CURRENT=fuzz-current.bin zig build fuzz --summary line > fuzz-corpus.out 2>&1; then
        echo "::error::corpus-mode fuzzing found something (${1:-every target}, seed $seed)"
        cat fuzz-corpus.out
        echo "--- the last input run (a crash leaves it here) ---"
        od -A d -c fuzz-current.bin | head -60
        return 1
    fi
    grep "cases (" fuzz-corpus.out || true
}

# The targets Zig's fuzzer drives: one `coverage-guided` test each in src/fuzz/fuzz_tests.zig.
guided_targets() {
    grep -o 'coverageGuided("[a-z0-9_]*")' src/fuzz/fuzz_tests.zig | sed 's/coverageGuided("\(.*\)")/\1/'
}

# The budgets, "<target> <iterations>" per line, in the order they run: the targets with the same
# budget run together, in one process (the fuzzer takes turns between them).
budgets() {
    grep -v '^[[:space:]]*\(#\|$\)' tools/ci/fuzz_budgets.txt | awk '{ print $1, $2 }'
}

# What Zig's fuzzer found: the output, the input (what `std.testing.Smith` hands the target: a
# little-endian u32 length, then at most that many of the bytes after it) and the command that
# runs it again in corpus mode.
finding() { # <group's output file> <exit code>
    local out="$1" code="$2" target saved length
    target="$(grep -oE 'fuzz: [a-z0-9_]+, coverage-guided' "$out" | head -1 | sed 's/fuzz: \(.*\), coverage-guided/\1/')"
    echo "::error::the coverage-guided fuzzer found something in ${target:-a target} (exit $code)"
    cat "$out"
    saved="$(grep -oE "input saved to '[^']+'" "$out" | head -1 | sed "s/input saved to '\(.*\)'/\1/")"
    if [ -n "$saved" ] && [ -f "$saved" ]; then
        length="$(od -An -tu4 -N4 "$saved" | tr -d ' ')"
        tail -c +5 "$saved" | head -c "${length:-0}" > "fuzz-finding-${target:-unknown}.bin"
        echo "--- the input ($(wc -c < "fuzz-finding-${target:-unknown}.bin") bytes), base64 ---"
        base64 < "fuzz-finding-${target:-unknown}.bin" # from stdin: a Mac's base64 takes no file name
        echo "--- the same, as text ---"
        od -A d -c "fuzz-finding-${target:-unknown}.bin" | head -40
        echo "--- run it again: put the base64 above in a file and ---"
        echo "base64 -d < input.b64 > fuzz-finding-${target:-unknown}.bin"
        echo "ZIGAME_FUZZ_ONLY=${target:-<target>} ZIGAME_FUZZ_INPUT=fuzz-finding-${target:-unknown}.bin zig build fuzz"
        echo "(then keep it as tests/fuzz/${target:-<target>}/repro-<what>.<ext>, listed in tests/fuzz/corpus.zig)"
    fi
}

guided() {
    local minutes="${GUIDED_MINUTES:-40}" seconds deadline started left code budget names group_count=0
    local -a order=() unfinished=()
    local found=0 missing first
    missing="$(comm -23 <(guided_targets | sort) <(budgets | awk '{ print $1 }' | sort))"
    if [ -n "$missing" ]; then
        echo "::error::tools/ci/fuzz_budgets.txt has no budget for: $(echo $missing)"
        return 1
    fi
    # The instrumented build first (one input of one target, as the step cannot build without
    # running), with no clock but the step's own: a build that hangs is a hang.
    first="$(budgets | head -1 | cut -d" " -f1)"
    echo "the coverage-guided build"
    if ! ZIGAME_FUZZ_ONLY="$first" zig build fuzz --fuzz=1 --summary line > fuzz-guided-build.out 2>&1; then
        echo "::error::the coverage-guided build failed"
        cat fuzz-guided-build.out
        return 1
    fi
    seconds="${GUIDED_SECONDS:-$((minutes * 60))}"
    deadline=$((script_started + seconds))
    # One budget a line, in the file's order; a read loop, not mapfile: a Mac's bash is 3.2.
    while IFS= read -r budget; do order+=("$budget"); done < <(budgets | awk '{ print $2 }' | awk '!seen[$0]++')
    for budget in "${order[@]}"; do
        names="$(budgets | awk -v b="$budget" '$2 == b { print $1 }' | tr '\n' ' ')"
        names="${names% }"
        group_count=$((group_count + 1))
        left=$((deadline - $(date +%s)))
        if [ "$left" -le 0 ]; then
            unfinished+=($names)
            continue
        fi
        started=$(date +%s)
        ZIGAME_FUZZ_ONLY="$names" timeout "$left" zig build fuzz --fuzz="$budget" --summary line \
            > "fuzz-guided-$group_count.out" 2>&1
        code=$?
        # The pinned Zig's build runner reports a finding under --fuzz=<limit> and still exits 0:
        # its words are the verdict, the exit code only adds to them.
        if grep -qE "^error: |input saved to '" "fuzz-guided-$group_count.out" ||
            { [ "$code" != 0 ] && [ "$code" != 124 ]; }; then
            finding "fuzz-guided-$group_count.out" "$code"
            found=1
        elif [ "$code" = 0 ]; then
            echo "$budget iterations each, $(($(date +%s) - started)) s: $names"
            # The fuzzer's report has one entry for the group, named after its first target, with
            # counts carried over from earlier runs: "Runs: <before> -> <after>".
            awk '/^Runs:/ { runs = $4 - $2 }
                 /^Coverage:/ { print "  the group: " runs " runs, coverage " $(NF-1) " " $NF }' \
                "fuzz-guided-$group_count.out"
        else
            echo "$budget iterations each: stopped $seconds s after the start: $names"
            unfinished+=($names)
        fi
    done
    if [ "${#unfinished[@]}" != 0 ]; then
        echo "::warning::the coverage-guided fuzzer did not finish ${unfinished[*]} within $seconds s of the start: this runner is slower than tools/ci/fuzz_budgets.txt assumes. Nothing was found in the time it had; this is not a failure."
    fi
    return "$found"
}

failed=0
if [ "$targets" = all ]; then
    corpus || failed=1
else
    for target in $targets; do
        corpus "$target" || failed=1
    done
fi
if [ "${GUIDED:-false}" = true ]; then
    guided || failed=1
fi
exit "$failed"
