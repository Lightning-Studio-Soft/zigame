# zigame's headless runner: `blender --background [file] --disable-autoexec
# --python-exit-code 2 --python <job>/bootstrap.py -- --job <job> --kind <k> ...`
#
# Written beside `lib.py`, `script.py` and `params.json` into the job folder
# (`src/blender/bridge.zig`). Runs the job with the shared library and prints
# the result between the markers; a script that raises makes Blender exit with
# the code `--python-exit-code` named, and the traceback is on stderr. Then the
# file's `.glb`, when the job folder asks for it (`lib.make_twin`).
import os
import sys

_here = os.path.dirname(os.path.abspath(__file__))
if _here not in sys.path:
    sys.path.insert(0, _here)

# A job's folder is new every time: bytecode kept for it is never read again.
_written = sys.dont_write_bytecode
sys.dont_write_bytecode = True
import lib  # noqa: E402  (the copy beside this file)

sys.dont_write_bytecode = _written

lib.end_with_parent()
_args = lib.parse_args(sys.argv)
_job = _args.get("job") or _here
_answer = lib.run_job(_job, _args, lib)
lib.emit_result(_answer)
if not lib.was_refused(_answer):
    lib.make_twin(_job, _args)
