#!/usr/bin/env bash
# tools/functional_check.sh [--zigame PATH] [--work DIR] [--only step,step]
#
# What CI runs after the build, run on THIS machine (CI is billing-blocked, CLAUDE.md -> Rules):
# every template's and example's play tests, the Phase 13 gate, the replay-determinism check, the
# bench count gates, and the platformer packaged for this OS and played. tools/verify.sh is the
# test suites; this is the product used the way a person and an agent use it. One line per step;
# each step's log is <work>/logs/<step>.log. Exit 0 only when every step passed.
#
#   steps: templates examples gate13 determinism bench scale package web
#
# Build first: `tools/zig build` (and `tools/zig build web` for the web step). On NixOS run it in
# `nix develop`. Projects are made under <work> (default .zig-cache/functional), and every zigame
# and every built game runs with HOME and the XDG folders inside <work>/home: the trust store,
# recent projects and a single file's unpack folder land there, never in the person's own
# (docs/TESTING.md -> "Two kinds of test"). tools/zig keeps the real HOME (its caches live there).
set -u
cd "$(dirname "$0")/.." || exit 2
zigame="zig-out/bin/zigame"
work=".zig-cache/functional"
only=""
while [ $# -gt 0 ]; do
    case "$1" in
        --zigame) shift; zigame="$1" ;;
        --work) shift; work="$1" ;;
        --only) shift; only=",$1," ;;
        *) echo "usage: tools/functional_check.sh [--zigame PATH] [--work DIR] [--only step,step]" >&2; exit 2 ;;
    esac
    shift
done
[ -f "$zigame.exe" ] && zigame="$zigame.exe"
[ -x "$zigame" ] || { echo "no $zigame: run tools/zig build first" >&2; exit 2; }
zigame="$(cd "$(dirname "$zigame")" && pwd)/$(basename "$zigame")"
rm -rf "$work" && mkdir -p "$work/logs" || exit 2
work="$(cd "$work" && pwd)"
case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    *) os=windows ;;
esac
failed=0
home="$work/home"
mkdir -p "$home"

# A command with the person's per-user folders swapped for <work>/home.
sandboxed() {
    HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_DATA_HOME="$home/.local/share" \
        XDG_CACHE_HOME="$home/.cache" XDG_STATE_HOME="$home/.local/state" "$@"
}
zg() { sandboxed "$zigame" "$@"; }

wanted() { [ -z "$only" ] || case "$only" in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

# step <name> <function>: runs the function with its output in the step's log.
step() {
    wanted "$1" || return 0
    local log="$work/logs/$1.log" start
    start=$(date +%s)
    if "$2" > "$log" 2>&1; then
        echo "PASS $1 ($(( $(date +%s) - start )) s)"
    else
        failed=1
        echo "FAIL $1 ($(( $(date +%s) - start )) s) — $log"
        grep -a -i "error\|fail\|panic\|diverged" "$log" | grep -v "(warn)" | head -8 | sed 's/^/    /'
    fi
}

templates() {
    local template
    for template in empty sandbox3d platformer top_down_2d platformer_game; do
        echo "== $template"
        zg new "$work/$template" --template "$template" || return 1
        zg test "$work/$template" || return 1
    done
}

examples() {
    local example
    for example in mushroom_forest sky_climb afterimage swarmfall seedworld knockabout; do
        echo "== $example"
        zg new "$work/example-$example" --example "$example" || return 1
        zg check "$work/example-$example" || return 1
        zg test "$work/example-$example" || return 1
    done
}

# The guard must FAIL on the broken walkway, naming the fall, and pass on the fix (CI's step).
gate13() {
    sandboxed bash src/ops/gate13/project.sh "$zigame" "$work/gate13-bug" || return 1
    if zg test "$work/gate13-bug" --filter enemy > "$work/gate13-bug.out" 2>&1; then
        echo "the guard passed on the broken walkway"; cat "$work/gate13-bug.out"; return 1
    fi
    grep -q "the enemy fell through the floor" "$work/gate13-bug.out" || { echo "the guard failed, but not on the fall"; cat "$work/gate13-bug.out"; return 1; }
    sandboxed bash src/ops/gate13/project.sh "$zigame" "$work/gate13" --fixed || return 1
    zg test "$work/gate13" || return 1
}

# The same replay twice gives the same digest on every frame (CI's step).
determinism() {
    local project="$work/determinism" run
    zg new "$project" --template platformer || return 1
    cat > "$project/check.replay" <<'EOF'
{"zigame_replay":1,"scene":"scenes/main.json","seed":1,"step":0.016666668}
{"frame":0,"kind":"action","name":"right","phase":"hold"}
{"frame":30,"kind":"action","name":"jump","phase":"press","frames":1}
{"frame":120,"kind":"action","name":"up","phase":"hold"}
{"frame":200,"kind":"action","name":"right","phase":"release"}
EOF
    for run in 1 2; do
        zg run "$project" --replay check.replay --until 600 --digest > "$work/run$run.out" 2> "$work/run$run.err" || { cat "$work/run$run.err"; return 1; }
        grep -v '^info' < "$work/run$run.out" > "$work/run$run.txt" || true
    done
    [ "$(wc -l < "$work/run1.txt")" -ge 600 ] || { echo "fewer than 600 digest lines"; head -20 "$work/run1.out"; return 1; }
    diff "$work/run1.txt" "$work/run2.txt" || { echo "two runs of the same replay diverged"; return 1; }
    echo "600 frames, identical digests in both runs"
}

# Counts gate, the clock is printed (CI's step; ZIGAME_NO_PERF_ASSERTS is the documented opt-out).
bench() {
    local project="$work/bench"
    zg new "$project" --template platformer || return 1
    zg bench "$project" --frames 300 --json --write-baseline > "$work/bench-baseline.json" || return 1
    ZIGAME_NO_PERF_ASSERTS=1 zg bench "$project" --frames 300 --json --compare > "$work/bench-compare.json" || return 1
    local field
    for field in '"frames": 300' '"entities": 25' '"allocations_per_frame"' '"physics":' '"render":' '"ui":'; do
        grep -q "$field" "$work/bench-compare.json" || { echo "bench report lacks $field"; cat "$work/bench-compare.json"; return 1; }
    done
    grep -oE '"ms_per_frame": [0-9.]+' "$work/bench-compare.json" | head -1
}

scale() {
    local project="$work/scale"
    zg new "$project" --template empty || return 1
    tools/zig build fixtures -- --scale "$project" || return 1
    zg bench "$project" --scene scenes/scale.json --frames 120 --json --write-baseline > "$work/scale-baseline.json" || return 1
    ZIGAME_NO_PERF_ASSERTS=1 zg bench "$project" --scene scenes/scale.json --frames 120 --json --compare > "$work/scale-compare.json" || return 1
    grep -q '"entities": 10502' "$work/scale-compare.json" || { echo "the scale scene is not 10,502 entities"; return 1; }
    grep -q '"regressed": false' "$work/scale-compare.json" || { echo "a count regressed"; cat "$work/scale-compare.json"; return 1; }
    grep -oE '"(ms_per_frame|load_ms)": [0-9.]+' "$work/scale-compare.json"
}

# The platformer packaged the way a person ships it from this OS, then played headless.
package() {
    local project="$work/package" out="$work/dist" name launcher
    zg new "$project" --template platformer --name Packcheck || return 1
    zg build "$project" --out "$out" || return 1
    launcher="$out/Packcheck/Packcheck"
    [ "$os" = windows ] && launcher="$launcher.exe"
    sandboxed "$launcher" --headless --seconds 2 || { echo "the folder bundle did not play"; return 1; }
    case "$os" in
        linux)
            zg build "$project" --out "$out" --targz || return 1
            ls "$out"/*linux*.tar.gz || return 1
            zg build "$project" --out "$out" --deb || return 1
            ls "$out"/*.deb || return 1
            ;;
        macos)
            zg build "$project" --out "$out" --mac-app || return 1
            ls -d "$out"/*.app || return 1
            sandboxed "$out/Packcheck.app/Contents/MacOS/Packcheck" --headless --seconds 2 || { echo "the .app did not play"; return 1; }
            ;;
    esac
    zg build "$project" --out "$out" --single-file || return 1
    local single="$out/Packcheck-single/Packcheck"
    [ "$os" = windows ] && single="$single.exe"
    # It unpacks itself into the (sandboxed) data folder on its first run.
    sandboxed "$single" --headless --seconds 2 || { echo "the single file did not play"; return 1; }
    ls "$home"/.local/share/zigame/games/ || return 1
}

# The browser build: the web module, then a project built for the web (docs/WEB.md).
web() {
    local project="$work/web"
    tools/zig build web || return 1
    zg new "$project" --template platformer --name Webcheck || return 1
    zg build "$project" --out "$work/web-dist" --web --wasm zig-out/web/zigame.wasm || return 1
    ls "$work/web-dist"/Webcheck-web/index.html "$work/web-dist"/Webcheck-web.zip || return 1
}

echo "functional checks on $os with $zigame"
step templates templates
step examples examples
step gate13 gate13
step determinism determinism
step bench bench
step scale scale
step package package
step web web
if [ "$failed" -eq 0 ]; then echo "functional: all passed (logs in $work/logs)"; else echo "functional: FAILED (logs in $work/logs)"; fi
exit "$failed"
