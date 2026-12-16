"""Guarded mouse and key input for a zigame window on macOS (AGENTS.md rule 8;
docs/TESTING.md).

  python3 -I tools/mac/live_input.py <zigame pid> front                  # what is in front, as JSON
  python3 -I tools/mac/live_input.py <zigame pid> click <x> <y>          # window points from its top-left
  python3 -I tools/mac/live_input.py <zigame pid> drag <x1> <y1> <x2> <y2>
  python3 -I tools/mac/live_input.py <zigame pid> key <keycode> [cmd] [ctrl] [shift] [alt]
  python3 -I tools/mac/live_input.py <zigame pid> activate               # make it the app keys go to

Nothing is sent unless the frontmost ordinary window belongs to <zigame pid> and, for the
mouse, the point is inside that window; a key also needs zigame to be the app keys go to (exit 2
otherwise). Nothing is raised: `activate` makes zigame that app only while no other app's window
is on screen, which is what a click on it would do — a click posted from a background process
does not activate a window a LaunchAgent started (measured on macOS 26.6). Needs the calling program allowed under Privacy & Security -> Accessibility (over SSH
that program is /usr/libexec/sshd-keygen-wrapper). Only the system's own Python and frameworks.
"""
import ctypes
import json
import subprocess
import sys
import time

cg = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")


class CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, CGPoint, ctypes.c_uint32]
cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
cg.CGEventSetFlags.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
cg.CFRelease.argtypes = [ctypes.c_void_p]

MOVED, LEFT_DOWN, LEFT_UP, LEFT_DRAGGED = 5, 1, 2, 6
FLAGS = {"shift": 1 << 17, "ctrl": 1 << 18, "alt": 1 << 19, "cmd": 1 << 20}
# The modifier keys themselves (left-hand ones). A key's flags alone are not enough: SDL tracks the
# modifiers from their own key events, so Cmd+K posted as one K with the Cmd flag reaches the app
# as a bare K.
MODIFIER_KEYS = {"cmd": 55, "shift": 56, "alt": 58, "ctrl": 59}

FRONT_APP = 'ObjC.import("AppKit"); $.NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier'

FRONT = (
    'ObjC.import("CoreGraphics"); const all = ObjC.deepUnwrap(ObjC.castRefToObject('
    "$.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly, 0)))"
    ".filter(w => w.kCGWindowLayer === 0 && w.kCGWindowAlpha > 0); "
    "JSON.stringify(all.length ? {pid: all[0].kCGWindowOwnerPID, owner: all[0].kCGWindowOwnerName, "
    "id: all[0].kCGWindowNumber, bounds: all[0].kCGWindowBounds, windows: all.length} : {})"
)


def front():
    out = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", FRONT], capture_output=True, text=True).stdout.strip()
    return json.loads(out or "{}")


def front_app():
    out = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", FRONT_APP], capture_output=True, text=True).stdout.strip()
    return int(out) if out.isdigit() else None


def key_event(code, down, flags):
    event = cg.CGEventCreateKeyboardEvent(None, code, down)
    cg.CGEventSetFlags(event, flags)
    cg.CGEventPost(0, event)
    cg.CFRelease(event)
    time.sleep(0.04)


def guarded(pid, point=None):
    """The front window if it is zigame's (and holds `point`, in window points), else exit 2."""
    window = front()
    if window.get("pid") != pid:
        print(f"nothing sent: the front window is {window.get('owner')} (pid {window.get('pid')}), not zigame {pid}")
        sys.exit(2)
    bounds = window["bounds"]
    if point is not None:
        x, y = point
        if not (0 <= x < bounds["Width"] and 0 <= y < bounds["Height"]):
            print(f"nothing sent: ({x}, {y}) is outside the {bounds['Width']}x{bounds['Height']} window")
            sys.exit(2)
    return bounds


def mouse(kind, x, y):
    event = cg.CGEventCreateMouseEvent(None, kind, CGPoint(x, y), 0)
    cg.CGEventPost(0, event)
    cg.CFRelease(event)


def main():
    pid, action, rest = int(sys.argv[1]), sys.argv[2], sys.argv[3:]
    if action == "front":
        print(json.dumps(front()))
    elif action == "click":
        x, y = float(rest[0]), float(rest[1])
        bounds = guarded(pid, (x, y))
        sx, sy = bounds["X"] + x, bounds["Y"] + y
        mouse(MOVED, sx, sy)
        time.sleep(0.15)
        if guarded(pid, (x, y)) != bounds:
            print("nothing sent: the window moved")
            sys.exit(2)
        mouse(LEFT_DOWN, sx, sy)
        time.sleep(0.06)
        mouse(LEFT_UP, sx, sy)
        print(f"clicked ({x}, {y}) in the window = screen ({sx}, {sy})")
    elif action == "drag":
        x1, y1, x2, y2 = (float(value) for value in rest[:4])
        bounds = guarded(pid, (x1, y1))
        sx, sy, ex, ey = bounds["X"] + x1, bounds["Y"] + y1, bounds["X"] + x2, bounds["Y"] + y2
        mouse(MOVED, sx, sy)
        time.sleep(0.15)
        mouse(LEFT_DOWN, sx, sy)
        for step in range(1, 13):
            time.sleep(0.03)
            mouse(LEFT_DRAGGED, sx + (ex - sx) * step / 12, sy + (ey - sy) * step / 12)
        time.sleep(0.05)
        mouse(LEFT_UP, ex, ey)
        print(f"dragged ({x1}, {y1}) -> ({x2}, {y2}) in the window")
    elif action == "key":
        guarded(pid)
        if front_app() != pid:
            print(f"nothing sent: keys would go to pid {front_app()}, not zigame {pid} (try `activate`)")
            sys.exit(2)
        code = int(rest[0])
        names = rest[1:]
        flags = 0
        for name in names:  # modifiers down, one at a time, as a keyboard sends them
            flags |= FLAGS[name]
            key_event(MODIFIER_KEYS[name], True, flags)
        key_event(code, True, flags)
        key_event(code, False, flags)
        for name in reversed(names):
            flags &= ~FLAGS[name]
            key_event(MODIFIER_KEYS[name], False, flags)
        print(f"key {code} with {names}")
    elif action == "activate":
        window = front()
        if window.get("pid") != pid or window.get("windows", 0) != 1:
            others = window.get("owner") if window.get("pid") != pid else f"{window.get('windows')} windows"
            print(f"nothing done: zigame's must be the only window on screen ({others})")
            sys.exit(2)
        ax = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        ax.AXUIElementCreateApplication.restype = ctypes.c_void_p
        ax.AXUIElementCreateApplication.argtypes = [ctypes.c_int]
        ax.AXUIElementSetAttributeValue.restype = ctypes.c_int32
        ax.AXUIElementSetAttributeValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
        cf.CFStringCreateWithCString.restype = ctypes.c_void_p
        cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        name = cf.CFStringCreateWithCString(None, b"AXFrontmost", 0x08000100)
        error = ax.AXUIElementSetAttributeValue(ax.AXUIElementCreateApplication(pid), name, ctypes.c_void_p.in_dll(cf, "kCFBooleanTrue"))
        time.sleep(0.5)
        print(f"activate: error {error}; keys now go to pid {front_app()}")
    else:
        print(__doc__)
        sys.exit(1)


main()
