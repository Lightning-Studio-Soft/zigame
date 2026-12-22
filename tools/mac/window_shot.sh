#!/bin/bash
# A picture of a zigame window on a Mac, cut out of a capture of the screen
# (docs/TESTING.md).
#
#   tools/mac/window_shot.sh <zigame pid> <out.png> [<bar.png>]
#
# <out.png> is the window; <bar.png>, when given, its top 70 pt at full resolution (the title
# bar, for measuring). The whole-screen capture never leaves this script: it is cropped to the
# window and deleted. From SSH `screencapture -l` and `-R` are refused even with the permission,
# which is why the screen is captured whole. Needs the calling program allowed under Privacy &
# Security -> Screen & System Audio Recording (over SSH: /usr/libexec/sshd-keygen-wrapper).
#
# Refuses, saying why, when the screen is locked (the capture would be the lock screen) or the
# window is not the frontmost one (the picture would be of whatever covers it). A sleeping
# display captures as solid black, so it is woken first.
set -euo pipefail

pid="${1:?the zigame process id}"; out="${2:?an output .png}"; bar="${3:-}"
here="$(cd "$(dirname "$0")" && pwd)"

if grep -q '<true/>' <<< "$(ioreg -n Root -d1 -a | grep -A1 CGSSessionScreenIsLocked)"; then
    echo "window_shot: the screen is locked" >&2; exit 2
fi
caffeinate -u -t 2 &
sleep 1

# Pixels per point of the main display (2 on a Retina one): the window list is in points, the
# capture in pixels.
scale="$(osascript -l JavaScript -e 'ObjC.import("AppKit"); $.NSScreen.mainScreen.backingScaleFactor' 2>/dev/null || echo 2)"
front="$(/usr/bin/python3 -I "$here/live_input.py" "$pid" front)"
read -r owner x y width height <<<"$(echo "$front" | /usr/bin/python3 -I -c '
import json, sys
scale = float(sys.argv[1] or 2)
window = json.load(sys.stdin)
bounds = window.get("bounds", {})
print(window.get("pid", 0), *(int(bounds.get(key, 0) * scale) for key in ("X", "Y", "Width", "Height")))' "$scale")"
if [ "$owner" != "$pid" ]; then
    echo "window_shot: the frontmost window is not zigame $pid's: $front" >&2; exit 2
fi

scratch="$(mktemp -d -t zigame-screen)"
trap 'rm -rf "$scratch"' EXIT
whole="$scratch/screen.png"
screencapture -x "$whole"
sips -c "$height" "$width" --cropOffset "$y" "$x" "$whole" --out "$out" >/dev/null
if [ -n "$bar" ]; then
    sips -c "$(/usr/bin/python3 -I -c 'import sys; print(int(70 * float(sys.argv[1] or 2)))' "$scale")" "$width" --cropOffset "$y" "$x" "$whole" --out "$bar" >/dev/null
fi
echo "$front"
