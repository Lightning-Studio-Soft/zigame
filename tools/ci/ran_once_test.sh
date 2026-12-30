#!/usr/bin/env bash
# Tests for tools/ci/ran_once.sh, which says what the nightly run leaves out of the whole program and
# counts afterwards that no test ran in neither. CI runs it before it trusts the script; run it
# locally after you change the script:
#
#   bash tools/ci/ran_once_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
tab=$'\t'

# ends <name> <code> <words the output has> <arguments...>
ends() {
    local name="$1" code="$2" words="$3" got=0
    shift 3
    bash tools/ci/ran_once.sh "$@" > "$scratch/out" 2>&1 || got=$?
    if [ "$got" = "$code" ] && grep -qF -- "$words" "$scratch/out"; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: it ended with $got, not $code, or did not say \"$words\""
        sed 's/^/  | /' "$scratch/out"
        failed=$((failed + 1))
    fi
}

# The core program in two jobs: b.skips was skipped there, b.fails failed.
core="$scratch/core"
mkdir -p "$core/one" "$core/two"
printf '%s\n' '# of 4' '# started a.first' "12${tab}a.first" '# passed a.first' > "$core/one/core-1-of-2.tsv"
printf '%s\n' '# of 4' '# started b.second one' "9${tab}b.second one" '# passed b.second one' '# started b.skips' "1${tab}b.skips" \
    '# started b.fails' "2${tab}b.fails" > "$core/two/core-2-of-2.tsv"
ends "what passed in the core program" 0 "b.second one" passed "$core"
if [ "$(cat "$scratch/out")" = $'a.first\nb.second one' ]; then passed=$((passed + 1)); else
    echo "FAIL a test that was skipped or failed there is left out"
    failed=$((failed + 1))
fi

# The whole program: those four and two of its own, in two jobs. The second crashed once.
whole="$scratch/whole"
fill() {
    rm -rf "$whole"
    mkdir -p "$whole/one" "$whole/two"
    printf '%s\n' '# of 6' '# elsewhere a.first' '# started b.skips' "1${tab}b.skips" '# started c.draws' "7${tab}c.draws" '# passed c.draws' > "$whole/one/all-1-of-2.tsv"
    printf '%s\n' '# of 6' '# elsewhere b.second one' '# started b.fails' '# started c.also draws' "7${tab}c.also draws" > "$whole/two/all-2-of-2.tsv"
}
fill
ends "every test accounted for" 0 "6 tests: 2 passed in the core program and were left out of the whole one, 4 ran in the whole one, of which 0 in both" count "$core" "$whole"
sed -i.bak 's/^# elsewhere a.first$/# started a.first/' "$whole/one/all-1-of-2.tsv"
ends "one that ran in both" 0 "5 ran in the whole one, of which 1 in both" count "$core" "$whole"
fill
rm -r "$whole/two"
ends "a job whose times are missing" 1 "the whole program has 6 tests, and 3 are accounted for" count "$core" "$whole"
fill
sed -i.bak '/c\.draws/d' "$whole/one/all-1-of-2.tsv"
ends "a test that no job ran" 1 "the whole program has 6 tests, and 5 are accounted for" count "$core" "$whole"
fill
sed -i.bak 's/^# passed a.first$//' "$core/one/core-1-of-2.tsv"
ends "a test left out that did not pass in the core program" 1 "1 tests were left out of the whole program and did not pass" count "$core" "$whole"
printf '%s\n' '# of 4' '# started a.first' "12${tab}a.first" '# passed a.first' > "$core/one/core-1-of-2.tsv"
fill
echo '# of 7' >> "$whole/two/all-2-of-2.tsv"
ends "two programs' times in one folder" 1 "name 2 numbers of tests" count "$core" "$whole"
rm -r "$whole"
mkdir "$whole"
ends "no times of the whole program" 1 "::error::no times of the whole program" count "$core" "$whole"
ends "a whole program that no job sent" 1 "::error::no times of the whole program" count "$core" "$scratch/nowhere"
fill
ends "a core program that no job sent" 1 "::error::no times of the core program" count "$scratch/nowhere" "$whole"
mkdir "$scratch/empty"
ends "a core program without times" 1 "::error::no times of the core program" count "$scratch/empty" "$whole"
ends "no such command" 2 "usage" elsewhere "$core"

echo "ran_once: $passed passed, $failed failed"
[ "$failed" = 0 ]
