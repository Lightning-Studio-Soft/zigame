#!/usr/bin/env bash
# tools/net/soak.sh [--clients N] [--seconds S] [--project DIR] [--zigame PATH] [--work DIR] [--server-cpu C]
#
# The dedicated server's soak (docs/NETWORKING.md -> "A dedicated server"): `zigame serve` on this
# machine's loopback and N headless bot clients (`zigame net join ... --headless --bot`), for S
# seconds. It reports what a host has to know before renting one: the server's CPU (% of one core),
# its peak memory, the bytes a second it sends each client, its tick time (p50 / p99 / max), and the
# bots' corrections and any desync. Exit 0 when every bot stayed in and none saw a desync.
#
# The server is pinned to one core (`taskset`, --server-cpu, default 0) and the bots to the others,
# which is as near to a 1-vCPU server as one machine gets: what it cannot say is how much slower a
# cloud vCPU is than this core. Defaults: 16 clients, 1800 s (30 minutes).
#
# The project: by default one made under <work> (the `empty` template plus a floor, sixteen player
# bodies, one per slot, and a few crates, all `Replicated`); --project serves another (Knockabout:
# `zigame new <dir> --example knockabout`). Nothing leaves this machine: the server binds 127.0.0.1.
# Every zigame runs with HOME and the XDG folders under <work>/home, so the person's trust store and
# recent list are never touched. Build first: `tools/zig build -Doptimize=ReleaseFast --prefix
# zig-out-release` (in `nix develop` on NixOS).
set -u
cd "$(dirname "$0")/../.." || exit 2
zigame="zig-out-release/bin/zigame"
work=".zig-cache/soak"
clients=16
seconds=1800
project=""
server_cpu=0
while [ $# -gt 0 ]; do
    case "$1" in
        --clients) shift; clients="$1" ;;
        --seconds) shift; seconds="$1" ;;
        --project) shift; project="$1" ;;
        --zigame) shift; zigame="$1" ;;
        --work) shift; work="$1" ;;
        --server-cpu) shift; server_cpu="$1" ;;
        *) echo "usage: tools/net/soak.sh [--clients N] [--seconds S] [--project DIR] [--zigame PATH] [--work DIR] [--server-cpu C]" >&2; exit 2 ;;
    esac
    shift
done
[ -x "$zigame" ] || { echo "soak: no $zigame (build it: tools/zig build -Doptimize=ReleaseFast --prefix zig-out-release)" >&2; exit 2; }
zigame="$(cd "$(dirname "$zigame")" && pwd)/$(basename "$zigame")"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
home="$work/home"
logs="$work/logs"
rm -rf "$logs"
mkdir -p "$home/.config" "$logs"

# Every zigame in a scratch home: nothing of the person's is read or written.
scratch_env=(HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_DATA_HOME="$home/.local/share"
    XDG_CACHE_HOME="$home/.cache" XDG_STATE_HOME="$home/.local/state"
    ZIGAME_TRUSTED_PROJECTS="$home/trusted.json" ZIGAME_PERMISSIONS="$home/permissions.json"
    ZIGAME_EDITOR_SETTINGS="$home/editor.json" ZIGAME_RECENT_PROJECTS="$home/recent.json" ZIGAME_AUDIO=none)
zg() { env "${scratch_env[@]}" "$zigame" "$@"; }

make_project() {
    local dir="$1"
    rm -rf "$dir"
    zg new "$dir" --template empty --name soak > "$logs/new.log" 2>&1 || { echo "soak: zigame new failed ($logs/new.log)" >&2; exit 1; }
    mkdir -p "$dir/scripts"
    # Player N walks at 3 m/s on its own slot's actions; jump hops.
    cat > "$dir/scripts/player.lua" <<'LUA'
function on_start(self)
  self.state.slot = self:get("PlayerSlot").slot
end
function on_update(self, dt)
  local input = zigame.input.player(self.state.slot)
  local x, z = input.axis("Horizontal"), 0
  if input.action("right") then x = x + 1 end
  if input.action("left") then x = x - 1 end
  if input.action("fire") then z = z - 1 end
  local v = zigame.physics.get_velocity(self.id)
  if v then
    local vy = v.y
    if input.pressed("jump") and self:get("Transform").position.y < 0.6 then vy = 4 end
    zigame.physics.set_velocity(self.id, { x = x * 3, y = vy, z = z * 3 })
  end
end
LUA
    local body='"RigidBody":{"motion":"dynamic","mass":2,"friction":0.4,"restitution":0.1,"lock_rotation":true},"Collider":{"shape":"box","size":[0.4,0.4,0.4]}'
    zg scene "$dir" spawn Floor '{"Transform":{"position":[0,0,0],"scale":[40,1,40]},"MeshRenderer":{"mesh":"plane","material":"ground"},"RigidBody":{"motion":"static"},"Collider":{"shape":"plane"}}' >> "$logs/new.log" 2>&1 || exit 1
    local slot
    for slot in $(seq 1 16); do
        local x=$(( (slot - 1) % 4 * 3 - 4 )) z=$(( (slot - 1) / 4 * 3 - 4 ))
        zg scene "$dir" spawn "Player$slot" "{\"Transform\":{\"position\":[$x,0.4,$z]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"},$body,\"PlayerSlot\":{\"slot\":$slot},\"Script\":{\"path\":\"scripts/player.lua\"},\"Replicated\":{}}" >> "$logs/new.log" 2>&1 || exit 1
    done
    local crate
    for crate in 1 2 3 4 5 6; do
        zg scene "$dir" spawn "Crate$crate" "{\"Transform\":{\"position\":[$(( crate * 2 - 7 )),0.3,6]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":1,\"friction\":0.6,\"restitution\":0.1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]},\"Replicated\":{}}" >> "$logs/new.log" 2>&1 || exit 1
    done
}

if [ -z "$project" ]; then
    project="$work/project"
    make_project "$project"
fi
# The bots run on every core but the server's, and off its SMT sibling too, so the server has a
# whole physical core to itself.
siblings=$( (cat "/sys/devices/system/cpu/cpu$server_cpu/topology/thread_siblings_list" 2>/dev/null || echo "$server_cpu") |
    awk -F, '{ for (i = 1; i <= NF; i++) { n = split($i, r, "-"); for (c = r[1]; c <= r[n]; c++) printf "%s%d", (k++ ? "," : ""), c } }')
others=""
for cpu in $(seq 0 $(( $(nproc) - 1 ))); do
    case ",$siblings," in *",$cpu,"*) continue ;; esac
    others="${others:+$others,}$cpu"
done

# The server: loopback only, a free port, a little longer than the bots.
taskset -c "$server_cpu" env "${scratch_env[@]}" "$zigame" serve "$project" --bind 127.0.0.1 --port 0 --max-players "$clients" --seconds $(( seconds + 20 )) > "$logs/server.log" 2>&1 &
server_pid=$!
address=""
for _ in $(seq 1 100); do
    address=$(grep -o 'on 127\.0\.0\.1:[0-9]*' "$logs/server.log" 2>/dev/null | head -1 | cut -c4-)
    [ -n "$address" ] && break
    kill -0 "$server_pid" 2>/dev/null || break
    sleep 0.2
done
[ -n "$address" ] || { echo "soak: the server did not start ($logs/server.log)" >&2; kill "$server_pid" 2>/dev/null; exit 1; }
# taskset and env exec: the background pid is the zigame process itself.
zig_pid=$server_pid
echo "soak: serving $project on $address (pid $zig_pid on cpu $server_cpu); $clients bots for $seconds s"

bot_pids=()
for i in $(seq 1 "$clients"); do
    taskset -c "$others" env "${scratch_env[@]}" "$zigame" net join "$project" "$address" --model state_sync --headless --bot --seed "$i" --seconds "$seconds" > "$logs/bot$i.log" 2>&1 &
    bot_pids+=($!)
    sleep 0.25
done

# CPU (% of one core, every 5 s) and memory, from /proc.
hz=$(getconf CLK_TCK)
cpu_of() { awk '{ print $14 + $15 }' "/proc/$1/stat" 2>/dev/null; }
samples="$logs/cpu.tsv"
: > "$samples"
start=$(date +%s.%N)
last_ticks=$(cpu_of "$zig_pid")
last_time=$start
peak_kb=0
while kill -0 "$zig_pid" 2>/dev/null; do
    sleep 5
    now=$(date +%s.%N)
    ticks=$(cpu_of "$zig_pid") || break
    [ -n "$ticks" ] || break
    hwm=$(awk '/VmHWM/ { print $2 }' "/proc/$zig_pid/status" 2>/dev/null)
    [ -n "$hwm" ] && [ "$hwm" -gt "$peak_kb" ] && peak_kb=$hwm
    awk -v a="$last_ticks" -v b="$ticks" -v t0="$last_time" -v t1="$now" -v hz="$hz" -v s="$start" \
        'BEGIN { printf "%.0f\t%.1f\n", t1 - s, (b - a) / hz / (t1 - t0) * 100 }' >> "$samples"
    last_ticks=$ticks
    last_time=$now
done
wait "${bot_pids[@]}" 2>/dev/null
wait "$server_pid" 2>/dev/null

# Steady state: from 30 s in (every bot joined) to the bots' end.
read -r cpu_mean cpu_max < <(awk -v from=30 -v to="$seconds" '$1 >= from && $1 <= to { n++; sum += $2; if ($2 > max) max = $2 } END { if (n == 0) print "0 0"; else printf "%.1f %.1f\n", sum / n, max }' "$samples")
full=$(grep "^server: .* $clients of $clients players" "$logs/server.log" | tail -1)
final=$(grep "server done:" "$logs/server.log" | tail -1)
sent=$(echo "$full" | grep -o "sent [0-9]* B/s" | cut -d" " -f2)
received=$(echo "$full" | grep -o "received [0-9]* B/s" | cut -d" " -f2)
# Each bot ends with one line, `state sync: N corrections, max X cm, mean Y cm, ...`. A correction
# is any snapshot that moved what the client predicted, so N is about the snapshots received; the
# sizes are what a player sees. (The periodic `net: tick ...` log lines say "state sync" too.)
in_bots=0
desyncs=0
worst_cm=0
worst_mean_cm=0
for i in $(seq 1 "$clients"); do
    end=$(grep '^state sync:' "$logs/bot$i.log" | tail -1)
    [ -n "$end" ] || continue
    in_bots=$((in_bots + 1))
    case "$end" in *DESYNC*) desyncs=$((desyncs + 1)) ;; esac
    w=$(echo "$end" | grep -o 'max [0-9.]* cm' | cut -d' ' -f2)
    m=$(echo "$end" | grep -o 'mean [0-9.]* cm' | cut -d' ' -f2)
    worst_cm=$(awk -v a="$worst_cm" -v b="${w:-0}" 'BEGIN { print (b > a) ? b : a }')
    worst_mean_cm=$(awk -v a="$worst_mean_cm" -v b="${m:-0}" 'BEGIN { print (b > a) ? b : a }')
done
echo "soak: $clients clients, $seconds s, server on one core of $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ //')"
echo "  server cpu: mean $cpu_mean %, max $cpu_max % of one core (5 s samples, $samples)"
echo "  server peak memory: $(( peak_kb / 1024 )) MiB (VmHWM)"
echo "  with all $clients in (the last such line): ${full:-none: the server never held $clients players}"
echo "  per client: $(( ${sent:-0} / clients )) B/s from the server, $(( ${received:-0} / clients )) B/s to it"
echo "  $final"
echo "  bots: $in_bots of $clients finished in the match; $desyncs desyncs; corrections: the largest $worst_cm cm, the worst bot's mean $worst_mean_cm cm"
[ "$in_bots" -eq "$clients" ] && [ "$desyncs" -eq 0 ]
