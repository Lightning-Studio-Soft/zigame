#!/usr/bin/env bash
# Tests for tools/ci/retry.sh: CI runs a command again only when a package fetch failed.
#
#   bash tools/ci/retry_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export ZIGAME_CI_RETRY_WAITS="0 0"
# Never stop the runner's processes from a test: a hang here is this test's own `sleep`.
unset GITHUB_ACTIONS

passed=0
failed=0

# A command that fails with $2 (exit $3) on its first $1 runs, then passes; it counts its runs.
cat > "$scratch/flaky.sh" <<'EOF'
#!/usr/bin/env bash
runs="$(( $(cat "$COUNT" 2>/dev/null || echo 0) + 1 ))"
echo "$runs" > "$COUNT"
if [ "$runs" -le "$1" ]; then echo "$2" >&2; exit "$3"; fi
echo "Build Summary: 3/3 steps succeeded"
EOF

# expect <name> <exit code> <runs> <command...>
expect() {
    local name="$1" want_code="$2" want_runs="$3" code runs
    shift 3
    export COUNT="$scratch/count-$((passed + failed))"
    bash tools/ci/retry.sh "$@" > "$scratch/out" 2>&1
    code=$?
    runs="$(cat "$COUNT" 2>/dev/null || echo 0)"
    if [ "$code" = "$want_code" ] && [ "$runs" = "$want_runs" ]; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code after $runs runs, want exit $want_code after $want_runs"
        sed 's/^/  | /' "$scratch/out" | tail -8
        failed=$((failed + 1))
    fi
}

flaky="$scratch/flaky.sh"
# Zig's fetch names the dependency's line in the manifest that asked for it.
zon="/runner/work/zigame/build.zig.zon:41:20: error:"
expect "a command that passes runs once" 0 1 bash "$flaky" 0 "" 0
expect "a compile error fails at once" 1 1 bash "$flaky" 9 "src/ops/mailbox_tests.zig:728:34: error: missing struct field: checkEngineUpdate" 1
expect "a failing test fails at once, with its own exit code" 3 1 bash "$flaky" 9 "error: 'test' failed: 1 of 900 tests failed" 3
expect "a 502 from a mirror is tried again" 0 2 bash "$flaky" 1 "$zon bad HTTP response code: '502 Bad Gateway'" 1
expect "a dropped git connection is tried again" 0 3 bash "$flaky" 2 "$zon unable to discover remote git server capabilities: ConnectionResetByPeer" 1
expect "a failed connection is tried again" 0 2 bash "$flaky" 1 "$zon server connection failed: ConnectionTimedOut" 1
expect "a cut-off download is tried again" 0 2 bash "$flaky" 1 "$zon unable to decompress tarball: EndOfStream" 1
expect "a fetch that fails every time stops after three runs" 1 3 bash "$flaky" 9 "$zon HTTP request failed: ConnectionRefused" 1
expect "a coloured fetch failure is tried again" 0 2 bash "$flaky" 1 $'\e[1m/runner/work/zigame/build.zig.zon:41:20: \e[31merror: \e[0m\e[1munable to list refs: EndOfStream\e[0m' 1
# A test of the engine's own updater or downloader may print the same words: that is a test
# failing, never a fetch, so it is not run again.
expect "a failing test that prints a fetch's words fails at once" 1 1 bash "$flaky" 9 "update_tests.zig:88: error: HTTP request failed: ConnectionRefused" 1
expect "a fetch's words in a test's log line are not a fetch" 1 1 bash "$flaky" 9 "warning(update): server connection failed: ConnectionTimedOut" 1

# The command writes into a file, never into a pipe: on Windows a Git Bash pipe is asynchronous,
# and the pinned Zig's std ends a program that writes 64 KiB or more to one at once with exit code
# 3 and no message (zig build writes a failed step's whole stderr so).
cat > "$scratch/no-pipe.sh" <<'EOF'
#!/usr/bin/env bash
runs="$(( $(cat "$COUNT" 2>/dev/null || echo 0) + 1 ))"
echo "$runs" > "$COUNT"
if [ -p /dev/stdout ] || [ -p /dev/stderr ]; then echo "my output is a pipe" >&2; exit 7; fi
echo "Build Summary: 3/3 steps succeeded"
EOF
expect "the command's output goes into a file, not a pipe" 0 1 bash "$scratch/no-pipe.sh"
if grep -qx "Build Summary: 3/3 steps succeeded" "$scratch/out"; then passed=$((passed + 1)); else
    echo "FAIL what the command prints is shown as it runs"
    sed 's/^/  | /' "$scratch/out" | tail -8
    failed=$((failed + 1))
fi

# A tail without --pid (the BSD one): the log is printed when the command ends.
mkdir -p "$scratch/bsd"
printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in --pid*) echo "tail: illegal option" >&2; exit 1 ;; esac; done\nexec %s "$@"\n' "$(command -v tail)" > "$scratch/bsd/tail"
chmod +x "$scratch/bsd/tail"
export COUNT="$scratch/count-bsd"
PATH="$scratch/bsd:$PATH" bash tools/ci/retry.sh bash "$flaky" 0 "" 0 > "$scratch/out" 2>&1
if [ $? = 0 ] && grep -qx "Build Summary: 3/3 steps succeeded" "$scratch/out"; then passed=$((passed + 1)); else
    echo "FAIL with a tail that cannot follow a process, the output is shown when the command ends"
    sed 's/^/  | /' "$scratch/out" | tail -8
    failed=$((failed + 1))
fi

# All of a big output arrives, the last line included.
export COUNT="$scratch/count-big"
bash tools/ci/retry.sh bash -c 'head -c 4194304 /dev/zero | tr "\0" x >&2; echo; echo "the last line"' > "$scratch/out" 2>&1
if [ "$(tr -cd x < "$scratch/out" | wc -c)" -eq 4194304 ] && [ "$(tail -1 "$scratch/out")" = "the last line" ]; then
    passed=$((passed + 1))
else
    echo "FAIL 4 MiB from the command arrive whole, and the line after them"
    failed=$((failed + 1))
fi

# Each run's output is shown once and in order: a run again starts from an empty log.
export COUNT="$scratch/count-once"
bash tools/ci/retry.sh bash "$flaky" 1 "$zon bad HTTP response code: '502 Bad Gateway'" 1 > "$scratch/out" 2>&1
if [ "$(grep -x -e "$zon bad HTTP response code: '502 Bad Gateway'" -e "Build Summary: 3/3 steps succeeded" "$scratch/out")" = "$zon bad HTTP response code: '502 Bad Gateway'
Build Summary: 3/3 steps succeeded" ]; then
    passed=$((passed + 1))
else
    echo "FAIL each run's output is shown once, in order"
    sed 's/^/  | /' "$scratch/out" | tail -8
    failed=$((failed + 1))
fi

# A run again says so, with the reason, as a warning on the job's page.
export COUNT="$scratch/count-warning"
bash tools/ci/retry.sh bash "$flaky" 1 "$zon bad HTTP response code: '502 Bad Gateway'" 1 > "$scratch/out" 2>&1
if grep -q "^::warning::.*a package fetch failed (bad HTTP response code); running it again" "$scratch/out"; then
    passed=$((passed + 1))
else
    echo "FAIL a run again prints a warning that names the failed fetch"
    sed 's/^/  | /' "$scratch/out" | tail -8
    failed=$((failed + 1))
fi

# The script keeps the clock itself, so these run on a machine with no `timeout` command too.
cat > "$scratch/hang.sh" <<'EOS'
#!/usr/bin/env bash
runs="$(( $(cat "$COUNT" 2>/dev/null || echo 0) + 1 ))"
echo "$runs" > "$COUNT"
[ "$runs" -le "$1" ] && sleep 30
echo done
EOS
# hung <name>: the last run said it hung, and was stopped before it ended.
hung() {
    if grep -q "^::error::.*did not finish in 1s; still running:" "$scratch/out" && ! grep -qx done "$scratch/out"; then
        passed=$((passed + 1))
    else
        echo "FAIL $1"
        sed 's/^/  | /' "$scratch/out" | tail -8
        failed=$((failed + 1))
    fi
}
expect "a run that hangs is stopped and fails at once with 124" 124 1 --hang-after 1 bash "$scratch/hang.sh" 9
hung "a run that hangs says so, and is stopped before it ends"
expect "a run that finishes inside --hang-after passes" 0 1 --hang-after 20 bash "$scratch/hang.sh" 0
# A Mac has no `timeout`: the hang is still caught, said and stopped, not left to the job's limit.
ZIGAME_CI_TIMEOUT=none expect "with no timeout command, a run that hangs is still stopped with 124" 124 1 --hang-after 1 bash "$scratch/hang.sh" 9
hung "with no timeout command, a run that hangs still says so, and is stopped before it ends"

# A build runner that outlives the hang's first signal and starts its test process again
# whenever one ends, as zig build does when a test process crashes: the hang's stop must end
# the runner before its test, or the runner starts another and that test reads as a crash.
cat > "$scratch/runner.sh" <<'EOS'
#!/usr/bin/env bash
trap 'echo "the runner got TERM"' TERM
while :; do
    echo start >> "$STARTS"
    sleep 30 &
    wait $!
done
EOS
export STARTS="$scratch/starts"
: > "$STARTS"
# The outer limit only bounds this test if the stop fails (KILL: the runner ignores TERM).
outer=()
if command -v timeout > /dev/null; then outer=(timeout -s KILL 20); fi
${outer[@]+"${outer[@]}"} bash tools/ci/retry.sh --hang-after 1 bash "$scratch/runner.sh" > "$scratch/out" 2>&1
code=$?
starts="$(grep -c start "$STARTS")"
# What a failed stop left: the runner (in the hang timer's own process group) and its sleep.
for left in $(pgrep -f "$scratch/runner.sh"); do
    pkill -KILL -P "$left"
    kill -KILL "$left" 2> /dev/null
done
if [ "$code" = 124 ] && [ "$starts" = 1 ]; then
    passed=$((passed + 1))
else
    echo "FAIL a hang's stop ends a build runner before its test, so it starts no other (exit $code, $starts starts)"
    sed 's/^/  | /' "$scratch/out" | tail -8
    failed=$((failed + 1))
fi

bash tools/ci/retry.sh > /dev/null 2>&1
if [ $? = 2 ]; then passed=$((passed + 1)); else echo "FAIL no command is a usage error"; failed=$((failed + 1)); fi

# Where there is `sample` (a Mac), a hang shows what each test process was doing: its name alone
# does not say which test never ended.
mkdir -p "$scratch/tools" "$scratch/.zig-cache/o/abc"
printf '#!/usr/bin/env bash\necho "Analysis of sampling test (pid $1)"\necho "Call graph:"\necho "    800 main_thread stuck_in_this_test"\necho "Total number in stack:"\necho "Binary Images:"\n' > "$scratch/tools/sample"
ln -s "$(command -v bash)" "$scratch/.zig-cache/o/abc/test"
chmod +x "$scratch/tools/sample"
PATH="$scratch/tools:$PATH" bash tools/ci/retry.sh --hang-after 1 "$scratch/.zig-cache/o/abc/test" -c "sleep 9; :" > "$scratch/out" 2>&1
if grep -q "stuck_in_this_test" "$scratch/out" && ! grep -q "Binary Images" "$scratch/out"; then passed=$((passed + 1)); else echo "FAIL a hang shows the stack of the test process that is stuck"; failed=$((failed + 1)); fi

echo "tools/ci/retry_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
