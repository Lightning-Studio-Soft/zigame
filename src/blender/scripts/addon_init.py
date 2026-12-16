# zigame's Blender add-on (docs/ASSETS.md -> "The art pipeline";
# docs/PRIVACY.md -> "What listens").
#
# Written by zigame's setup into Blender's user add-ons as `zigame/__init__.py`
# (with `lib.py` beside it) and enabled by `startup/zigame_startup.py`. While
# it is enabled, this Blender listens on 127.0.0.1 at a port the OS picks, and
# writes {"port", "token", "pid", "blender", "file"} into zigame's per-user
# config folder (`blender-session.json`, readable by this user only) so the
# engine can find it. Every request is one JSON line and must carry the token;
# anything else is refused and the connection closed. Nothing but zigame on
# this machine can reach it: the socket is loopback-only and the token is in a
# file only this user can read.
#
# Requests (one JSON object per line, one answer per line):
#   {"token": T, "op": "ping"}                      -> {"ok": true, "blender": "5.2.2", "file": "..."}
#   {"token": T, "op": "run", "job": "<dir>", "args": {...}} -> {"ok": true, "result": ...}
#   {"token": T, "op": "report"}                    -> {"ok": true, "result": {...the scene...}}
#   {"token": T, "op": "open", "file": "<path>"}    -> {"ok": true}
# The work happens on Blender's main thread (a timer drains the queue), so the
# person can watch the model change in the window as the agent works.
bl_info = {
    "name": "zigame bridge",
    "author": "zigame",
    "version": (1, 0, 0),
    "blender": (4, 2, 0),
    "location": "Runs in the background; zigame drives it",
    "description": "Lets the zigame editor run scripts, render views and export glTF in this Blender.",
    "category": "Import-Export",
}

import json
import os
import queue
import secrets
import socket
import sys
import threading
import traceback

import bpy

from . import lib

_server = None


def session_file_path():
    """Where zigame looks for the session file (the same rule as the engine's
    `blender/bridge.zig`): the per-user config folder."""
    if os.environ.get("ZIGAME_BLENDER_SESSION"):
        return os.environ["ZIGAME_BLENDER_SESSION"]
    if sys.platform.startswith("win"):
        base = os.environ.get("APPDATA") or os.path.join(os.path.expanduser("~"), "AppData", "Roaming")
    elif sys.platform == "darwin":
        base = os.path.join(os.path.expanduser("~"), "Library", "Application Support")
    else:
        base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(base, "zigame", "blender-session.json")


class _Server:
    def __init__(self):
        self.token = secrets.token_hex(16)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(4)
        self.port = self.sock.getsockname()[1]
        self.queue = queue.Queue()
        self.stopping = False
        self.thread = threading.Thread(target=self._accept_loop, name="zigame-bridge", daemon=True)
        self.thread.start()
        self.write_session_file()
        bpy.app.timers.register(self._pump, first_interval=0.1, persistent=True)

    def write_session_file(self):
        path = session_file_path()
        os.makedirs(os.path.dirname(path), exist_ok=True)
        # `bpy.data` is a `_RestrictData` while add-ons register at start-up
        # (the 5.2.2 live drive: "'_RestrictData' object has no attribute
        # 'filepath'"), so the file's name is best effort here.
        try:
            filepath = bpy.data.filepath
        except AttributeError:
            filepath = ""
        payload = {
            "port": self.port,
            "token": self.token,
            "pid": os.getpid(),
            "blender": bpy.app.version_string,
            "file": filepath,
        }
        flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
        handle = os.open(path, flags, 0o600)
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            json.dump(payload, out)
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass

    def remove_session_file(self):
        path = session_file_path()
        try:
            with open(path, "r", encoding="utf-8") as handle:
                current = json.load(handle)
            if current.get("pid") == os.getpid():
                os.remove(path)
        except (OSError, ValueError):
            pass

    def _accept_loop(self):
        while not self.stopping:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn):
        try:
            conn.settimeout(600)
            data = b""
            while b"\n" not in data:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
                if len(data) > 8 << 20:
                    break
            line = data.split(b"\n", 1)[0]
            try:
                request = json.loads(line.decode("utf-8"))
            except ValueError:
                request = None
            if not isinstance(request, dict) or request.get("token") != self.token:
                conn.sendall(b'{"ok": false, "error": "refused: bad token"}\n')
                return
            done = threading.Event()
            box = {}
            self.queue.put((request, box, done))
            done.wait(timeout=3600)
            answer = box.get("answer", {"ok": False, "error": "the job did not finish"})
            conn.sendall((json.dumps(answer, default=str) + "\n").encode("utf-8"))
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def _pump(self):
        """Blender's main thread, ten times a second: run what the socket brought."""
        if self.stopping:
            return None
        try:
            request, box, done = self.queue.get_nowait()
        except queue.Empty:
            return 0.1
        try:
            box["answer"] = self._handle(request)
        except Exception as error:  # noqa: BLE001 - reported to the caller
            box["answer"] = {"ok": False, "error": "%s: %s" % (type(error).__name__, error),
                             "traceback": traceback.format_exc()}
        finally:
            done.set()
        return 0.01

    def _handle(self, request):
        op = request.get("op")
        if op == "ping":
            return {"ok": True, "blender": bpy.app.version_string, "file": bpy.data.filepath, "pid": os.getpid()}
        if op == "report":
            return {"ok": True, "result": lib.report_scene()}
        if op == "open":
            path = request.get("file", "")
            if path and os.path.isfile(path):
                bpy.ops.wm.open_mainfile(filepath=path, use_scripts=False)
            else:
                bpy.ops.wm.read_homefile(use_empty=True)
            self.write_session_file()
            return {"ok": True, "file": bpy.data.filepath}
        if op == "run":
            job = request.get("job", "")
            args = dict(request.get("args") or {})
            wanted = args.get("file", "")
            if wanted and os.path.abspath(bpy.data.filepath) != os.path.abspath(wanted):
                if os.path.isfile(wanted):
                    bpy.ops.wm.open_mainfile(filepath=wanted, use_scripts=False)
                else:
                    bpy.ops.wm.read_homefile(use_empty=True)
            result = lib.run_job(job, args, lib)
            self.write_session_file()
            return {"ok": True, "result": result}
        return {"ok": False, "error": "unknown op %r" % op}

    def stop(self):
        self.stopping = True
        try:
            self.sock.close()
        except OSError:
            pass
        self.remove_session_file()


_attempts = 0


def _note_failure(text):
    """What went wrong, in a file beside the session file: Blender's stdout
    is block-buffered when it is a file, so a print would never be read."""
    try:
        path = session_file_path() + ".error"
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(text + "\n")
    except OSError:
        pass


def _start():
    """Start listening — on a timer, once Blender is up: `register()` runs
    while `bpy.data` is still restricted, and a socket opened there would
    also hold up the start. Retried every second, ten times: the first tick
    can land while start-up is still restricted."""
    global _server, _attempts
    if _server is not None:
        return None
    _attempts += 1
    try:
        _server = _Server()
    except Exception:  # noqa: BLE001 - noted, retried, never fatal
        _note_failure("attempt %d: %s" % (_attempts, traceback.format_exc()))
        return 1.0 if _attempts < 10 else None
    return None


def register():
    if bpy.app.background:
        return  # headless jobs use bootstrap.py; no socket in batch mode
    # `persistent`: a timer that is not survives no file load, and a Blender
    # started on a .blend (a double-click, `blender art/hero.blend`) loads it
    # right after start-up — the live drive's window never listened until this.
    bpy.app.timers.register(_start, first_interval=0.2, persistent=True)


def unregister():
    global _server
    if _server is not None:
        _server.stop()
        _server = None
