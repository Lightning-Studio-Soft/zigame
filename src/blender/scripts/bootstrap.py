# zigame's headless runner: `blender --background [file] --disable-autoexec
# --python-exit-code 2 --python <job>/bootstrap.py -- --job <job> --kind <k> ...`
#
# Written beside `lib.py`, `script.py` and `params.json` into the job folder
# (`src/blender/bridge.zig`). Runs the job with the shared library and prints
# the result between the markers; a script that raises makes Blender exit with
# the code `--python-exit-code` named, and the traceback is on stderr.
import os
import sys

_here = os.path.dirname(os.path.abspath(__file__))
if _here not in sys.path:
    sys.path.insert(0, _here)

import lib  # noqa: E402  (the copy beside this file)

_args = lib.parse_args(sys.argv)
_job = _args.get("job") or _here
_answer = lib.run_job(_job, _args, lib)
lib.emit_result(_answer)
