#!/usr/bin/env bash
# No script or workflow here pipes into `grep -q`. It stops reading at the first match; a program
# that still writes is then ended by the closed pipe, and under `pipefail` the match counts as a
# failure, one time in several on a busy machine. `grep -q word <<< "$(program)"` reads it all.
#
#   bash tools/ci/quiet_grep_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

# A pipe, not the `||` of an "or".
pattern='(^|[^|])\|[[:space:]]*(LC_ALL=C )?grep -[a-zA-Z]*q'
passed=0
failed=0
expect() { # <0 found, 1 not found> <line>
    grep -qE "$pattern" <<< "$2"
    if [ $? = "$1" ]; then passed=$((passed + 1)); else echo "FAIL the pattern is wrong about: $2"; failed=$((failed + 1)); fi
}
expect 0 'tar -tf set.tar.gz | grep -q build.zig'
expect 0 '    | grep -Eq "^src/"'
expect 1 '[ -z "$word" ] || grep -qF -- "$word" out'
expect 1 'grep -q word <<< "$(tar -tf set.tar.gz)"'

files=0
while read -r file; do
    files=$((files + 1))
    [ "$file" = tools/ci/quiet_grep_test.sh ] && continue
    while read -r line; do
        echo "FAIL $file:$line"
        failed=$((failed + 1))
    done < <(grep -nE "$pattern" "$file")
done < <(git ls-files '*.sh' '.github/*.yml')
if [ "$files" -gt 20 ]; then passed=$((passed + 1)); else echo "FAIL only $files files were looked at"; failed=$((failed + 1)); fi

echo "tools/ci/quiet_grep_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
