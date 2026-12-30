#!/usr/bin/env bash
# The nightly run runs a test of the core tier once, in the core program, and not again in the whole
# engine's, which has it too (docs/TESTING.md -> "CI"). Both ends of that, over the files
# `-Dtest-times=<dir>` writes:
#
#   tools/ci/ran_once.sh passed <the core program's times>
#       prints the tests that passed there, one a line, for `-Dtest-leave`: a test that was skipped,
#       failed or never started there is not among them, so the whole program runs it
#   tools/ci/ran_once.sh count <the core program's times> <the whole program's times>
#       fails unless every test of the whole program ran in it or passed in the core program: counted
#       against the number the program itself says it holds (`# of <n>`)
#
# A folder is looked through with all that is under it.
set -euo pipefail

# lines <dir> <start>: the rest of every line that begins so, sorted, each once.
lines() {
    find "$1" -name '*.tsv' -exec cat {} + | tr -d '\r' | awk -v start="$2" 'index($0, start) == 1 { print substr($0, length(start) + 1) }' | LC_ALL=C sort -u
}

# sent <core or whole> <dir>: fails when the folder is missing or has no times in it.
sent() {
    [ -n "$(find "$2" -name '*.tsv' -print -quit 2> /dev/null)" ] && return
    echo "::error::no times of the $1 program came from its jobs ($2)"
    exit 1
}

case "${1:-} $#" in
"passed 2") lines "$2" '# passed ' ;;
"count 3")
    sent core "$2"
    sent whole "$3"
    core="$(cd "$2" && pwd)" whole="$(cd "$3" && pwd)" scratch="$(mktemp -d)"
    trap 'rm -rf "$scratch"' EXIT
    cd "$scratch"
    lines "$core" '# passed ' > passed
    lines "$whole" '# of ' > of
    lines "$whole" '# started ' > started
    lines "$whole" '# elsewhere ' > elsewhere
    if [ "$(wc -l < of)" != 1 ]; then
        echo "::error::the whole program's times name $(wc -l < of) numbers of tests where one is right: $(tr '\n' ' ' < of)"
        exit 1
    fi
    LC_ALL=C comm -23 elsewhere passed > lost
    if [ -s lost ]; then
        echo "::error::$(wc -l < lost) tests were left out of the whole program and did not pass in the core program:"
        head -20 lost
        exit 1
    fi
    LC_ALL=C sort -u started elsewhere > seen
    if [ "$(wc -l < seen)" != "$(cat of)" ]; then
        echo "::error::the whole program has $(cat of) tests, and $(wc -l < seen) are accounted for: a job of it did not finish, or its times are missing"
        exit 1
    fi
    echo "$(cat of) tests: $(wc -l < elsewhere) passed in the core program and were left out of the whole one, $(wc -l < started) ran in the whole one, of which $(LC_ALL=C comm -12 started passed | wc -l) in both"
    ;;
*)
    echo "usage: tools/ci/ran_once.sh passed <core times> | count <core times> <whole times>" >&2
    exit 2
    ;;
esac
