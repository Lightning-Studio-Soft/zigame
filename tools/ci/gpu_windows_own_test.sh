#!/usr/bin/env bash
# Tests for tools/ci/gpu-windows-own.txt, the GPU tier's tests a run by hand runs on Windows
# (docs/TESTING.md -> "CI"). Each line is a `-Dtest-filter` word, and a word that names nothing
# would quietly run nothing: every module named must be a folder of src/, and every test file one
# of its files. The run ends after half an hour, so no word may name a file that WARP's weights give
# most of that.
#
#   bash tools/ci/gpu_windows_own_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

list=tools/ci/gpu-windows-own.txt
passed=0
failed=0
fail() {
    echo "FAIL $1"
    failed=$((failed + 1))
}

if [ ! -f "$list" ]; then
    fail "the list $list exists"
    echo "tools/ci/gpu_windows_own_test.sh: $passed passed, $failed failed"
    exit 1
fi

weights=tools/test_runner/slow-tests-warp.tsv
most_seconds=1200 # of the 1800 the run has, a third goes to compiling
words=0
while IFS= read -r word || [ -n "$word" ]; do
    case "$word" in '' | '#'*) continue ;; esac
    words=$((words + 1))
    case "$word" in
        *' '* | *$'\t'*)
            fail "\"$word\" has a space, and no module or file of src/ does"
            continue
            ;;
    esac
    module="${word%%.*}"
    file="${word#*.}"
    if [ "$module" = "$word" ] || [ ! -d "src/$module" ]; then
        fail "\"$word\" names a module of src/ (src/$module/), then a dot"
    elif [ -n "$file" ] && [ ! -f "src/$module/$file.zig" ]; then
        fail "\"$word\" names a test file that exists (src/$module/$file.zig)"
    else
        slow="$(awk -F'\t' -v word="$word" -v most="$most_seconds" \
            '!/^#/ && index($2, word) == 1 && $1 / 1e9 > most { printf "%s (%d s) ", $2, $1 / 1e9 }' "$weights")"
        if [ -n "$slow" ]; then
            fail "\"$word\" names no file that takes over $most_seconds s on WARP: $slow"
        else
            passed=$((passed + 1))
        fi
    fi
done < "$list"

if [ "$words" -gt 0 ]; then passed=$((passed + 1)); else fail "the list names at least one test"; fi

echo "tools/ci/gpu_windows_own_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
