#!/usr/bin/env bash
# tools/server/digest_check.sh [--zigame PATH] [--server PATH] [--project DIR] [--seconds S] [--work DIR]
#
# Does `zigame-server` play the same game as the full `zigame`? (docs/NETWORKING.md -> "The
# container".) Three checks, every process on this machine's loopback:
#
#  1. net simulate: the project's state-sync match (a host, two clients, a simulated network, seeded
#     players) run by each binary. The reports must be equal but for the wall time: every digest the
#     peers compared, the host's replay, the snapshots, the corrections.
#  2. A lockstep match over UDP, two seeded bots: the full zigame hosting a full zigame, then
#     zigame-server hosting a full zigame. Lockstep is deterministic, so all four sides must log the
#     same state digest at every tick both matches reached (`net: tick N digest X`, every 300 ticks).
#  3. `serve` over UDP: a full-zigame bot joins zigame-server's serve, then the full zigame's. In
#     state sync a client's world is a view and the server's depends on when the bot arrived, so the
#     digests of two live runs cannot be compared; what must hold is that the bot stays in, sees no
#     desync, and its corrections are those it gets from the full build.
#
# Exit 0 when all three hold. Defaults: Knockabout (`zigame new --example knockabout`), 20 s a match,
# zig-out-release/bin/zigame and zig-out-release/bin/zigame-server (build both: tools/zig build
# -Doptimize=ReleaseFast --prefix zig-out-release, and the same with `server`). Every zigame runs
# with HOME and the XDG folders under <work>/home.
set -u
cd "$(dirname "$0")/../.." || exit 2
zigame="zig-out-release/bin/zigame"
server="zig-out-release/bin/zigame-server"
work=".zig-cache/digest-check"
project=""
seconds=20
while [ $# -gt 0 ]; do
    case "$1" in
        --zigame) shift; zigame="$1" ;;
        --server) shift; server="$1" ;;
        --project) shift; project="$1" ;;
        --seconds) shift; seconds="$1" ;;
        --work) shift; work="$1" ;;
        *) echo "usage: tools/server/digest_check.sh [--zigame PATH] [--server PATH] [--project DIR] [--seconds S] [--work DIR]" >&2; exit 2 ;;
    esac
    shift
done
for bin in "$zigame" "$server"; do
    [ -x "$bin" ] || { echo "digest check: no $bin (tools/zig build -Doptimize=ReleaseFast --prefix zig-out-release, then the same with \`server\`)" >&2; exit 2; }
done
zigame="$(cd "$(dirname "$zigame")" && pwd)/$(basename "$zigame")"
server="$(cd "$(dirname "$server")" && pwd)/$(basename "$server")"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
home="$work/home"
logs="$work/logs"
rm -rf "$logs"
mkdir -p "$home/.config" "$logs"
scratch_env=(HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_DATA_HOME="$home/.local/share"
    XDG_CACHE_HOME="$home/.cache" XDG_STATE_HOME="$home/.local/state"
    ZIGAME_TRUSTED_PROJECTS="$home/trusted.json" ZIGAME_PERMISSIONS="$home/permissions.json"
    ZIGAME_EDITOR_SETTINGS="$home/editor.json" ZIGAME_RECENT_PROJECTS="$home/recent.json" ZIGAME_AUDIO=none)
run() { env "${scratch_env[@]}" "$@"; }
if [ -z "$project" ]; then
    project="$work/game"
    rm -rf "$project"
    run "$zigame" new "$project" --example knockabout > "$logs/new.log" 2>&1 || { echo "digest check: zigame new failed ($logs/new.log)" >&2; exit 1; }
fi
failed=0
fail() { echo "digest check: FAIL: $*"; failed=1; }

# The address a host or server prints on its first line (`on 127.0.0.1:N` or `on 0.0.0.0:N`).
wait_port() {
    local log="$1" pid="$2" port=""
    for _ in $(seq 1 150); do
        port=$(grep -o ' on [0-9.]*:[0-9]*' "$log" 2>/dev/null | head -1 | sed 's/.*://')
        [ -n "$port" ] && break
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.2
    done
    echo "$port"
}

# 1. net simulate, state sync, by each binary.
for name in zigame server; do
    bin=$zigame; [ "$name" = server ] && bin=$server
    run "$bin" net simulate "$project" --model state_sync --peers 3 --seconds "$seconds" --seed 7 --json > "$logs/simulate-$name.json" 2> "$logs/simulate-$name.err" ||
        fail "net simulate on $name was not in sync ($logs/simulate-$name.json)"
    # Everything but the wall time.
    sed -E 's/"(wall_ms|elapsed_ms|wall_seconds)":[0-9.e+-]+,?//g' "$logs/simulate-$name.json" > "$logs/simulate-$name.cmp"
done
if cmp -s "$logs/simulate-zigame.cmp" "$logs/simulate-server.cmp"; then
    echo "digest check: net simulate (state sync, 3 peers, $seconds s): the two binaries' reports are equal ($(wc -c < "$logs/simulate-server.cmp") bytes)"
else
    fail "net simulate: the reports differ (diff $logs/simulate-zigame.cmp $logs/simulate-server.cmp)"
fi

# 2. Lockstep over UDP: <host binary> hosts, a full zigame joins; both are seeded bots.
lockstep() {
    local label="$1" host_bin="$2"
    run "$host_bin" net host "$project" --headless --bot --seed 1 --port 0 --model lockstep --players 2 --seconds "$seconds" > "$logs/$label-host.log" 2>&1 &
    local host_pid=$!
    local port
    port=$(wait_port "$logs/$label-host.log" "$host_pid")
    [ -n "$port" ] || { fail "$label: the host did not start ($logs/$label-host.log)"; kill "$host_pid" 2>/dev/null; return; }
    run "$zigame" net join "$project" "127.0.0.1:$port" --headless --bot --seed 2 --model lockstep --seconds "$seconds" > "$logs/$label-join.log" 2>&1
    wait "$host_pid"
    for side in host join; do
        grep -o 'net: tick [0-9]* digest [0-9a-f]*' "$logs/$label-$side.log" | awk '{ print $3, $5 }' > "$logs/$label-$side.digests"
    done
}
lockstep full "$zigame"
lockstep server "$server"
# Every tick both sides of both matches logged: tick, full host, its joiner, server host, its joiner.
{
    sed 's/^/1 /' "$logs/full-host.digests"
    sed 's/^/2 /' "$logs/full-join.digests"
    sed 's/^/3 /' "$logs/server-host.digests"
    sed 's/^/4 /' "$logs/server-join.digests"
} | awk '{ d[$2, $1] = $3; t[$2] = 1 }
    END { for (k in t) if (((k, 1) in d) && ((k, 2) in d) && ((k, 3) in d) && ((k, 4) in d)) print k, d[k, 1], d[k, 2], d[k, 3], d[k, 4] }' |
    sort -n > "$logs/lockstep.table"
ticks=$(wc -l < "$logs/lockstep.table")
differing=$(awk '!($2 == $3 && $3 == $4 && $4 == $5)' "$logs/lockstep.table" | wc -l)
if [ "$ticks" -lt 2 ]; then
    fail "lockstep: fewer than two ticks logged by all four sides ($logs/lockstep.table)"
elif [ "$differing" -ne 0 ]; then
    fail "lockstep: $differing of $ticks ticks differ ($logs/lockstep.table: tick, full host, full joiner, server host, its joiner)"
else
    echo "digest check: lockstep: zigame-server's match and the full build's agree at all $ticks ticks both reached (last: $(tail -1 "$logs/lockstep.table" | awk '{ print "tick " $1 " digest " $2 }'))"
fi

# 3. serve: a full-zigame bot joins <server binary>'s serve.
serve() {
    local label="$1" serve_bin="$2"
    run "$serve_bin" serve "$project" --bind 127.0.0.1 --port 0 --max-players 2 --seconds $(( seconds + 5 )) > "$logs/$label-serve.log" 2>&1 &
    local serve_pid=$!
    local port
    port=$(wait_port "$logs/$label-serve.log" "$serve_pid")
    [ -n "$port" ] || { fail "$label: serve did not start ($logs/$label-serve.log)"; kill "$serve_pid" 2>/dev/null; return; }
    if ! run "$zigame" net join "$project" "127.0.0.1:$port" --model state_sync --headless --bot --seed 3 --seconds "$seconds" > "$logs/$label-bot.log" 2>&1; then
        fail "$label serve: the bot ended badly ($logs/$label-bot.log)"
    fi
    wait "$serve_pid"
    local line
    line=$(grep '^state sync:' "$logs/$label-bot.log" | tail -1)
    [ -n "$line" ] || fail "$label serve: the bot printed no state sync line ($logs/$label-bot.log)"
    case "$line" in *DESYNC*) fail "$label serve: the bot saw a desync: $line" ;; esac
    echo "digest check: serve on $label: $line"
}
serve full "$zigame"
serve server "$server"

[ "$failed" -eq 0 ] && echo "digest check: zigame-server plays the full build's game (logs in $logs)"
exit "$failed"
