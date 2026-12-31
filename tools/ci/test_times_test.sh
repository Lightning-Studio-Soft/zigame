#!/usr/bin/env bash
# Tests for tools/ci/test_times.sh, which reads the files `-Dtest-times` writes. CI runs it before
# it trusts the script; run it locally after you change the script:
#
#   bash tools/ci/test_times_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# expect <name> <line that must be in the output>, of a run over $scratch/times
expect() {
    if grep -qxF -- "$2" "$scratch/out"; then
        passed=$((passed + 1))
    else
        echo "FAIL $1: no line \"$2\" in"
        sed 's/^/  | /' "$scratch/out"
        failed=$((failed + 1))
    fi
}
refuse() {
    if grep -qF -- "$2" "$scratch/out"; then
        echo "FAIL $1: a line has \"$2\""
        sed 's/^/  | /' "$scratch/out"
        failed=$((failed + 1))
    else
        passed=$((passed + 1))
    fi
}

mkdir -p "$scratch/times"
tab=$'\t'
# Shard 1 ran three tests and ended. Shard 2 crashed in its second test, the build runner
# restarted it at the next one, and a time-out stopped it in its fourth.
cat > "$scratch/times/all-1-of-2.tsv" <<EOF
# started a.quick
1500000${tab}a.quick
# started a.slow picture
95000000000${tab}a.slow picture
# started a.skips
2000${tab}a.skips
EOF
cat > "$scratch/times/all-2-of-2.tsv" <<EOF
# started b.first
3000000000${tab}b.first
# started b.crashes
# started b.after the crash
61000000000${tab}b.after the crash
# started b.never ends
EOF

# What each test cost (`<shard>.tsv.cpu`): wall, CPU, programs, cleanup, the memory the process
# held after it and the most it had held, the name; shard 1's process ended with its peak. Shard
# 2's crashed, so it has no `(process)` line, and its restart's first test is not a test that
# added memory.
mb=1048576
cat > "$scratch/times/all-1-of-2.tsv.cpu" <<EOF
1500000${tab}1000${tab}0${tab}100${tab}$((100 * mb))${tab}$((150 * mb))${tab}a.quick
95000000000${tab}1000${tab}0${tab}100${tab}$((900 * mb))${tab}$((2000 * mb))${tab}a.slow picture
2000${tab}1000${tab}0${tab}100${tab}$((800 * mb))${tab}$((2000 * mb))${tab}a.skips
96000000000${tab}3000${tab}0${tab}0${tab}$((700 * mb))${tab}$((2048 * mb))${tab}(process)
EOF
cat > "$scratch/times/all-2-of-2.tsv.cpu" <<EOF
3000000000${tab}1000${tab}0${tab}100${tab}$((200 * mb))${tab}$((300 * mb))${tab}b.first
61000000000${tab}1000${tab}0${tab}100${tab}$((350 * mb))${tab}$((400 * mb))${tab}b.after the crash
EOF

# Two threads of a processor with AVX-512, its lines as Linux and Git Bash write them.
printf 'processor\t: %d\nmodel name\t: INTEL(R) XEON(R) PLATINUM 8573C\nflags\t\t: fpu avx2 avx512f avx512dq\n\n' 0 1 > "$scratch/wide"
printf 'processor\t: 0\nmodel name\t: AMD EPYC 7763 64-Core Processor                \nflags\t\t: fpu avx2 fma\n' > "$scratch/narrow"
export CPUINFO="$scratch/wide"

bash tools/ci/test_times.sh "$scratch/times" > "$scratch/out" 2>&1
code=$?
if [ "$code" = 0 ]; then passed=$((passed + 1)); else echo "FAIL a summary exits 0, not $code"; failed=$((failed + 1)); fi
expect "the processor is named" "measured on: INTEL(R) XEON(R) PLATINUM 8573C, with AVX-512"
expect "the slowest say what they were measured on" "the slowest 25, on INTEL(R) XEON(R) PLATINUM 8573C, with AVX-512:"
if [ "$(cat "$scratch/times/processor.txt")" = "INTEL(R) XEON(R) PLATINUM 8573C, with AVX-512" ]; then passed=$((passed + 1)); else echo "FAIL the files that are kept say the processor too"; failed=$((failed + 1)); fi
expect "a shard cut short names the test it was in" "all-2-of-2: stopped in b.never ends (2 tests before it)"
expect "a test that a restart followed is named as one that ended its process" "all-2-of-2: ended its process: b.crashes"
expect "a shard that finished says how many tests it ran" "all-1-of-2: finished, 3 tests"
expect "the slowest come first, in seconds" "  95.0 s  a.slow picture"
expect "the second slowest after it" "  61.0 s  b.after the crash"
refuse "a test that ended is never named as cut short" "stopped in a."
expect "a shard says the most memory it held: its process's peak" "all-1-of-2: held at most 2048 MB"
expect "a shard that crashed says the most its tests saw" "all-2-of-2: held at most 400 MB"
expect "the test after which a shard held the most more comes first" "  +800 MB  a.slow picture"
expect "and the test that raised a shard's peak the most" "  +1850 MB  a.slow picture"
refuse "the first test of a process added nothing it can be blamed for" "MB  b.after the crash"
refuse "a test after which the process held less, at the same peak, added nothing" "MB  a.skips"

# Costs from before the memory fields (five fields): still a summary, with no memory lines.
mkdir -p "$scratch/old"
printf '# started d.one\n5\td.one\n' > "$scratch/old/all-1-of-1.tsv"
printf '5\t1\t0\t1\td.one\n9\t3\t0\t0\t(process)\n' > "$scratch/old/all-1-of-1.tsv.cpu"
bash tools/ci/test_times.sh "$scratch/old" > "$scratch/out" 2>&1
code=$?
if [ "$code" = 0 ]; then passed=$((passed + 1)); else echo "FAIL older costs exit 0, not $code"; failed=$((failed + 1)); fi
expect "older costs still name their shard" "all-1-of-1: finished, 1 tests"
refuse "older costs read no memory" "held at most"

# Tests that `-Dtest-seconds` left no time for: how many, and in which files.
mkdir -p "$scratch/left"
printf '# started e.chat_tests.test.one\n7\te.chat_tests.test.one\n# left e.chat_tests.test.two\n# left f.far_tests.test.a.test.b\n' > "$scratch/left/all-1-of-2.tsv"
printf '# started g.one\n5\tg.one\n# left f.far_tests.decltest.c\n' > "$scratch/left/all-2-of-2.tsv"
bash tools/ci/test_times.sh "$scratch/left" > "$scratch/out" 2>&1
expect "a shard whose time ran out finished, with the tests it ran" "all-1-of-2: finished, 1 tests"
expect "the tests left are counted" "3 tests had no time left here (-Dtest-seconds); the nightly run has them:"
expect "by file, the most first" "  2  f.far_tests"
expect "each file once" "  1  e.chat_tests"
bash tools/ci/test_times.sh "$scratch/times" > "$scratch/out" 2>&1
refuse "a run with none left says nothing of it" "no time left"

# Of the change's own tests one ran, one was left and one is not in the binary.
printf 'e.chat_tests.test.one\ne.chat_tests.test.two\nw.pipe_tests.test.100%% of it, "whole"\n' > "$scratch/own"
bash tools/ci/test_times.sh "$scratch/left" 25 "$scratch/own" > "$scratch/out" 2>&1
expect "the change's own tests that did not run are a warning" '::warning title=New or changed tests that did not run::2 of 3, for want of time or because Linux does not build them: e.chat_tests.test.two | w.pipe_tests.test.100%25 of it, "whole"'
printf 'e.chat_tests.test.one\ng.one\n' > "$scratch/own"
bash tools/ci/test_times.sh "$scratch/left" 25 "$scratch/own" > "$scratch/out" 2>&1
refuse "none when all of them ran" "::warning"
printf '\n' > "$scratch/own"
bash tools/ci/test_times.sh "$scratch/left" 25 "$scratch/own" > "$scratch/out" 2>&1
refuse "none for a change with no test" "::warning"
for i in $(seq 23); do echo "e.chat_tests.test.number $i"; done > "$scratch/own"
bash tools/ci/test_times.sh "$scratch/left" 25 "$scratch/own" > "$scratch/out" 2>&1
if grep -q '^::warning .*::23 of 23, .*number 20 | and 3 more$' "$scratch/out"; then passed=$((passed + 1)); else echo "FAIL a long list is cut"; cat "$scratch/out"; failed=$((failed + 1)); fi

# A whole tier's times, more than a pipe holds, and a short list: the list stops early, and the
# summary still exits 0 (a `sort | head` under pipefail exits 141 when head stops reading).
mkdir -p "$scratch/many"
awk -v tab="$tab" 'BEGIN { for (i = 1; i <= 20000; i++) printf "# started c.test number %d\n%d%sc.test number %d\n", i, i * 1000, tab, i }' > "$scratch/many/all-1-of-1.tsv"
bash tools/ci/test_times.sh "$scratch/many" 3 > "$scratch/out" 2>&1
code=$?
if [ "$code" = 0 ]; then passed=$((passed + 1)); else echo "FAIL a summary of many tests exits 0, not $code"; failed=$((failed + 1)); fi
expect "a long list's slowest" "  0.0 s  c.test number 20000"
expect "a long list's shard finished" "all-1-of-1: finished, 20000 tests"

# No folder (the step never got to the tests): it says so and fails nothing.
bash tools/ci/test_times.sh "$scratch/none" > "$scratch/out" 2>&1
code=$?
if [ "$code" = 0 ]; then passed=$((passed + 1)); else echo "FAIL a missing folder exits 0, not $code"; failed=$((failed + 1)); fi
expect "a missing folder is named" "no test times in $scratch/none: no test ran"

# The other kind, one that says no name (ARM), and no such file (a Mac, or nothing that knows).
CPUINFO="$scratch/narrow" bash tools/ci/test_times.sh "$scratch/times" > "$scratch/out" 2>&1
expect "a processor without AVX-512 says so" "measured on: AMD EPYC 7763 64-Core Processor, without AVX-512"
CPUINFO=/dev/null bash tools/ci/test_times.sh "$scratch/times" > "$scratch/out" 2>&1
expect "a processor that says no name" "measured on: a processor without a name"
CPUINFO="$scratch/none" bash tools/ci/test_times.sh "$scratch/times" > "$scratch/out" 2>&1
code=$?
if [ "$code" = 0 ] && grep -q '^measured on: .' "$scratch/out"; then passed=$((passed + 1)); else echo "FAIL a system without /proc has its summary all the same"; failed=$((failed + 1)); fi

echo "tools/ci/test_times_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
