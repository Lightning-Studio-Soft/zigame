#!/usr/bin/env bash
# Results seconds after a save (docs/TESTING.md -> "Seconds after a save"): the compiler keeps what it built
# and patches in what an edit changed. Tests, GPU tests and shaders included; the program; or only its errors.
#
#   tools/watch.sh start test:core procgen version_tests   # a terminal or the background; Ctrl+C or `stop` ends it
#   tools/watch.sh start program                           # the editor and the game template, in .zig-cache/watch-program/out/bin
#   tools/watch.sh start check [-Dtarget=x86_64-windows-gnu]   # `zig build check`: the compiler's errors, no binary
#   tools/watch.sh wait [program|check] [seconds]          # files saved: waits for their result and prints what is wrong
#   tools/watch.sh stop [program|check]
#
# The three can run side by side. A filter is one word, as in -Dtest-filter; `test:core` keeps about 1 GB of
# memory, `test:engine` (the GPU tests too) about 3 GB. `wait` exits 0 when all is well, 1 when something failed,
# 2 when it is still building after its seconds (100 unless you say), 3 when no watch runs, 4 when no build
# came after the last save, 5 when the watch must be started again because of a file it reads only then. Without
# a word `wait` and `stop` mean the tests' watch. Caches and logs are in .zig-cache/watch, watch-program and
# watch-check. Closing the terminal ends a watch; one an agent started in the background runs until `stop`.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

usage() { sed -n '5,9p' "$0" | sed 's/^# *//' >&2; exit 64; }
# Each kind of watch has a folder of its own.
use() { what="$1"; state=.zig-cache/watch; [ "$1" = tests ] || state+="-$1"; log=$state/log; }
running() { [ -f "$state/pid" ] && kill -0 "$(cat "$state/pid")" 2>/dev/null; }
tree() { local pid; for pid in "$@"; do echo "$pid"; tree $(pgrep -P "$pid"); done; }
# `kill -9` of this script leaves its compiler running, and a second one must never use the same cache.
end_leftover() {
    local pid; pid="$(cat "$state/compiler" 2>/dev/null)" || return 1
    rm -f "$state/compiler"
    [[ "$(ps -o args= -p "$pid" 2>/dev/null)" == *"--prefix $state/out"* ]] || return 1
    kill $(tree "$pid") 2>/dev/null
    for _ in $(seq 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
}

# What the compiler reads only when a watch starts, with a checksum: the build script and what it imports, the pins,
# C and C++ code, whose new library the kept program never takes in, and the docs, which go into it as a copy. A
# file changed back counts as unchanged.
at_start() {
    find build.zig build.zig.zon .zigversion README.md AGENTS.md CHANGELOG.md CONTRIBUTING.md docs src game tests tools vendor -type f \( \
        -name 'build.zig*' -o -name .zigversion -o -name zigame_zig.txt -o -path src/version.zig -o -path 'tools/test_runner/*' -o -path 'vendor/lua/*' \
        -o -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.h' -o -name '*.hpp' -o -name '*.inl' \
        -o -path 'docs/*.md' -o ! -path '*/*' \) -exec cksum {} + 2>/dev/null | sort -k3
}
stock_words="this is the ordinary Zig: after a struct or an enum changes its size it can keep old code; start this watch again then (docs/TESTING.md)"

start() {
    local step="${1:-}" steps=() options=() word again=
    [ $# -gt 0 ] || usage
    shift
    case "$step" in
        test | test:core | test:engine | test:all | test:tools)
            [ $# -gt 0 ] || usage
            use tests
            steps=("$step")
            for word in "$@"; do options+=("-Dtest-filter=$word"); done
            options+=(-Dtest-jobs=4)
            ;;
        program | check)
            for word in "$@"; do case "$word" in -D*) options+=("$word") ;; *) usage ;; esac; done
            use "$step"
            again=" $step"
            if [ "$step" = program ]; then steps=(zigame game-template); else steps=(check); fi
            ;;
        *) usage ;;
    esac
    if running; then echo "a watch runs already (pid $(cat "$state/pid")); tools/watch.sh stop$again ends it" >&2; exit 1; fi
    end_leftover
    mkdir -p "$state"
    at_start > "$state/at-start"
    rm -f "$state/stock"
    case "$("$(tools/zig --where -fincremental "${options[@]}" 2>/dev/null)" version 2>/dev/null)" in
        *.zigame.*) ;;
        *) : > "$state/stock"; echo "$stock_words" >&2 ;;
    esac
    : > "$log"
    echo $$ > "$state/pid"
    # Gone, not only told to go: whoever ran `stop` may start another at once.
    trap 'kill $(tree $(pgrep -P $$)) 2>/dev/null; wait; rm -f "$state/pid" "$state/compiler"' EXIT
    trap 'exit 130' INT TERM
    echo "watching: the first build takes a few minutes, each save after it a few seconds (log: $log)"
    # A cache of its own, so an ordinary build beside it never waits for this one.
    ZIG_LOCAL_CACHE_DIR="$PWD/$state/cache" tools/zig build "${steps[@]}" "${options[@]}" \
        -fincremental --watch --debounce 100 --summary new --prefix "$state/out" > >(stamp >> "$log") 2>&1 &
    echo $! > "$state/compiler"
    wait $!
}

# The build's output with the time each build ended after its summary line.
stamp() { perl -MTime::HiRes=time -ne 'BEGIN { $| = 1 } print; printf "\@\@done %.6f\n", time if /Build Summary/'; }

# When the newest file in these folders was saved, and its name; without those `at_start` compares.
newest() {
    perl -MFile::Find -MTime::HiRes=stat -e 'my ($new, $name) = (0, ""); my %skip; if (open my $list, "<", shift) { /^\S+ \S+ (.*)/ and $skip{$1} = 1 while <$list> }
        find({ no_chdir => 1, wanted => sub { my @s = stat($_) or return; ($new, $name) = ($s[9], $_) if -f _ && $s[9] > $new && !$skip{$_} } }, grep { -e } @ARGV); printf "%.6f %s\n", $new, $name' \
        "$state/at-start" src game tests tools vendor assets
}

# Is any process of the watch working? (One that waits for a save only sleeps.)
# One `ps` for all of them: one for each process took a second on a busy machine. Linux' shows every thread
# (-L): the compiler's first one can sleep while others work.
busy() {
    { ps -eLo pid=,ppid=,stat= 2>/dev/null || ps -axo pid=,ppid=,stat=; } | awk -v root="$(cat "$state/pid")" '
        { parent[$1] = $2; if ($3 ~ /^[RDU]/) working[$1] = 1 }
        END {
            for (pid in working) for (up = pid; up in parent && up > 1; up = parent[up]) if (up == root) exit 0
            exit 1
        }'
}

wait_for_result() {
    local limit="${1:-100}" saved file ended quiet=0 idle=0 from result word changed
    if ! running; then
        if [ "$what" = tests ]; then word="<step> <filter>..."; else word="$what"; fi
        echo "no watch runs: start one with tools/watch.sh start $word" >&2
        exit 3
    fi
    changed="$(at_start | diff "$state/at-start" - | sed -n 's/^[<>] [0-9]* [0-9]* //p' | sort -u)"
    word="$(grep -v '\.md$' <<< "$changed" | head -1)"
    if [ -n "$word" ]; then echo "start this watch again (stop, then start): what it builds still has the old $word" >&2; exit 5; fi
    [ -z "$changed" ] || echo "what this watch builds still has the old $(head -1 <<< "$changed"): start it again if you look at the docs inside"
    read -r saved file <<< "$(newest)"
    SECONDS=0
    # The last build must have ended after the last save, with nothing working for half a second, longer
    # than the 100 ms the compiler waits for more saves: a build that was under way when the file was saved
    # ends after it too, and is followed by another. Nothing working for five seconds without a build after
    # the save: none will come. As a rule no program of this watch reads that file.
    while [ "$quiet" -lt 4 ]; do
        ended="$(grep -a '^@@done' "$log" | tail -1 | cut -d' ' -f2)"
        if [ -n "$ended" ] && awk -v a="$ended" -v b="$saved" 'BEGIN { exit !(a > b) }'; then
            idle=0
            if busy; then quiet=0; else quiet=$((quiet + 1)); fi
        else
            quiet=0
            if [ -z "$ended" ] || busy; then idle=0; else idle=$((idle + 1)); fi
            [ "$idle" -lt 34 ] || break
        fi
        running || { tail -5 "$log" >&2; echo "the watch ended" >&2; exit 3; }
        if [ "$SECONDS" -ge "$limit" ]; then echo "still building after $limit s: ask again" >&2; exit 2; fi
        sleep 0.15
    done
    from="$(awk '/^@@done/ { before = last; last = NR } END { print before + 1 }' "$log")"
    result="$(tail -n +"$from" "$log" | tr -d '\0' | sed $'s/\x1b\\[[0-9;]*m//g')"
    grep -aE 'error:|panic|leaked|^ +(expected|found|got) ' <<< "$result" | grep -v 'failed command' | cut -c1-400 | head -60
    grep -a 'Build Summary' <<< "$result" | tail -1
    [ ! -e "$state/stock" ] || echo "$stock_words"
    if [ "$idle" -gt 0 ]; then echo "that was before $file was saved, and no build came after it: nothing this watch builds reads that file, or the watch hangs (stop and start it)" >&2; exit 4; fi
    ! grep -q 'failed' <<< "$(grep -a 'Build Summary' <<< "$result" | tail -1)"
}

verb="${1:-}"
[ $# -gt 0 ] && shift
use tests
if [ "$verb" != start ]; then case "${1:-}" in program | check) use "$1"; shift ;; esac; fi
case "$verb" in
    start) start "$@" ;;
    wait) wait_for_result "$@" ;;
    stop)
        if ! running; then end_leftover && echo "the compiler of a watch that was killed ran on: ended" >&2 || echo "no watch runs" >&2; exit 0; fi
        kill "$(cat "$state/pid")"
        for _ in $(seq 40); do running || break; sleep 0.25; done
        ;;
    *) usage ;;
esac
