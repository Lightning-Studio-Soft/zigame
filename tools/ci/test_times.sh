#!/usr/bin/env bash
# Says what the files `-Dtest-times=<dir>` wrote tell (docs/TESTING.md -> "Shards"): the processor
# they were measured on, written beside them as processor.txt too (GitHub's Windows runners have
# different ones, and many of the editor's tests take several times as long on one without AVX-512);
# then, for each shard, whether it finished, and if not, the test it was in when it stopped; each test that
# ended its process (a crash the build runner restarted after); then how many tests of each file
# `-Dtest-seconds` left no time for; a warning on the run's page with the change's own tests
# (`-Dtest-own`) that did not start; then the slowest tests; then the most memory each shard held,
# and the tests that added to it or raised its peak the most.
#
#   tools/ci/test_times.sh <dir> [how many slowest and memory, default 25] [the file of own tests]
#
# A times file has `# started <name>` as each test starts, `<nanoseconds>\t<name>` when it ends and
# `# left <name>` for one left out; next to it `<shard>.tsv.cpu` has a line a test, its fifth and
# sixth fields the bytes the process held after it and the most it had held. CI's GPU jobs run it
# after their tests, even after a time-out, and upload the files. CPUINFO=<file> stands in for
# /proc/cpuinfo, which Git Bash has on Windows as well (tools/ci/test_times_test.sh).
set -uo pipefail

dir="${1:?usage: tools/ci/test_times.sh <dir> [how many slowest] [own tests]}"
slowest="${2:-25}"
own="${3:-}"
shopt -s nullglob

# "<its name>, with AVX-512" or ", without". A Mac has no /proc and an ARM processor no name there.
processor() {
    if [ -r "${CPUINFO:-/proc/cpuinfo}" ]; then
        awk -F'[ \t]*:[ \t]*' '
            $1 == "model name" && name == "" { name = $2; sub(/ +$/, "", name) }
            $1 == "flags" && $2 ~ /(^| )avx512f( |$)/ { wide = 1 }
            END { print name == "" ? "a processor without a name" : name (wide ? ", with" : ", without") " AVX-512" }
        ' "${CPUINFO:-/proc/cpuinfo}"
    else
        sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "a processor without a name"
    fi
}
processor="$(processor)"
echo "measured on: $processor"
[ ! -d "$dir" ] || printf '%s\n' "$processor" > "$dir/processor.txt"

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

left="$(grep -h '^# left ' "${files[@]}" | cut -c8- || true)"
if [ -n "$left" ]; then
    echo "$(wc -l <<< "$left" | tr -d ' ') tests had no time left here (-Dtest-seconds); the nightly run has them:"
    sed -E 's/\.(test|decltest)\..*//' <<< "$left" | sort | uniq -c | sort -k1,1nr -k2 | awk '{ printf "  %d  %s\n", $1, $2 }'
fi

# A green run says nothing of these, so it names them where one looks. A `%` in a name would be
# read as an escape.
if [ -n "$own" ] && [ -s "$own" ]; then
    grep . "$own" | grep -vxFf <(grep -h '^# started ' "${files[@]}" | cut -c11-) | sed 's/%/%25/g' |
        awk -v of="$(grep -c . "$own")" '
            { if (NR <= 20) names = names (NR > 1 ? " | " : "") $0 }
            END {
                if (NR > 20) names = names " | and " NR - 20 " more"
                if (NR > 0) print "::warning title=New or changed tests that did not run::" NR " of " of ", for want of time or because Linux does not build them: " names
            }'
fi

echo "the slowest $slowest, on $processor:"
# awk reads all of sort's output and prints the first lines: `head` would stop reading, and
# under pipefail sort's SIGPIPE makes the step exit 141.
grep -hv '^#' "${files[@]}" | sort -rn |
    awk -F'\t' -v slowest="$slowest" 'NR <= slowest { printf "  %.1f s  %s\n", $1 / 1e9, $2 }'

# What each shard held (`<shard>.tsv.cpu`: the bytes the process held after each test, then the
# most it had held by then), the tests after which it held the most more than before, and the
# tests that raised its peak the most: on a GPU that runs on the CPU (WARP, lavapipe) a shard that
# grows test after test, or one that needs gigabytes, runs the machine out of memory in whatever
# test comes next. A file from before the memory fields has five fields and says nothing here.
added=""
raised=""
for file in "$dir"/*.tsv.cpu; do
    [ -f "$file" ] || continue
    shard="$(basename "$file" .tsv.cpu)"
    times="${file%.cpu}"
    [ -f "$times" ] || times=/dev/null
    # A process's first test is measured from nothing, so only a test after another in the
    # same process is blamed: a `(process)` line ends one, and so does a test the times file
    # shows started and never ended (a crash), whose restart begins at the next test.
    result="$(awk -F'\t' -v shard="$shard" '
        FNR == NR {
            if (/^# started /) { name = substr($0, 11); if (crashed) fresh[name] = 1; crashed = 1 }
            else if (/\t/) crashed = 0
            next
        }
        NF < 7 { next }
        $6 > most { most = $6 }
        $7 == "(process)" { held = -1; next }
        {
            if ($7 in fresh) held = -1
            if (held >= 0 && $5 > held) printf "added\t%d\t%s\n", $5 - held, $7
            if (held >= 0 && $6 > peak) printf "raised\t%d\t%s\n", $6 - peak, $7
            held = $5
            peak = $6
        }
        END { if (most > 0) printf "%s: held at most %d MB\n", shard, most / 1048576 }
    ' held=-1 "$times" held=-1 "$file")"
    printf '%s\n' "$result" | grep -v '^added\|^raised' | grep . || true
    added+="$(printf '%s\n' "$result" | grep '^added' || true)"$'\n'
    raised+="$(printf '%s\n' "$result" | grep '^raised' || true)"$'\n'
done
# The largest first, in MB.
largest() {
    printf '%s' "$1" | grep . | cut -f2- | sort -rn |
        awk -F'\t' -v many="$slowest" 'NR <= many { printf "  +%d MB  %s\n", $1 / 1048576, $2 }'
}
added="$(largest "$added")"
raised="$(largest "$raised")"
if [ -n "$added" ]; then
    echo "the tests after which a shard held the most more:"
    printf '%s\n' "$added"
fi
if [ -n "$raised" ]; then
    echo "the tests that raised a shard's peak the most:"
    printf '%s\n' "$raised"
fi
