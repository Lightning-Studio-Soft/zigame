#!/usr/bin/env bash
# Test results seconds after a save (docs/TESTING.md -> "Seconds after a save"): the compiler keeps the
# filtered test binary built and patches in what an edit changed, GPU tests and shaders included.
#
#   tools/watch.sh start test:core procgen version_tests   # a terminal or the background; Ctrl+C or `stop` ends it
#   tools/watch.sh wait [seconds]                          # files saved: waits for their result and prints what is wrong
#   tools/watch.sh stop
#
# A filter is one word, as in -Dtest-filter; `test:core` keeps about 1 GB of memory, `test:engine` (the GPU
# tests too) about 3 GB. `wait` exits 0 when all passed, 1 when something failed, 2 when it is still building
# after its seconds (100 unless you say), 3 when no watch runs. Its cache and log are in .zig-cache/watch.
# Tried on Linux. Before a commit run the same filters once without it: incremental compiling is young.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
state=.zig-cache/watch
log=$state/log

usage() { sed -n '5,7p' "$0" | sed 's/^# *//' >&2; exit 64; }
running() { [ -f "$state/pid" ] && kill -0 "$(cat "$state/pid")" 2>/dev/null; }
tree() { local pid; for pid in "$@"; do echo "$pid"; tree $(pgrep -P "$pid"); done; }

start() {
    local step="${1:-}" filters=() word
    case "$step" in test | test:core | test:engine | test:all | test:tools) ;; *) usage ;; esac
    shift
    [ $# -gt 0 ] || usage
    for word in "$@"; do filters+=("-Dtest-filter=$word"); done
    if running; then echo "a watch runs already (pid $(cat "$state/pid")); tools/watch.sh stop ends it" >&2; exit 1; fi
    mkdir -p "$state"
    : > "$log"
    echo $$ > "$state/pid"
    # Gone, not only told to go: whoever ran `stop` may start another at once.
    trap 'kill $(tree $(pgrep -P $$)) 2>/dev/null; wait; rm -f "$state/pid"' EXIT
    trap 'exit 130' INT TERM
    echo "watching: the first build takes a few minutes, each save after it a few seconds (log: $log)"
    # A cache of its own, so an ordinary build beside it never waits for this one.
    ZIG_LOCAL_CACHE_DIR="$PWD/$state/cache" tools/zig build "$step" "${filters[@]}" -Dtest-jobs=4 \
        -fincremental --watch --debounce 400 --summary new --prefix "$state/out" > >(stamp >> "$log") 2>&1 &
    wait $!
}

# The build's output with the time each build ended after its summary line.
stamp() { perl -MTime::HiRes=time -ne 'BEGIN { $| = 1 } print; printf "\@\@done %.6f\n", time if /Build Summary/'; }

# When the newest file a build reads was saved.
newest() {
    perl -MFile::Find -MTime::HiRes=stat -e 'my $new = 0; find({ no_chdir => 1, wanted => sub { my @s = stat($_) or return; $new = $s[9] if -f _ && $s[9] > $new } }, grep { -e } @ARGV); printf "%.6f\n", $new' \
        src game tests tools vendor assets build.zig build.zig.zon
}

# Is any process of the watch working? (One that waits for a save only sleeps.)
busy() {
    local pid
    for pid in $(tree "$(cat "$state/pid")"); do
        case "$(ps -o stat= -p "$pid" 2>/dev/null)" in R* | D* | U*) return 0 ;; esac
    done
    return 1
}

wait_for_result() {
    local limit="${1:-100}" saved ended quiet=0 from result
    running || { echo "no watch runs: start one with tools/watch.sh start <step> <filter>..." >&2; exit 3; }
    saved="$(newest)"
    SECONDS=0
    # The last build must have ended after the last save, with nothing working for a second, longer than
    # the 400 ms the compiler waits for more saves: a build that was under way when the file was saved
    # ends after it too, and is followed by another.
    while [ "$quiet" -lt 4 ]; do
        ended="$(grep -a '^@@done' "$log" | tail -1 | cut -d' ' -f2)"
        if [ -n "$ended" ] && awk -v a="$ended" -v b="$saved" 'BEGIN { exit !(a > b) }' && ! busy; then quiet=$((quiet + 1)); else quiet=0; fi
        running || { tail -5 "$log" >&2; echo "the watch ended" >&2; exit 3; }
        if [ "$SECONDS" -ge "$limit" ]; then echo "still building after $limit s: ask again" >&2; exit 2; fi
        sleep 0.25
    done
    from="$(awk '/^@@done/ { before = last; last = NR } END { print before + 1 }' "$log")"
    result="$(tail -n +"$from" "$log" | sed $'s/\x1b\\[[0-9;]*m//g')"
    grep -aE 'error:|panic|leaked|^ +(expected|found|got) ' <<< "$result" | grep -v 'failed command' | cut -c1-400 | head -60
    grep -a 'Build Summary' <<< "$result" | tail -1
    ! grep -q 'failed' <<< "$(grep -a 'Build Summary' <<< "$result" | tail -1)"
}

case "${1:-}" in
    start) shift; start "$@" ;;
    wait) shift; wait_for_result "$@" ;;
    stop)
        running || { echo "no watch runs" >&2; exit 0; }
        kill "$(cat "$state/pid")"
        for _ in $(seq 40); do running || break; sleep 0.25; done
        ;;
    *) usage ;;
esac
