#!/usr/bin/env bash
# The editor's window corners on a Linux desktop (docs/TESTING.md -> "The window on Linux"):
# pictures of the four corners of a borderless editor window, captured from the compositor.
#
#   tools/linux/window_corners.sh [--zigame <binary>] [--scale 1.75] [--keep] <out folder>
#
# Runs the editor (default: zig-out-release/bin/zigame, the ReleaseFast build) on a new empty
# project in labwc on wlroots' headless backend (tools/linux/nested_session.sh), over a magenta
# desktop, so a pixel of the window that is not the window's shows as magenta. Writes
# corner-<tl|tr|bl|br>.png (32 x 32 logical pixels around each corner, at the output's scale)
# and prints the pixel at the window's top-left corner, each corner's diagonal, and how many
# desktop pixels show in the window's square corner and inside the window. Exit 0 when the
# pixels outside the frame's arcs are the desktop (the window is transparent there, whatever it
# draws inside its frame) and no desktop pixel shows inside.
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
zigame="$repo/zig-out-release/bin/zigame"
keep=0 scale=1.75 out=""
args=("$@")
while [ $# -gt 0 ]; do
    case "$1" in
        --zigame) zigame="$(realpath "$2")"; shift 2 ;;
        --scale) scale="$2"; shift 2 ;;
        --keep) keep=1; shift ;;
        -*) echo "usage: $0 [--zigame <binary>] [--scale 1.75] [--keep] <out folder>" >&2; exit 2 ;;
        *) out="$(realpath -m "$1")"; shift ;;
    esac
done
[ -n "$out" ] || { echo "usage: $0 [--zigame <binary>] [--scale 1.75] [--keep] <out folder>" >&2; exit 2; }

source "$repo/tools/linux/nested_session.sh"
nested_init corners "$zigame" "$keep" labwc wlr-randr wlrctl swaybg grim imagemagick -- "${args[@]}"
mkdir -p "$out"

dir="$scratch/wayland"
start_labwc "$dir" "$scale" || { echo "labwc did not start ($dir/labwc.log)" >&2; exit 1; }
swaybg -c '#ff00ff' >"$dir/swaybg.log" 2>&1 &
nested_pids+=($!)

"$nested_zigame" new "$scratch/project" --template empty >"$dir/new.log" 2>&1 ||
    { echo "zigame new failed ($dir/new.log)" >&2; exit 1; }
editor_args=(editor "$scratch/project" --demo)
start_editor "$dir/editor.log" SDL_VIDEO_DRIVER=wayland
wait_for 60 wlrctl toplevel find app_id:zigame || { echo "no editor window ($dir/editor.log)" >&2; exit 1; }
wait_for 60 grep -q "editor shell ready" "$dir/editor.log" || { echo "the shell never drew ($dir/editor.log)" >&2; exit 1; }
sleep 4 # a few frames of the shell
# Away from the window, so no hover state is in the picture.
wlrctl pointer move -10000 -10000

# The window's size in logical pixels, from the editor's own log ("win=1280x720").
read -r width height <<<"$(sed -n 's/.*SDL3: .* win=\([0-9]*\)x\([0-9]*\).*/\1 \2/p' "$dir/editor.log" | head -n 1)"
left=40 top=40 right=$((40 + width)) bottom=$((40 + height))
grim -g "$((left - 8)),$((top - 8)) 32x32" "$out/corner-tl.png"
grim -g "$((right - 24)),$((top - 8)) 32x32" "$out/corner-tr.png"
grim -g "$((left - 8)),$((bottom - 24)) 32x32" "$out/corner-bl.png"
grim -g "$((right - 24)),$((bottom - 24)) 32x32" "$out/corner-br.png"
grim "$out/output.png"

# The window's top-left pixel sits 8 logical pixels into the top-left picture.
offset="$(awk -v s="$scale" 'BEGIN { printf "%d", 8 * s + 0.5 }')"
side="$(magick "$out/corner-tl.png" -format '%w' info:)"
# A pixel of a picture as r,g,b.
pixel_at() { # <picture> <x> <y>
    magick "$1" -format "%[fx:int(255*p{$2,$3}.r+0.5)],%[fx:int(255*p{$2,$3}.g+0.5)],%[fx:int(255*p{$2,$3}.b+0.5)]" info:
}
corner="$(pixel_at "$out/corner-tl.png" "$offset" "$offset")"
# How many pixels of a region of a picture are the desktop's magenta.
desktop_pixels() { # <picture> <geometry>
    magick "$1" -crop "$2" +repage -fuzz 8% -fill black +opaque '#ff00ff' -fill white -opaque '#ff00ff' \
        -format '%[fx:int(mean*w*h+0.5)]' info:
}
# In the window's square at the corner, and inside the window away from its corners (inset by
# twice the frame's 12 px radius), in physical pixels of the whole output.
in_corner="$(desktop_pixels "$out/corner-tl.png" "$((side - offset))x$((side - offset))+$offset+$offset")"
inside="$(awk -v s="$scale" -v l="$left" -v t="$top" -v w="$width" -v h="$height" \
    'BEGIN { i = 24; printf "%dx%d+%d+%d", (w - 2 * i) * s, (h - 2 * i) * s, (l + i) * s, (t + i) * s }')"
in_window="$(desktop_pixels "$out/output.png" "$inside")"
# Along each corner's diagonal, from the window's corner pixel inwards: the first pixels lie
# wholly outside the frame's arc (radius 12 px at the scale) and must be the desktop, whatever
# the window draws inside its frame (the title bar, a pane).
far="$(awk -v s="$scale" 'BEGIN { printf "%d", 24 * s - 1 }')"
reach="$(awk -v s="$scale" 'BEGIN { printf "%d", 12 * s * (1 - 1 / sqrt(2)) - 1.25 }')"
drawn_outside=""
for spec in "tl $offset $offset 1 1" "tr $far $offset -1 1" "bl $offset $far 1 -1" "br $far $far -1 -1"; do
    read -r name x y dx dy <<<"$spec"
    line=""
    for k in $(seq 0 $((reach + 5))); do
        pixel="$(pixel_at "$out/corner-$name.png" $((x + k * dx)) $((y + k * dy)))"
        line+=" $pixel"
        if [ "$k" -le "$reach" ] && [ "$pixel" != 255,0,255 ] && [[ "$drawn_outside" != *"$name"* ]]; then
            drawn_outside+=" $name"
        fi
    done
    echo "diagonal $name (desktop expected for the first $((reach + 1))):$line"
done
echo "window ${width}x${height} at scale $scale; top-left corner pixel $corner"
echo "desktop pixels in the window's square top-left corner: $in_corner; inside the window, away from its corners: $in_window"
echo "pictures: $out/corner-{tl,tr,bl,br}.png, $out/output.png"
status=0
if [ "$corner" != 255,0,255 ]; then
    echo "FAIL the window's corner pixel is $corner, not the desktop: the corner is drawn outside the frame's arc"
    status=1
fi
if [ -n "$drawn_outside" ]; then
    echo "FAIL the window draws outside its frame's arc along the diagonal at:$drawn_outside"
    status=1
fi
if [ "$in_window" != 0 ]; then
    echo "FAIL $in_window desktop pixels show through the window"
    status=1
fi
[ $status = 0 ] && echo "ok   the desktop shows outside the frame's arc, and nowhere inside the window"
exit $status
