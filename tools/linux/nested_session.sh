# The headless nested sessions the Linux window checks run the editor in (docs/TESTING.md ->
# "The window on Linux"). Sourced, not run: tools/linux/titlebar_double_click.sh and
# tools/linux/window_corners.sh.
#
#   nested_init <tag> <zigame binary> <keep 0|1> <nixpkgs attribute>... -- "$@"
#       re-runs the calling script inside the dev shell and a `nix shell` of the tools it needs,
#       then points HOME, XDG_* and the editor's settings files at a scratch folder ($scratch)
#       and unsets DISPLAY and WAYLAND_DISPLAY, so nothing reaches the desktop it runs from.
#   start_labwc <dir> [scale]   a wlroots headless compositor; exports WAYLAND_DISPLAY
#   start_xvfb <dir>            Xvfb with openbox; exports DISPLAY
#   start_editor <log> [env...] the editor, from $scratch/cwd; its pid in $editor_pid
#   wait_for <seconds> <command...>
#
# Vulkan is Mesa's lavapipe. Everything started is killed on exit.

nested_init() {
    local tag="$1" zigame="$2" keep="$3"
    shift 3
    local packages=()
    while [ $# -gt 0 ] && [ "$1" != -- ]; do packages+=("$1"); shift; done
    shift
    nested_repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    nested_keep="$keep"
    if [ -z "${IN_NIX_SHELL:-}" ]; then
        # The dev shell gives the editor its libraries (LD_LIBRARY_PATH).
        exec nix develop "$nested_repo" -c "$0" "$@"
    fi
    if [ -z "${ZIGAME_NESTED_TOOLS:-}" ]; then
        local attributes=()
        for package in "${packages[@]}"; do attributes+=("nixpkgs#$package"); done
        ZIGAME_NESTED_TOOLS=1 exec nix shell --inputs-from "$nested_repo" "${attributes[@]}" -c "$0" "$@"
    fi
    if [ -z "${VK_ICD_FILENAMES:-}" ]; then
        local mesa
        mesa="$(nix build --inputs-from "$nested_repo" nixpkgs#mesa --no-link --print-out-paths | head -n 1)"
        export VK_ICD_FILENAMES="$mesa/share/vulkan/icd.d/lvp_icd.x86_64.json"
    fi
    [ -x "$zigame" ] || { echo "$tag: no editor at $zigame (build it with -Doptimize=ReleaseFast --prefix zig-out-release)" >&2; exit 2; }
    nested_zigame="$zigame"

    scratch="$(mktemp -d "${TMPDIR:-/tmp}/zigame-$tag.XXXXXX")"
    nested_pids=()
    nested_run_dir=""
    trap nested_cleanup EXIT

    unset DISPLAY WAYLAND_DISPLAY WAYLAND_SOCKET
    export HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config" XDG_DATA_HOME="$scratch/home/.local/share"
    export XDG_STATE_HOME="$scratch/home/.local/state" XDG_CACHE_HOME="$scratch/home/.cache"
    export ZIGAME_TRUSTED_PROJECTS="$scratch/trusted.json" ZIGAME_PERMISSIONS="$scratch/permissions.json"
    export ZIGAME_EDITOR_SETTINGS="$scratch/editor_settings.json" ZIGAME_RECENT_PROJECTS="$scratch/recent.json"
    # A short path: a socket's name is held to 108 bytes.
    nested_run_dir="$(mktemp -d /tmp/zigame-run.XXXXXX)"
    export XDG_RUNTIME_DIR="$nested_run_dir"
    mkdir -p "$HOME" "$scratch/cwd"
}

nested_cleanup() {
    for pid in "${nested_pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
    [ -n "$nested_run_dir" ] && rm -rf "$nested_run_dir"
    if [ "$nested_keep" = 1 ]; then echo "kept $scratch"; else rm -rf "$scratch"; fi
}

# Poll `$@` for up to $1 seconds.
wait_for() {
    local seconds="$1"; shift
    local tries=$((seconds * 10))
    while [ $tries -gt 0 ]; do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 0.1; tries=$((tries - 1))
    done
    return 1
}

# labwc on wlroots' headless backend. Every window opens at (40, 40) on the output, so the
# window's own coordinates are the output's less 40, and without labwc's title bar, which a
# libdecor window would otherwise get and a click meant for the app would land on; `scale`
# (default 1) is the output's.
start_labwc() {
    local dir="$1" scale="${2:-1}"
    mkdir -p "$dir/labwc"
    cat >"$dir/labwc/rc.xml" <<'EOF'
<?xml version="1.0"?>
<labwc_config>
  <windowRules>
    <windowRule identifier="*" serverDecoration="no"><action name="MoveTo" x="40" y="40" /></windowRule>
  </windowRules>
</labwc_config>
EOF
    WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=1 \
        labwc -C "$dir/labwc" -s "sh -c 'echo \$WAYLAND_DISPLAY > $dir/display'" >"$dir/labwc.log" 2>&1 &
    nested_pids+=($!)
    wait_for 20 test -s "$dir/display" || return 1
    export WAYLAND_DISPLAY
    WAYLAND_DISPLAY="$(cat "$dir/display")"
    # Room for a 1280x960 window at any scale the checks use.
    wlr-randr --output HEADLESS-1 --custom-mode 3200x2000 --scale "$scale" >>"$dir/labwc.log" 2>&1 || return 1
}

# Xvfb (on the abstract socket only: /tmp/.X11-unix need not be writable, and is not this
# script's) with openbox.
start_xvfb() {
    local dir="$1"
    mkdir -p "$dir"
    Xvfb -displayfd 3 -screen 0 1600x1100x24 -nolisten tcp -nolisten unix 3>"$dir/display" >"$dir/xvfb.log" 2>&1 &
    nested_pids+=($!)
    wait_for 20 test -s "$dir/display" || return 1
    export DISPLAY=":$(cat "$dir/display")"
    openbox >"$dir/openbox.log" 2>&1 &
    nested_pids+=($!)
    sleep 1
}

start_editor() {
    local log="$1"; shift
    (cd "$scratch/cwd" && exec env "$@" "$nested_zigame" "${editor_args[@]}" >"$log" 2>&1) &
    nested_pids+=($!)
    editor_pid=$!
}
