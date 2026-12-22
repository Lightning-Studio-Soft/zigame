#!/usr/bin/env bash
# Run a command, and run it again only when a package fetch failed (docs/TESTING.md -> "CI").
#
#   tools/ci/retry.sh [--hang-after SECONDS] <command> [args...]
#
# Package fetches go over https and git+https to GitHub, Codeberg and tarball mirrors, and now and
# then one drops or a mirror answers 502. When the output has a line where Zig's fetch names one of
# those failures at a build.zig.zon, the command waits 20 s, then 90 s, and runs again (three runs
# in all), and a warning says which failure it was. Anything else, a compile error, a failing test
# (even one that prints the same words), fails at once with the command's own exit code: running
# it again would spend the same minutes on the same error, or hide a test that fails now and then.
#
# With --hang-after, a run that goes past it (`zig build test` went silent twice on a Windows
# runner, and never locally) has every zig, build-runner and test process still alive printed with
# its command line (whether the compiler or a test binary is stuck, and which), and fails with 124.
# It is not run again: on Windows that would be another hour; re-run the job by hand instead.
# Then the command's processes are stopped parents first (`stop_tree`): zig build starts a test
# process again when one ends under it, as after a crash, so a test ended before its build runner
# would read in the times files as a test that ended its process, and a new one would start.
# The script keeps the clock itself, so a machine with no `timeout` command (a Mac has none) is
# held to it too; `timeout`, where there is one, stays as a backstop a minute later.
# ZIGAME_CI_TIMEOUT names the backstop to use, or `none` (tools/ci/retry_test.sh).
set -uo pipefail

hang_after=""
if [ "${1:-}" = --hang-after ]; then
    hang_after="${2:?--hang-after needs a number of seconds}"
    shift 2
fi
if [ $# = 0 ]; then
    echo "usage: tools/ci/retry.sh [--hang-after SECONDS] <command> [args...]" >&2
    exit 2
fi

# The messages of lib/compiler/Maker/Fetch.zig that mean the network, not the code. Zig prints
# each at the line of the build.zig.zon that names the package, and only a line that starts so
# counts: a test of the engine's own updater may print the same words, and that is a test failing.
network='HTTP request failed|HTTP response read failure|invalid HTTP response|bad HTTP response code|server connection failed|unable to create fetch stream|unable to discover remote git server capabilities|unable to list refs|unable to decompress tarball|unable to unpack (tarball|git files)'
fetch_failed="^.*build\.zig\.zon:[0-9]+:[0-9]+: error: ($network)"

timeout_cmd=""
if [ -n "$hang_after" ]; then
    case "${ZIGAME_CI_TIMEOUT:-}" in
        none) ;;
        "")
            # /usr/bin first: on Windows, System32's timeout.exe is another program.
            if [ -x /usr/bin/timeout ]; then timeout_cmd=/usr/bin/timeout; else timeout_cmd="$(command -v timeout || true)"; fi
            ;;
        *) timeout_cmd="$ZIGAME_CI_TIMEOUT" ;;
    esac
fi

# What each test process still alive is doing, where there is `sample` (a Mac): its threads' stacks,
# which name the test that never ended. A second each, and at most 200 lines.
stacks() {
    local id
    command -v sample > /dev/null || return 0
    for id in $(pgrep -f "^[^ ]*zig-cache/o/[^ ]*/test"); do
        echo "::group::what test process $id is doing"
        sample "$id" 1 -mayDie 2>&1 | awk '/^Call graph:/ { graph = 1 } /^(Total number in stack|Binary Images)/ { exit } graph' | head -200
        echo "::endgroup::"
    done
}

# What is still running after a hang, with its command line (`stop=1`: and stop it). On a CI
# runner, which runs nothing else, what `stop_tree` missed is stopped too; anywhere else it could
# be someone else's, so it is only shown.
show_and_stop() {
    local stop="${1:-0}"
    [ "${GITHUB_ACTIONS:-}" = true ] || stop=0
    case "$(uname -s)" in
        MINGW* | MSYS* | CYGWIN*)
            STOP="$stop" powershell -NoProfile -Command '$alive = Get-CimInstance Win32_Process | Where-Object { $_.Name -match "^(zig|maker|test|translate-c)" }; if ($env:STOP -eq "1") { $alive | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } } else { $alive | Format-List ProcessId,ParentProcessId,CreationDate,CommandLine }'
            ;;
        *)
            if [ "$stop" = 1 ]; then
                pkill -f "zig-cache/o/.*/test" || true
            else
                ps -eo pid,ppid,etime,args | grep -E "zig|maker|/test" | grep -v grep || true
                stacks
            fi
            ;;
    esac
}

# Stop process $1 and everything under it, a generation at a time, parents first: a parent stops
# before anything under it, so it starts nothing new, and what it started is found by its parent's
# id (Windows keeps a dead parent's id; elsewhere a stopped parent keeps its children until the
# last step kills them all). At most 16 generations.
stop_tree() {
    case "$(uname -s)" in
        MINGW* | MSYS* | CYGWIN*)
            ROOT="$(cat "/proc/$1/winpid" 2> /dev/null || echo "$1")" powershell -NoProfile -Command '
                $generation = @([int]$env:ROOT)
                for ($depth = 0; $depth -lt 16 -and $generation.Count -gt 0; $depth++) {
                    foreach ($id in $generation) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
                    $generation = @(Get-CimInstance Win32_Process | Where-Object { $generation -contains [int]$_.ParentProcessId } | ForEach-Object { [int]$_.ProcessId })
                }'
            ;;
        *)
            local generation=("$1") stopped=() depth=0
            while [ "${#generation[@]}" -gt 0 ] && [ "$depth" -lt 16 ]; do
                kill -STOP "${generation[@]}" 2> /dev/null
                stopped+=("${generation[@]}")
                read -ra generation <<< "$(ps -eo pid=,ppid= | awk -v parents=" ${generation[*]} " 'index(parents, " " $2 " ") { printf "%s ", $1 }')"
                depth=$((depth + 1))
            done
            kill -KILL "${stopped[@]}" 2> /dev/null
            ;;
    esac
}

log="$(mktemp)"
trap 'rm -f "$log"' EXIT
pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; exit 130' INT TERM

# The command writes into the log file, never into a pipe: on Windows a Git Bash pipe is
# asynchronous, and the pinned Zig's std ends a program that writes 64 KiB or more to one at once
# with exit code 3 and no message; zig build writes a failed step's whole stderr so
# (codeberg.org/ziglang/zig/issues/35603). While it runs, `cat` shows what it added every fifth of
# a second, through descriptor 3: one open of the log, whose offset only those `cat`s move. Once
# the command has ended, a last `cat` shows the rest, so no byte is lost or shown twice whatever
# the timing. A follower that decides by itself when it is done can stop early: Ubuntu 26.04's
# `tail -f --pid` (uutils) now and then leaves a log's last lines unshown. Only POSIX tools here.

for wait in ${ZIGAME_CI_RETRY_WAITS:-20 90} last; do
    : > "$log"
    exec 3< "$log"
    # `<&0`: a command started with & would read /dev/null otherwise.
    if [ -n "$timeout_cmd" ]; then
        "$timeout_cmd" "$((hang_after + 60))" "$@" > "$log" 2>&1 <&0 3<&- &
    else
        "$@" > "$log" 2>&1 <&0 3<&- &
    fi
    pid=$!
    deadline=$((SECONDS + ${hang_after:-0}))
    hung=0
    while kill -0 "$pid" 2> /dev/null; do
        cat <&3
        if [ -n "$hang_after" ] && [ "$SECONDS" -ge "$deadline" ]; then
            hung=1
            echo "::error::$*: it did not finish in ${hang_after}s; still running:"
            show_and_stop
            stop_tree "$pid"
            break
        fi
        sleep 0.2
    done
    wait "$pid"
    code=$?
    pid=""
    cat <&3
    exec 3<&-
    [ "$hung" = 0 ] && [ "$code" = 0 ] && exit 0

    if [ "$hung" = 1 ] || { [ -n "$timeout_cmd" ] && [ "$code" = 124 ]; }; then
        [ "$hung" = 1 ] || { echo "::error::$*: it did not finish in $((hang_after + 60))s; still running:"; show_and_stop; }
        show_and_stop 1
        exit 124
    fi
    # A coloured log has escape codes inside the line Zig printed.
    fetch="$(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -m1 -E "$fetch_failed")"
    if [ -n "$fetch" ]; then
        why="a package fetch failed ($(grep -oE "$network" <<< "$fetch" | head -1))"
    else
        echo "$*: exit $code, not a network failure, so it is not run again"
        exit "$code"
    fi
    if [ "$wait" = last ]; then
        echo "::error::$*: $why, three times"
        exit "$code"
    fi
    echo "::warning::$*: $why; running it again in ${wait}s"
    sleep "$wait"
done
