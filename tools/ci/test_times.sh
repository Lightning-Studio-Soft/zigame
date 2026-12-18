#!/usr/bin/env bash
# Says what the files `-Dtest-times=<dir>` wrote tell (docs/TESTING.md -> "Shards"): for each
# shard, whether it finished, and if not, the test it was in when it stopped; each test that
# ended its process (a crash the build runner restarted after); then the slowest tests.
#
#   tools/ci/test_times.sh <dir> [how many slowest, default 25]
#
# A times file has `# started <name>` as each test starts and `<nanoseconds>\t<name>` when it
# ends. CI's GPU jobs run it after their tests, even after a time-out, and upload the files.
set -uo pipefail

dir="${1:?usage: tools/ci/test_times.sh <dir> [how many slowest]}"
slowest="${2:-25}"
shopt -s nullglob
files=("$dir"/*.tsv)
if [ ${#files[@]} = 0 ]; then
    echo "no test times in $dir: no test ran"
    exit 0
fi

for file in "${files[@]}"; do
    awk -F'\t' -v shard="$(basename "$file" .tsv)" '
        /^# started / {
            name = substr($0, 11)
            if (open != "") print shard ": ended its process: " open
            open = name
            next
        }
        /\t/ { open = ""; ran++ }
        END {
            if (open != "") print shard ": stopped in " open " (" ran + 0 " tests before it)"
            else print shard ": finished, " ran + 0 " tests"
        }
    ' "$file"
done

echo "the slowest $slowest:"
# awk reads all of sort's output and prints the first lines: `head` would stop reading, and
# under pipefail sort's SIGPIPE makes the step exit 141.
grep -hv '^#' "${files[@]}" | sort -rn |
    awk -F'\t' -v slowest="$slowest" 'NR <= slowest { printf "  %.1f s  %s\n", $1 / 1e9, $2 }'
