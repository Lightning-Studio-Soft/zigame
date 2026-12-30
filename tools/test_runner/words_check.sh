#!/usr/bin/env bash
# A `-Dtest-filter` word that no test of the run has in its name fails the run and is named, one that only one program of
# the run has does not, and `-Dtest-planned` asks for neither (docs/TESTING.md -> "A filter that names no test"). It runs
# the tools' tests, which are several programs, with the build it is given:
#
#   bash tools/test_runner/words_check.sh tools/zig build
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
[ $# -gt 0 ] || { sed -n 2,6p "$0"; exit 2; }

failed=0
fail() {
    echo "FAIL $1"
    failed=$((failed + 1))
}
words=(-Dtest-filter=changelog_tests -Dtest-filter=shard_tests -Dtest-filter=no_test_is_called_this)

said="$("$@" test:tools "${words[@]}" 2>&1)" && fail "a run with a word that no test has in its name is red"
grep -q 'error: -Dtest-filter=no_test_is_called_this: ' <<< "$said" || fail "it names the word"
if grep -qE 'error: -Dtest-filter=(changelog|shard)_tests: ' <<< "$said"; then fail "it names no word that a program of the run has"; fi
[ "$failed" = 0 ] || echo "$said" | tail -40
said="$("$@" test:tools "${words[@]}" -Dtest-planned 2>&1)" || { fail "words of a plan may find nothing"; echo "$said" | tail -40; }

echo "tools/test_runner/words_check.sh: $failed failed"
[ "$failed" = 0 ]
