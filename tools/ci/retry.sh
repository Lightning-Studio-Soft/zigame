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
    # /usr/bin first: on Windows, System32's timeout.exe is another program.
    if [ -x /usr/bin/timeout ]; then timeout_cmd=/usr/bin/timeout; else timeout_cmd="$(command -v timeout || true)"; fi
    [ -n "$timeout_cmd" ] || echo "no timeout command here: running without --hang-after" >&2
fi

# What is still running after a hang, with its command line. On a CI runner, which runs nothing
# else, those are stopped too; anywhere else they could be someone else's, so they are only shown.
show_and_stop() {
    local stop=0
    [ "${GITHUB_ACTIONS:-}" = true ] && stop=1
    case "$(uname -s)" in
        MINGW* | MSYS* | CYGWIN*)
            STOP="$stop" powershell -NoProfile -Command '$alive = Get-CimInstance Win32_Process | Where-Object { $_.Name -match "^(zig|maker|test|translate-c)" }; $alive | Format-List ProcessId,ParentProcessId,CreationDate,CommandLine; if ($env:STOP -eq "1") { $alive | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }'
            ;;
        *)
            ps -eo pid,ppid,etime,args | grep -E "zig|maker|/test" | grep -v grep || true
            [ "$stop" = 1 ] && { pkill -f "zig-cache/o/.*/test" || true; }
            ;;
    esac
}

log="$(mktemp)"
trap 'rm -f "$log"' EXIT
pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; exit 130' INT TERM

# The command writes into the log file, never into a pipe, and `tail` shows the file as it grows.
# On Windows a Git Bash pipe is asynchronous, and the pinned Zig's std ends a program that writes
# 64 KiB or more to one at once with exit code 3 and no message: zig build writes a failed step's
# whole stderr so (codeberg.org/ziglang/zig/issues/35603). `tail --pid` is GNU's (Linux, Git Bash);
# with another tail the log is printed when the command ends.
follow=0
tail --pid=$$ -n 0 /dev/null 2> /dev/null && follow=1

for wait in ${ZIGAME_CI_RETRY_WAITS:-20 90} last; do
    # `<&0`: a command started with & would read /dev/null otherwise.
    if [ -n "$timeout_cmd" ]; then
        "$timeout_cmd" "$hang_after" "$@" > "$log" 2>&1 <&0 &
    else
        "$@" > "$log" 2>&1 <&0 &
    fi
    pid=$!
    [ "$follow" = 1 ] && tail -n +1 -f -s 0.1 --pid="$pid" "$log"
    wait "$pid"
    code=$?
    pid=""
    [ "$follow" = 1 ] || cat "$log"
    [ "$code" = 0 ] && exit 0

    if [ -n "$timeout_cmd" ] && [ "$code" = 124 ]; then
        echo "::error::$*: it did not finish in ${hang_after}s; still running:"
        show_and_stop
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
