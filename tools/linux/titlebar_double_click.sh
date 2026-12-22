#!/usr/bin/env bash
# Double-clicking the editor's title bar maximizes the window and a second double-click restores
# it, on Linux (docs/TESTING.md -> "The window on Linux").
#
#   tools/linux/titlebar_double_click.sh [--zigame <binary>] [--keep] [wayland|libdecor|x11]...
#
# Runs the editor (default: zig-out-release/bin/zigame, the ReleaseFast build) on its welcome
# sheet in a headless nested session (tools/linux/nested_session.sh), never on the desktop you
# run it from:
#   wayland   labwc, SDL's xdg-shell path
#   libdecor  labwc with SDL_VIDEO_WAYLAND_PREFER_LIBDECOR=1, SDL's libdecor path
#   x11       Xvfb with openbox
# The pointer is a virtual one (wlrctl; xdotool on X11). The window's state is read back from a
# picture of the output over a magenta desktop on Wayland (does the window fill it?) and from
# _NET_WM_STATE on X11. Exit 0 when every backend passes; the scratch folder with every log is
# kept with --keep.
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
zigame="$repo/zig-out-release/bin/zigame"
keep=0
backends=()
args=("$@")
while [ $# -gt 0 ]; do
    case "$1" in
        --zigame) zigame="$(realpath "$2")"; shift 2 ;;
        --keep) keep=1; shift ;;
        wayland | libdecor | x11) backends+=("$1"); shift ;;
        *) echo "usage: $0 [--zigame <binary>] [--keep] [wayland|libdecor|x11]..." >&2; exit 2 ;;
    esac
done
[ ${#backends[@]} -gt 0 ] || backends=(wayland libdecor x11)

source "$repo/tools/linux/nested_session.sh"
nested_init titlebar "$zigame" "$keep" labwc wlr-randr wlrctl swaybg grim imagemagick xorg.xvfb openbox xdotool xorg.xprop -- "${args[@]}"
editor_args=()

# A loaded machine can be slow between the two presses: a generous double-click time keeps the
# pair a pair. The radius stays SDL's.
export SDL_MOUSE_DOUBLE_CLICK_TIME=1500
# The title bar's empty strip, in window coordinates: the middle of the 36 px bar, between the
# wordmark and the window buttons.
click_x=240 click_y=18

failures=0
report() { # report <backend> <0|1> <what>
    if [ "$2" = 1 ]; then echo "ok   $1: $3"; else echo "FAIL $1: $3"; failures=$((failures + 1)); fi
}

# The output's pixel at <x> <y>, as r,g,b.
output_pixel() {
    grim -g "$1,$2 1x1" -t ppm - | magick - -format '%[fx:int(255*p{0,0}.r+0.5)],%[fx:int(255*p{0,0}.g+0.5)],%[fx:int(255*p{0,0}.b+0.5)]' info:
}
# Whether the window fills the output, or the magenta desktop shows at its top-left corner.
# The picture decides: wlrctl's state:maximized never matches a window under labwc.
fills_output() {
    [ "$(output_pixel 1 1)" != 255,0,255 ] && [ "$(output_pixel 3198 1998)" != 255,0,255 ]
}
shows_desktop() {
    [ "$(output_pixel 1 1)" = 255,0,255 ]
}

run_wayland() { # run_wayland <name> [editor env...]
    local name="$1"; shift
    local dir="$scratch/$name"
    if ! start_labwc "$dir"; then report "$name" 0 "labwc did not start ($dir/labwc.log)"; return; fi
    swaybg -c '#ff00ff' >"$dir/swaybg.log" 2>&1 &
    nested_pids+=($!)
    # Give the seat a pointer before the window opens: each wlrctl call brings its own and the
    # seat keeps the capability, but a click sent before the window has bound the seat's pointer
    # never reaches it.
    wlrctl pointer move -10000 -10000
    start_editor "$dir/editor.log" SDL_VIDEO_DRIVER=wayland "$@"
    if ! wait_for 60 wlrctl toplevel find app_id:zigame; then
        report "$name" 0 "no editor window ($dir/editor.log)"; return
    fi
    sleep 3 # its first frames, and the hit test installed
    double_click() { # at <x> <y> on the output
        wlrctl pointer move -10000 -10000
        wlrctl pointer move "$1" "$2"
        wlrctl pointer click left
        wlrctl pointer click left
    }
    double_click $((40 + click_x)) $((40 + click_y))
    if wait_for 5 fills_output; then
        report "$name" 1 "a double-click on the title bar maximizes the window"
    else
        report "$name" 0 "a double-click on the title bar left the window unmaximized"
        echo "skip $name: restoring (never maximized)"
        kill "$editor_pid" 2>/dev/null || true
        unset WAYLAND_DISPLAY
        return
    fi
    sleep 1
    # Maximized, the window starts at the output's corner.
    double_click "$click_x" "$click_y"
    if wait_for 5 shows_desktop; then
        report "$name" 1 "a second double-click restores it"
    else
        report "$name" 0 "a second double-click left it maximized"
    fi
    kill "$editor_pid" 2>/dev/null || true
    unset WAYLAND_DISPLAY
}

run_x11() {
    local dir="$scratch/x11"
    if ! start_xvfb "$dir"; then report x11 0 "Xvfb did not start ($dir/xvfb.log)"; return; fi
    start_editor "$dir/editor.log" SDL_VIDEO_DRIVER=x11
    local wid=""
    for _ in $(seq 600); do
        wid="$(xdotool search --onlyvisible --pid "$editor_pid" 2>/dev/null | head -n 1 || true)"
        [ -n "$wid" ] && break
        sleep 0.1
    done
    if [ -z "$wid" ]; then report x11 0 "no editor window ($dir/editor.log)"; unset DISPLAY; return; fi
    sleep 3
    local maximized="case \"\$(xprop -id $wid _NET_WM_STATE)\" in *_NET_WM_STATE_MAXIMIZED_VERT*) ;; *) exit 1 ;; esac"
    xdotool mousemove --window "$wid" "$click_x" "$click_y" click --repeat 2 --delay 120 1
    if wait_for 5 sh -c "$maximized"; then
        report x11 1 "a double-click on the title bar maximizes the window"
    else
        report x11 0 "a double-click on the title bar left the window unmaximized"
        echo "skip x11: restoring (never maximized)"
        kill "$editor_pid" 2>/dev/null || true
        unset DISPLAY
        return
    fi
    sleep 1
    xdotool mousemove --window "$wid" "$click_x" "$click_y" click --repeat 2 --delay 120 1
    if wait_for 5 sh -c "! $maximized"; then
        report x11 1 "a second double-click restores it"
    else
        report x11 0 "a second double-click left it maximized"
    fi
    kill "$editor_pid" 2>/dev/null || true
    unset DISPLAY
}

for backend in "${backends[@]}"; do
    case "$backend" in
        wayland) run_wayland wayland ;;
        libdecor) run_wayland libdecor SDL_VIDEO_WAYLAND_PREFER_LIBDECOR=1 ;;
        x11) run_x11 ;;
    esac
done
[ $failures = 0 ]
