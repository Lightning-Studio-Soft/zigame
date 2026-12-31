# zigame — Testing and debugging

> **One line:** put input in, step, then look at what happened **by numbers** — a state
> digest, an event trace, pixel statistics — instead of by eye.

The harness has **two users** and one implementation behind them:
 every capability is a click, a CLI command and an MCP tool over one
`ops` function).

| | The developer, or an agent in a terminal / CI | The agent hosted inside the editor |
| --- | --- | --- |
| Runs tests | `zigame test .` | the `run_tests` tool |
| Plays the game | `zigame run . --replay bug.replay` | `play_look`, or `inject_input` → `step` |
| Plays it and looks | `zigame play-look . "90 up:hold" "25 jump"` | `play_look` |
| Sees what happened | `zigame events .` | the `events` tool, `zigame://events` |
| Sees the picture | a golden PNG in a test | `probe_pixels`, then `screenshot` |
| Measures | `zigame bench .` | the `bench` tool; `get_timings` for the numbers the session already has |
| Compares two runs | `--digest` | `get_state`'s digest |
| Watches one number | `zigame eval . Enemy.Transform.position.y` | the `eval` tool (read-only), the console's watch strip |
| Reproduces a reported bug | `zigame run . --replay bug.replay` | the `replay` tool |
| Sees what is on disk | `zigame snapshot . ls`, `zigame replay . ls` | `list_snapshots`, `list_replays` |

Everything here is in the **core** tier (`src/harness/`), so `zig build test` covers it: no
GPU, no window, no wall-clock waiting anywhere.

## Two kinds of test: the engine's and a game's

They are different things, and neither stands in for the other.

**The engine** is Zig unit tests. `tools/zig build test` is the core tier — ECS, ops,
scripting, physics, audio, packaging and this whole harness; `test:all` when a GPU layer
changed; `web-check` when the core tier did; `zig fmt --check` is the linter. A change that
could cost frame time also runs `tools/zig build perf-check -Doptimize=ReleaseFast` on a test
machine, the machine `tests/perf/*.json` names — anywhere else it answers `NOT
GATED` and fails rather than guess ("The engine's gate: `zig build perf-check`"). A change to a
reader of project files (a scene, a model, a picture, a save, a replay, `project.json`, a
sidecar, the update manifest) runs `tools/zig build fuzz` longer than the default too, and a
crash it finds ships as the fix plus its input as `tests/fuzz/<target>/repro-*` ("Fuzzing").
The editor's own UI is measured, not photographed ("The UI dump and lint"). A test's `git`
reads none of the person's settings: in a test build `util/git_process.zig` points
`GIT_CONFIG_GLOBAL` at `/dev/null` for every git it starts (not on Windows), so an
`init.defaultBranch` in someone's `~/.gitconfig` cannot rename a test repository's `master`.
A `git` process costs about 30 ms on Windows before it does anything, so a test's repository is
made once per test binary (`util/repo_template.zig`): the first test that asks runs `git init`,
the settings and the first commits, the template keeps every file in memory, and every later test
gets the same bytes in its own scratch folder with no `git` started. `project/test_project.zig`'s
`createWithGit` does that for a project `Project.create` makes with git. A test that holds a path
to a number of `git` processes counts them with `git_process.spawnCount()`.
A test that starts a program in the place of one that isn't zigame's own, such as an older zigame,
starts the stand-in, `tests/stand_in/main.zig` (`util/stand_in_testing.zig` says where it is). It is
built with the tests and does what its first argument says, the same on every system. A shell script
there would leave the test out on Windows.
Never set an environment variable on the build's test Run step instead: that freezes the
WHOLE environment at configure time, and a cached configuration then runs the suite with
another shell's `LD_LIBRARY_PATH` — the GPU tier skipped ~800 tests that way ("no headless
GPU (NoGpuAdapter)", SDL's "No available video device"). On NixOS run the suites inside
`nix develop`: the GPU tier needs the Vulkan loader and the Wayland/X11 libraries on
`LD_LIBRARY_PATH`.
A build keeps the result of tests that passed, and by itself it takes no notice of the environment they saw. So
`testRun` in `build.zig` has the variables that change a test count for it (`tools/test_runner/environment.zig`:
every `ZIGAME_*`, the Vulkan driver and its switches, the loader's path, the display): a run on Direct3D 12 or
with the card hidden is never taken for the one before it on Vulkan.
A GPU error that no error scope catches no longer aborts the test binary: it fails the test that met
it (docs/RENDERING.md → "GPU errors"), so a test that counts errors still pushes its own scope
(`compute.ErrorScope`) and pops it once, whatever happens, or it swallows the next test's errors.

**A game** — a project, a template, anything with a `project.json` — is verified by **playing
it**, with one loop for a person, for CI and for the agent: `inject_input` → `step` →
`events` / `get_state` / `probe_pixels` → `screenshot` ("Live control" below). The answers are
numbers to quote — the order-independent `state_digest` over every component field, an event
trace with frame numbers, mean/min/max luma over a rectangle — because a screenshot only ever
proves "something rendered". What should keep working becomes a `tests/*.lua` play test
(`zigame test .`, and `zigame check .` runs them too); what should keep being fast becomes a
`zigame bench --compare` baseline; a bug becomes a `.replay` that reproduces it in one command.
Every template ships play tests, and CI runs them for all four on every runner ("CI").

## Determinism — what is guaranteed and what is not

**The simulation runs at a fixed 1/60 s step** (`ops.Session.fixed_dt`), in the editor, in
`zigame run`, in `step`, in a test and in a bench. Real elapsed time only decides *how many*
steps a windowed frame takes; it never changes the size of one. A stall is folded into the
accumulator up to 0.25 s and then dropped, so a breakpoint does not fast-forward the game.
Slow motion and fast-forward are the same rule with a multiplier on the *count* ("Time
controls" below), so they are deterministic too. A window host DRAWS the world between its last
two steps and feeds the count through a clock that filters the compositor's jitter
(docs/RENDERING.md → "Smooth motion"); neither changes a step, so a replay's digests are the same
with them on and off, and no headless host (a test, a bench, a replay, a capture, a screenshot)
turns either on.

**Deterministic** (the same input produces the same state, run after run, on the same build):

- the ECS and every built-in system (Spinner, animation, particles, scripts);
- **Jolt physics**, built with `enable_cross_platform_determinism` and
  `-ffp-contract=off` (no fused multiply-add), stepped at the fixed step — the same
  scene steps to the same floats on Windows, Linux and in the browser build (wasm32) —
  and so is Box2D; in both, Stop and every scene load make the simulation NEW, so the
  Play after a Stop steps exactly like the first (docs/PHYSICS.md → "A reset world is a
  fresh world");
- **`math.random` in Lua**, seeded from `project.json` `seed` (default `1`) at every state
  creation. Lua 5.4 otherwise seeds itself from the clock and a heap address, which would
  make every replay draw different numbers;
- particle emission, which draws from the same seeded Lua state or from fixed component
  fields.

**Not deterministic, by construction:**

- **wall-clock time** — nothing in the simulation reads it; `bench` and the watchdog do, and
  their numbers are the only ones that differ between two runs;
- **audio mixing** — a device runs on its own thread and is never part of a digest;
- **whether a controller felt a rumble** — that is the host's hardware. The *request* is
  deterministic (a `rumble` trace row on its frame, below); its delivery is not, and
  nothing in the game ever reads it back;
- **the renderer** — two GPUs round a colour and an edge differently, so no picture is compared
  exactly ("Pictures"; `t.expect_golden(name, tolerance)` allows 5/255 in a flat colour and a
  quarter of the contrast on an edge);
- **entity ids across different code paths** — ids are stable across save/load, but a scene
  built by a different sequence of `spawn` calls may number things differently. The state
  digest is order-independent over entities for this reason, but it *does* hash ids, so two
  worlds built by different routes agree only if the ids agree.

### The state digest

`get_state` and `t.digest()` return one 64-bit number that stands for the whole world:
every entity's id, name and parent, and every field of every registered component
but the draw-only ones.

- **Order-independent over entities and components**: the per-entity hashes are combined
  with wrapping addition, so store order — an implementation detail — never moves it.
  The scene tree's **sibling order** (`"children"` / `"roots"`) is deliberately left out
  too, because nothing the game world simulates reads it (only a screen's `column`/`row`
  stacking does, in the screen's own world), so dragging a row in the tree must not break a
  replay; a scene compare reports the reorder instead (docs/HISTORY.md → "Compare").
- **Fields, never bytes.** Values are read through the component's `FieldDescriptor`s, so
  the padding between an `f32` and a 16-byte `math.Vec` (which is `undefined` in a struct
  literal, i.e. stack garbage) never reaches the hash. A byte-wise digest reports "changed"
  on two identical worlds.
- **A draw-only field is not state.** One marked `.presentation = true` changes the picture
  and nothing the simulation reads (a crowd's followers, how much of the wind a rule of
  `TerrainScatter` sways with), so the digest leaves it out, in a component and in the rows of
  its tables alike; a table with no other field is left out whole. Where the simulation
  reads how many rows a table has, one of its fields has to stay state.
  `src/surface/surface_tests.zig` fails when a row field 1.0.0 had, whose digests counted it,
  is marked so.
- **A field newer than a release is state only once it is used.** A field or row table added
  to a component a release already had names that release's successor in its descriptor
  (`.since = "1.1.0"`), and the digest leaves it out while it holds its default or has no
  rows. So a `.replay` recorded by an older zigame still verifies. `src/surface/surface_tests.zig`
  fails on such a field that is not marked.
- **Floats are canonicalised**: `-0.0` hashes as `0.0`, and every NaN as one pattern. A
  digest difference therefore always means a real state difference. (A NaN where a number
  belongs is reported by the guard below, not by a silent mismatch.)
- **A crowd's rows are in it** (docs/SCALE.md): every `Crowd`'s units — positions, velocities,
  health, ids, the free slots — folded into the world digest, order-independent over crowds
  and exact over every row in order. A scene with no crowd digests exactly as it did before
  version, so every recorded `.replay` still matches.

Two headless runs of the platformer template driven by the same replay produce **identical
digests on every one of 600 frames** — that is the determinism gate, and
`zigame run <dir> --replay <file> --digest` is how it is checked.

## Replays — the bug-report format

A `.replay` file is **JSON Lines**: a header, then one row per recorded thing.

```jsonl
{"zigame_replay":1,"project":"Platformer","project_hash":"6f1c…","scene":"scenes/main.json","seed":1,"step":0.016666668,"engine":"1.0.0"}
{"frame":0,"kind":"action","name":"right","phase":"hold"}
{"frame":30,"kind":"action","name":"jump","phase":"press","frames":1}
{"frame":120,"digest":"9a3c1f0e77b21d04"}
```

Plain text on purpose: a user attaches it to a chat message, an agent reads it with its file
reader, `git diff` shows what changed, and a hand-written one (blank lines and `//` comments
are allowed) is a perfectly good regression test.

| Field | Meaning |
| --- | --- |
| `zigame_replay` | the format's number: an older one is read, a newer one is refused in words (docs/PROJECT_FORMAT.md → "Every file's number"). 2 has `actions`; a recording without them is still written as 1 |
| `engine` | the zigame that recorded it, which also plays it when it can ("Who plays a recording" below) |
| `actions` | `true` in a recording of a person's play: it has the game's actions beside the keys behind them (`action_state` and `action_axis` rows), and those are what the replay runs on. What is bound to what today has no say in it, so changing the map, or a player changing their own controls, leaves every recording as good as it was |
| `project_hash` | hash of `project.json` + the scene when it was recorded. A mismatch is a **warning**, never a refusal — a replay of an older build is still the best evidence there is |
| `seed` | the project seed the run used |
| `step` | the fixed simulation step, in seconds |
| `viewport` | physical `[width,height]` in the header and on resize rows; omitted in older files means 1280×720 |
| `edges` | `[left,top,right,bottom]`, how many of those pixels the machine said are covered (a phone's notch and home bar, docs/UI.md → "Every window"), in the header and on a row when it changes; omitted means none |
| `language` | the tag of the language the screens spoke, in the header, since a longer line moves what is pressed; omitted means the game's own |
| `screens` | header list of screens shown before frame 0, in stack order; omitted means none |
| `windows` | header list of where the player had put the game's windows (as in `progress.json`, docs/PROJECT_FORMAT.md → "The player's progress"), so that a press in one is where it was; played again, the recording keeps its own and the player's file is not touched. Omitted means where the screens' files have them |
| `player_settings` | what the players had changed for themselves when it began (docs/CONTROLS.md): a script may read an option. The replay plays with these, whatever the settings of whoever runs it; omitted means nothing |
| `kind` | `key`, `action`, `mouse_move`, `mouse_button`, `gamepad_axis`, `gamepad_button`; `action_state`, an action itself down (`hold`) or up (`release`) whatever its keys do, and `action_axis`, an axis action's `value`; `text`, letters typed or pasted into the text field that is typed in (`name` is the text, 31 bytes a row at most: a long one is several); and `controller`, one that came, changed hands or left (`value` its number, `name`, `player`, `phase` `hold` or `release`; `value` 0 named `Keyboard` is the seat the keyboard took, named by a prefix such as `p2_` the seat that hand of a split keyboard took), so a replay needs none attached; and `join`, the join screen (`phase` `hold` up, with `value` its minimum, `release` down; `name` `people` says people held the controllers in that run, so a game that becomes two players goes to it on the same step; a play test's `press` is device `value` pressing `name`) |
| `value` | an axis value: usually −1 … 1 for a controller, physical pixels for `MouseX`/`MouseY` |
| `phase` | `press` (down for `frames` frames), `hold` (until released), `release` |
| `player` | which player slot the input is for, 1 … 16 (docs/NETWORKING.md → "Players"); written only when it is not 1, so a one-player recording is the file it always was, and a file from before players existed reads as player 1. A slot the engine does not have is `Malformed` |
| `digest` | a checkpoint the replay run compares against |

```bash
zigame run <dir> --record bug.replay             # play; every key you press is recorded
zigame run <dir> --replay bug.replay --digest    # re-run it headless, digest per frame
zigame run <dir> --replay bug.replay --until 600 # stop at frame 600
zigame run <dir> --replay bug.replay --watch     # play it in the game window, in real time
zigame capture <dir> --replay bug.replay --out bug.mp4   # a video of it, with sound (docs/RENDERING.md → "Capture")
```

**Both hosts record input the same way.** `zigame run --record` and the editor's Record
button write their input through one function, `Replay.recordHostInput` (a row per change —
a key down or up, an axis moving or going back to zero; an unchanged input costs none),
the screens shown before frame 0 into the header's `screens`, and the physical
viewport into the header and a resize row whenever it changes (`recordViewport`, and
`recordEdges` for what a machine covers of it). ⚠ A change
to host input keeps all of them: a recorded click only lands on its button if the replay has the
screens and the physical size it was clicked on. A keyboard-only replay does not verify a
screen's hit testing.

**`--watch` plays a recording in the window**, in real time and in THIS session: the
recording's scene and screens, each frame's rows injected exactly as the `replay` op injects
them (`standalone.startWatching` / `injectRecorded`, stepping with the op's own `step`), the
keyboard ignored, and the window closed after the last frame with the final digest — the
number `--replay` alone prints for the same file (`standalone_tests.zig` holds the two equal).
It is what a person sees of a bug report, and how a change to frame pacing is measured on a
real playthrough with nobody at the keyboard (its pacing line, "The pacing line" below).

**Every way to play a recording shows the same game**: `--replay`, `--watch`, `zigame capture
--replay`, the videos and the editor's **Watch** all begin it with `player_ops.playAsRecorded`,
which takes the number of players, the actions and the player settings from the header. The
controllers are the ones the rows name: what is plugged in where it is watched has no say in
it, and the editor's Watch gives them back at Stop as they were. In a window the colours, the
shaking, the flashing, the subtitles, the voice and the rumble are as whoever watches set them
(`player_ops.onlooker`): nothing in the game's world goes by them.

**Paths are project-relative.** `--record out.replay` and `--replay in.replay` resolve
against the **project directory**, not the shell's working directory, exactly like a scene
path — so `zigame run some/project --replay bug.replay` reads
`some/project/bug.replay` wherever you ran it from. An absolute path is taken as given.

A replay run is always headless and always ends: its job is to be **compared**. It never
creates a GPU adapter — a machine with no graphics at all replays a session fine; only a
screenshot or a pixel assertion needs one. Every
`digest` row in the file is checked, and the run reports the **first** frame that disagrees
— the first useful fact about any non-deterministic bug — and exits 1.

**How the agent attaches one:** put the `.replay` next to the project (or anywhere under
it), say which frame the bug happens on, and paste the two lines `--digest` printed around
it. That is enough for anyone to reproduce it in one command.

### Who plays a recording

A recording is input and the digests it led to, and another version of zigame may lead somewhere
else with the same input. So the version its header names plays it (`src/ops/replay_engine.zig`):

| The recording is from | Who plays it, and what is said |
| --- | --- |
| this version, or it names none | this one, without a word |
| another version that is on this computer | that one, in a copy of the project that is deleted after: `recorded on zigame 1.0.0, which played it, in a copy of the project` |
| another version that is not here | this one: `recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: …`, with the command that gets the other (`zigame engine fetch 1.0.0`). When every digest matched, it says that instead |
| a newer version whose recordings this one can't read | that version when it is here; else it is refused, with the version's name |

- The line is a `note:` of `zigame run --replay`, and `note` in the tool's answer, with
  `recorded_on` and `played_on`. `zigame replay <dir> ls` names the version of each that is not
  this one's.
- `--this-engine` (the tool's `this_engine`) plays it on this version.
- A development build plays every recording itself, and so does a project with native code, whose
  library was built for this version: a replay starts no build.
- A project with a link to a folder in it plays its recordings here too: a copy would be without that
  folder, and the game would come out differently for it. The answer names the link. A link to a file is
  copied as that file.
- In the editor another version plays a recording off the frame (`ops/replay_background.zig`), for
  you and for the agent: the window and a game that plays go on. The button at the end of the
  recording's card stops it until it is done, a typed `/replay` shows that card too, and one plays at
  a time. A recording of this version's own still holds the window while it plays.
- The other version's program ends with zigame, also when that crashes or is killed
  (`util/tied_child.zig`).
- `--watch` shows it in that version's own window, on a copy too.
- **Watch** in the editor and a video or pictures of it (`zigame capture --replay`) play it on this
  version, whoever recorded it. The recording's card, the line over the picture and the command each say
  so when that was another one, and the command says how to see it on that one.
- A copy that stays because the program was stopped (Ctrl+C) is deleted by a later recording, once it is
  a day old.

### The `replay` op runs in a SECOND session

`zigame run --replay`, the `replay` MCP tool and the editor's Replay button are all one
`ops` function, and it **opens a second `Session` on the same project** to do the run. The
world you are looking at is not touched by it: not one component, not the play state, not
the frame counter, not even the accumulating frame timings. That is deliberate and it is
the whole reason an agent can be told *reproduce before you fix* — finding out what the bug
does must not cost you the state you were in, mid-play, with something half-tuned. Nor a saved
game: the replay finds the project's `saves/`, and what the game saves meanwhile goes to a copy
of it that is deleted after, so the same recording plays the same twice.

The answer is a handful of numbers rather than a stream: how many frames ran, the final
digest, and — the useful one — the **first** frame whose digest disagreed with the
recording, with both numbers side by side. `--digest` additionally asks for every frame's
digest, which is what the CI determinism gate diffs; a tool call never does, because six
hundred numbers are for a `diff`, not for a reader.

Two things it reports and does not refuse over: a recording made against different
`project.json`/scene bytes (a warning — a replay of an older build is still the best
evidence there is), and rows the injector no longer understands (counted, and each one
named in the log). The event trace goes wherever this host's trace goes, whichever version
played the recording, so `zigame run --replay` still fills `.zigame/events.jsonl` with what the
*replay* did.

### What is on disk

```bash
zigame snapshot <dir> ls    # every snapshots/*.json: frame, digest, scene, when
zigame replay <dir> ls      # every replays/*.replay: frames, seed, scene, when
```

Both read **headers only** — a snapshot's world and a replay's rows are never parsed, so
listing twenty snapshots does not build twenty entity trees, and one damaged row cannot
hide a recording. A file that cannot be read at all is **listed with the reason** instead
of being dropped or turned into an error: the point of a list is to see what is there, and
the broken one is what you most want to know about. `list_snapshots` and `list_replays` are
the same answers as tools. (`ls` is a reserved word in those two commands, so a snapshot
cannot be called `ls` — the same trade `scene <dir> ls` makes.)

## Play tests — `tests/*.lua`

A play test is a Lua file under `tests/`. Every template ships one.

```lua
test("the player collects a coin", function(t)
  t.load("scenes/main.json")
  t.press("right", 0.5)          -- press the action for half a second AND step through it
  t.press("jump")
  t.step(120)
  t.expect_near(t.entity("Player").x, 4.2, 0.5, "half a second of running")
  t.expect_event("collision_begin", 60)
end)
```

Each case starts from a **reset world** — the scene reloaded (or the snapshot last loaded),
frame 0, an empty event trace, nothing held down — so no case can inherit another's state.
Each **file** starts from the scene that was open when the run began, whatever the file before
it loaded.
And the run as a whole **puts back the world it found**: the tests play in the live session
and load scenes of their own, so when they finish the session gets back its unsaved edits, the
scenes it had loaded, the open scene's name, the play-mode changes waiting for Keep and an
unarmed next Play (a game that was running is stopped first). `run_tests` is on the agent's
allowlist, and a run used to leave the
last test's scene as the world the turn's checkpoint saved.

**A test file is sandboxed like a game script.** `zigame check`, `zigame test`, the
`run_tests` tool and `/test` all run a project's `tests/*.lua`, and a project is something
people clone — so a test gets the game scripts' libraries (`string`, `table`, `math`,
`coroutine`, `utf8` and the base functions) and **no** `io`, `os`, `package`, `require`,
`debug`, `load`, `loadfile`, `dofile` or `collectgarbage`. Its Lua state holds at most 256 MB
(`Options.memory_limit_bytes`; past it the case fails with "not enough memory"), and Lua code
that runs past the case's watchdog (60 s; the file's top level gets its own) is **stopped**
with "(watchdog)" rather than left to hang the process. Until 2026-09-26 the runner opened
every standard library: a test file could write any file or run any command the moment
`zigame check` read it. Numbers too large for a frame count clamp
(`t.step(1e300)` is `t.step(4294967295)`), never a crash.

### The DSL

| Call | What it does |
| --- | --- |
| `test(name, fn)` | register a case; `fn` receives the `t` table |
| `t.load(scene)` | load a project-relative scene and start playing |
| `t.snapshot(name)` / `t.load_snapshot(name)` | write / restore `snapshots/<name>.json` |
| `t.press(action, seconds)` | press an input action, as its key or button does, for a duration **and step through it** (default one frame) |
| `t.hold(action)` / `t.release(action)` | hold until released / release now (no stepping) |
| `t.key(name, seconds)` | the raw-key layer: an SDL key name (`"Space"`, `"Left Shift"`), or a pad's button (`"south"`, `"dpdown"`) |
| `t.mouse(x, y [, button])` | move the pointer, or click at that pixel |
| `t.gamepad(axis, value)` | hold a named analogue axis at a value |
| `t.player(n)` | the same `press`, `hold`, `release`, `key`, `mouse` and `gamepad`, bound to player slot `n` (1 … 16): `t.player(2).press("right", 0.5)` drives the second player (docs/NETWORKING.md → "Players") |
| `t.plug_in(name)` / `t.unplug(number)` | a controller is plugged in, or pulled out: the game seats it as it would a real one, numbered from 1 in the order they came (docs/PROJECT_FORMAT.md → "Gamepads"). What is held on it is `t.player(n)`'s |
| `t.join_screen([minimum])` / `t.join_press(device[, button])` | a play test is dealt its seats; these put the join screen up (every seat empty; `minimum` seats before Start plays, else the project's) and press on it as a person would: `device` 0 is the keyboard, else a controller's number; left out, `button` takes the next free seat (A, Space; on a keyboard split into hands, the next hand's join key), `start` or `Return` plays, `east` or `Escape` gives the seat back, or with nobody seated leaves (`join_cancelled`); `t.join_press(0, "J")` is the hand that owns J (docs/PROJECT_FORMAT.md → "The join screen"). `t.screen("join")` says whether it is up; in a game for one, `t.join_screen` fails saying so. With no screen up, in a game people join as it runs (`"drop_in": true`), `t.join_press(device)` is that device's press: the first one is player 1's, each other takes a place |
| `t.step(frames)` / `t.wait(seconds)` | advance the simulation: steps of 1/60 s, never scaled by slow motion. What is left of a time line the test skipped is played at once between two of them (docs/STORY.md → "Skipping"). A level that takes the place of the one before begins its run with the next step, inside one `t.step(n)` too; in 1.0.0 it began with the next `t.step`, which set `zigame.time.elapsed()` back to 0 once more. Behind a screen that pauses the world the world stays frozen, the scripts that `runs_while_paused` run and every listener hears its events (docs/SCRIPTING.md → "While the world is paused") |
| `t.entity(name)` | `{ id, name, x, y, z }`, or nil |
| `t.component(entity, component)` | the component's fields as a JSON string |
| `t.var(name)` | a game variable (the scene's `Variables` component): its number, its words, or 1 and 0 for a flag |
| `t.events{ kind =, since =, max = }` | an array of `{ frame, kind, entity, name, detail }` |
| `t.rumbles{ since = }` | every `rumble` row as numbers: `{ frame, low, high, seconds, player, pad, from, muted, entity, name, pattern, strength, left, right }` (below, "Rumble") |
| `t.expect(cond, message)` | fail with `message` when false |
| `t.expect_near(actual, expected, eps, message)` | fail with **both numbers** in the message |
| `t.expect_event(kind [, within_frames])` | fail unless such an event happened; returns its frame |
| `t.screenshot(name)` | render to `.zigame/test-out/<name>.png` |
| `t.expect_pixels(rect, ranges)` | `{x=,y=,w=,h=}` and `{luma_min=, luma_max=, red_min=, …}`, 0…1 |
| `t.expect_golden(name [, tolerance])` | compare with `tests/golden/<name>.png` |
| `t.expect_frame_ms(max)` | fail when any stepped frame took longer; **returns the measured worst frame**, and only asserts where the clock can be trusted (below) |
| `t.digest()` | the state digest as 16 hex characters |
| `t.frame()` | the current simulation frame |
| `t.log(text)` | one line into the engine log |

### A whole game: the title, the levels, the progress

`t.load` opens a scene to work on, the way the editor does — no title comes up. A test of a
finished game's loop starts it the way the game does and reads where the game is:

| Call | What it does |
| --- | --- |
| `t.start_game()` | what `zigame run` does at launch: the start screens come up, the player's options apply |
| `t.screen(name)` | nil when that screen is not up, else `{ focus = "<widget name>" }` |
| `t.level()` | `{ number, name, time, finished }` of the level being played, or nil |
| `t.progress()` | the `get_progress` document as a table: `levels` (each `{ number, name, scene, unlocked, completed, best_time, best_score }`), `current`, `level_time`, `volume` (bus → share), `fullscreen`, `render_scale` and `frame_rate` (nil until the player chooses one) |

```lua
test("the flag completes the level and opens the next", function(t)
  t.load("scenes/main.json")
  t.start_game()
  t.step(1)
  t.press("ui_accept")               -- Play: the focus starts on it
  t.step(2)
  t.press("right", 2.6)              -- run to the flag
  t.step(10)
  t.expect(t.level().finished, "the flag completes the level")
  t.expect(t.progress().levels[2].unlocked, "level 2 is open")
  t.expect_event("level")            -- a `level` trace row: start, complete, leave
end)
```

### Screens by name

A test of a screen says what a person would do there: open the bag, drag the sword to the main
hand, see that it is equipped.

```lua
test("the sword goes into the main hand", function(t)
  t.load("scenes/main.json")
  t.press("bag")                     -- the game's own action opens its window
  t.step(2)
  t.expect(t.drag("Sword", { "Worn", row = "Main hand" }), "the main hand takes a sword")
  t.expect(t.widget{ "Worn", row = "Main hand" }.item.name == "Sword", "it is equipped")
end)
```

| Call | What it does |
| --- | --- |
| `t.widget(what)` | reads it and changes nothing: nil when it is not up, else `{ name, screen, kind, text, x, y, w, h, focused, enabled, selected, seen }`; also `value` of what holds one, `fill` of a bar, `model` (whom a `ModelView` shows, its turn being its `value`), `rows`, `shown`, `first`, `last` and `chosen` of a list, and in a list `row` and `item` (the row's values) |
| `t.click(what)` | the pointer goes there and presses. `button = "right"` (or `"middle"`) and `times = 2` stand in the same table |
| `t.drag(from, to)` | presses, goes over and lets go. Of a thing that is carried it returns whether the slot took it, and it fails when something else lies over the slot; a window, a slider's knob and a 3D model that is `turnable` are dragged the same way |
| `t.hover(what [, seconds])` | the pointer rests there, for a tooltip |
| `t.type(text)` | types into the field that has the caret: click on it first |
| `t.scroll(what [, notches])` | the wheel over it, more than 0 being down; without a number, only until it is in sight |
| `t.pad_to(what)` | brings the focus there with the d-pad alone, and returns how many presses that took. `t.key("south")` then presses it |

**What** is a widget's name or, when nothing has that name, exactly what one says. A table says more:

| `what` | |
| --- | --- |
| `{ "Worn", row = 2 }`, `{ "Take", row = "Lantern" }` | in a list, the row by its place among those shown or by anything it says. With the list's own name it is the row itself |
| `{ "Buffs", row = "Tovik" }` | a list that stands in a list's row (docs/UI.md → "A list in a row"), or something in it: the row is always the outer one's, and `shown` says how many are in the list there |
| `{ "Close", screen = "bag" }` | on that screen. Otherwise the front-most that has it |
| `{ "BagBox", part = "title" }` | a piece of a player's window: `title`, `lock`, `close` or `corner` |
| `{ "Volume", along = 0.5 }` | so far along a slider |
| `{ x = 400, y = 300 }` | a place in the window, in pixels |

The hands are a person's (a pointer that goes there, a button, the wheel, a d-pad), so the game hears
what it hears from a player and a test goes the same way every time. What is out of sight is scrolled
to, a row a thousand lines down too. `seen` is what a player sees: false for what is past the edge of the
window, scrolled out of its list, or under something that hides most of it. **What a player could not press
is not pressed**, with neither button, nor pointed at: the test fails and says what is in the way (`"Buy" is behind the screen pause`, `there are 5 of "Take" on shop, in the
rows 1, 2, 3, 4, 5 of Goods: say which with row = 1`), and for a name nobody has, which screens are up
and what can be pressed on them. The code is `src/harness/screen_tests.zig` (what a test may ask) and
`src/ops/named_hands.zig` (the hands).

**A play test plays from no progress, and keeps none.** `run_tests` (and `zigame test`, and
`zigame check`'s run of them) hands the session a scratch copy of the player's progress that
starts empty at every case and is never written: a test that wins a level never unlocks it for
the person running the tests, and a person's progress never makes a test pass or fail. A replay
plays from no progress the same way — so a recording made with progress (Continue started level
2) diverges where Continue or a lock depends on it.

**Actions**, not keys, are the layer a test should speak in — the project's own
(`project.json` → `input`, docs/PROJECT_FORMAT.md), which by default are `left`, `right`,
`up`, `down`, `jump`, `fire`, `interact`, `pause` and the axes `Horizontal`, `Vertical`,
`LookX`, `LookY`. A name the project's map does not know is taken as a raw key, so
`t.hold("jump")` and `t.hold("Space")` both work — and a test written in actions keeps
passing when a person rebinds them.

**A controller is the harness.** `t.gamepad("leftx", 1)` holds a stick over,
`t.gamepad("leftx", 0)` lets it go, and a gamepad **button** is a name like any other, so
`t.hold("south")` presses A and `t.hold("dpright")` the d-pad. That is the whole of testing
a game with a controller: the project's map turns those raw names into the same actions the
keyboard presses, so one assertion covers both. The same two kinds are what `inject_input`
takes (`gamepad_axis` with a `value`, `gamepad_button` with a name) and what a `.replay`
records — `zigame run --record` writes an axis row when a stick MOVES, not once per frame,
so a recording of a controller is as small as one of a keyboard.

**Golden images.** The first `zigame test` of a `t.expect_golden` with no golden **writes** it and
passes (`zigame check` writes none, and skips that test); later runs compare, with the comparison
every picture here shares ("Pictures"): the tolerance is for a flat colour, an edge may be off by a
quarter of its contrast more, and a tolerance of 0 asks for every byte. `--update-golden` rewrites
them all. What the run actually saw is written to `.zigame/test-out/<name>.png` **every time**, pass or
fail — a failure report without the image is a failure report nobody can act on.

**On a machine with no GPU** (CI's Linux runner) a test that asks about a picture
(`t.expect_pixels`, `t.expect_golden`) is **skipped, never passed**: nobody looked at the picture.
Its other questions still count, so it fails when its logic is wrong. Skipped alone leaves the exit
code at 0. The last line of `zigame test` and `zigame check` says how many such tests there were, the
skipped test's own line says why, and `not_looked_at` has the number in `--json` and in `run_tests`'
answer. A question outside every test counts too: its file is then listed as skipped, by its name.
`t.screenshot` takes no picture there, but asks nothing about one, so its test can pass. Both commands
open the GPU when a test first asks for a picture, so a suite that looks at none never waits for one.

**In a project that can't be written to** `zigame check` still looks at the pictures. It keeps none of
them, and says so in its log. `zigame test` fails a `t.screenshot` there, for that is asked for the file.

### Running them

```bash
zigame test <dir> [tests-dir | tests/file.lua] [--filter X] [--scene S] [--json] [--junit report.xml] [--update-golden] [--no-new-golden] [--no-pictures] [--no-native]
```

`--scene` is the scene each file starts from (the project's start scene without it),
`--no-pictures` treats the tests as on a machine with no GPU, and opens it only when a script takes a
photo. `--no-new-golden` skips a test whose golden is not there yet, as `zigame check` does.
`--no-native` neither builds nor loads the project's native code. Exit 1 on any failure. A failure
prints the assertion, the frame it failed on, and **the last twenty events before it**:

```
  FAIL the player reaches the flag  (play.lua)
    should have reached the flag (expected 99.0000 +- 0.5000, got 4.1000)
    at frame 6
    last 20 events:
         0  scene_load
         0  play_state
         1  input
         3  script_event  Player
```

`zigame check` runs them too, and looks at the same pictures, so the one command the agent is told
to run before saying "done" notices a broken **game**, not only a broken file. A project whose tests
ask about no picture opens no GPU. Pictures take time: seventy tests that each ask about one took 16
seconds or more in one file, and 5 to 8 spread over ten, for files run side by side. `zigame check
<dir> --no-pictures` skips them.

### Files side by side

A test file has a Lua state of its own and starts where the run did (the scene open then, no
progress, nothing armed), so it does not matter which process runs it. A suite that is still
going after 0.4 s starts helpers, each a `zigame test <dir> tests/<file>.lua --json` of this
executable: one for every two cores after the first two, at most four
(`ops/test_children.zig`). The run works from the first file on, the helpers from the last one
back, and the report lists every case in the files' order as if one process had run them. A
helper that dies costs time, not results: the run plays that file itself. So a suite's time is
at best its longest **file**; split a long file to make it shorter. A short suite starts
nothing.

It stays in one process, one file after another, when the files share something: a script
that saves (`.save` in any `.lua`, as the files would share `saves/`), a snapshot one file
writes and another loads, `--update-golden`, a `t.expect_frame_ms` (a budget wants the machine
to itself), native code (one build, loaded once) and an armed snapshot.

**In the editor the agent's `run_tests` runs off the frame** (`ops/tests_background.zig`):
every file goes to a helper, the window keeps drawing, and a game being played plays on. Only a
suite that stays in one process still holds the window while it runs, and it puts the world
back as below. The same holds in a lane's worker. A helper never builds or loads native code
and never runs a project tool (`--no-native`), so a folder that is not trusted stays that way.

## Event trace

A ring of what the game did, with frame numbers. Kinds:

`input` · `collision_begin` · `collision_end` · `trigger_enter` · `trigger_exit` ·
`script_error` · `script_event` (a `zigame.emit`) · `variable_changed` · `audio_play` ·
`scene_load` · `checkpoint` · `undo` · `play_state` · `spawn` · `destroy` · `nan_guard` ·
`budget` · `test_assert` · `rumble` · `pad` (a controller's triggers and its light) · `subtitle` (a line
that came up, docs/AUDIO.md → "Subtitles") · `read_aloud` (what a player who has the menus read aloud
hears, docs/CONTROLS.md → "Read aloud") · `net_request` (the game asked to host or join: opened, failed,
asks the person or refused, docs/NETWORKING.md) · `effect` (one started: its name, and where;
docs/EFFECTS.md)

Every row carries the frame, a monotonic `seq` (so a reader can see the ring wrapped and how
many were lost), the entity **id and its name as it was at the time** (the name is copied,
because the entity may be gone by the time anyone reads the trace — that is the point of a
`destroy` row), and a `detail` object with the values that matter: the other body and the
contact normal for a collision, the script and line for an error, the clip and bus for a sound
(every one-shot from a script, the `play_sound` tool or a reaction row; `"missing": true` when
the clip is not in the project), and a `Music` track as it starts — the first, and each one a
crossfade brings in — with `"music": true`. A **cue** (docs/PROJECT_FORMAT.md → "Cues") is a
`script_event` row `{"event":"cue","cue":"hit"}` on the entity it is about, and an `audio_play`
row for its sound; a client's trace has the ones it was shown.

A variable that a script writes over and over (a clock, a speed) would push everything else out of
the ring. Its first eight changes have a row each; then its newest row grows instead, and says how
many `changes` it stands for and the last frame it changed on, `until`:
`{"name":"clock","value":12.5,"changes":293,"until":300}`. `--since` finds it by that frame. A rest of
a second and a half starts again. The file holds such a row twice, as it starts and as it ends, and
`zigame events` shows the second.

```bash
zigame events <dir> [--since N] [--kind K] [--entity N] [--max N] [--json]
```

Every run writes its trace to `.zigame/events.jsonl` (or `--trace <path>`), which is what
makes `zigame events` useful **after** the run rather than only live. It is written as each frame
ends, so a run that was stopped with Ctrl+C or that crashed left its trace too. In the editor and over
MCP the same ring is read live, through the `events` tool or the `zigame://events` resource.

```
     0  scene_load        -  {"path":"scenes/main.json","entities":22}
     0  play_state        -  {"state":"playing"}
    30  script_event      -  {"event":"player:jump"}
   215  script_event      -  {"event":"player:fell"}
```

**Not traced yet:** a sound a *script* starts (`zigame.audio.play`) — only the `play_sound`
op door is. Trigger events wait on the `Trigger` component.

### Where output files go

Every file a run or a bench writes — `run --trace`, `run --record`, `--chrome-trace` on
`run` and `bench` — and the one `events --trace` reads back follows the rule `zigame
screenshot --out` has always had (`harness/output_file.resolvePath`):

| You give | It writes |
| --- | --- |
| an **absolute** path | exactly there, anywhere on the disk |
| a **relative** path | under the **project**, whatever directory the command ran from (`bug.replay` is `<project>/bug.replay`) |
| a relative path with `..` | nothing: refused before the run starts, with the flag named — use an absolute path to write outside the project |

**The MCP door is narrower**. `screenshot`, `bench` and
`replay` are not mutating tools — they run without asking and inside a read-only (Explain)
turn — so what they touch stays in the project: a screenshot is a `.png` and a bench's
`chrome_trace` a `.json`, relative or absolute UNDER the project root, and a `replay` is read
from inside it. The absolute-anywhere row above is the command line's (`--out`,
`--chrome-trace`, `--replay`; `allow_outside_project` in the request), and a bench trace is
never written over a file that is not already a Chrome trace. Before, a
`screenshot {"path":"C:\\Users\\me\\.gitconfig"}` overwrote the file with PNG bytes without
a prompt, and a UNC path made Windows open an SMB connection that hands over the login
hash. Every picture any door renders is at most 8192 pixels on a side (`api.max_render_side`,
the GPU's texture limit: past it wgpu-native aborts the process); one `step` call advances at
most 36,000 frames (`api.max_step_frames`) and one `replay` runs to frame 216,000 at most
(`api.max_replay_frames`) — both run on the editor's owner thread, whose frame loop waits.

A relative path is the project's and not the shell's so that `zigame run p --trace t.jsonl`
and `zigame events p --trace t.jsonl` name the same file from anywhere, and so that a path
an agent passes over MCP means the same thing as one typed in a terminal. **Found on a live
drive:** `--trace C:\...\trace.jsonl` joined the project root in front of the
drive letter, Windows refused it as `BadPathName`, and the run wrote no trace at all
(`harness/output_file_tests.zig` reproduces it).

### Rumble

A controller's rumble is output nobody can see, so it is verified the one way
the rest of the harness is: **every request is a `rumble` row** — from a reaction
row, from `zigame.input.rumble`, from the `rumble` tool — on the frame it was
asked for, with the values it asked for (docs/PROJECT_FORMAT.md → "Rumble"):

```
    30  rumble            Game  {"low":0.8,"high":0.4,"seconds":0.3,"pad":null,"from":"reaction","muted":false}
    96  rumble            Hero  {"low":0.4,"high":0.35,"seconds":0.19,"pad":null,"pattern":"hit","strength":0.5,"from":"script","muted":false}
```

A pattern is one row, whatever its beats: `low` and `high` are then the most either motor
gets and `seconds` the whole of it.

A play test reads them as numbers with `t.rumbles()`:

```lua
test("getting hit shakes the pad", function(t)
  t.load("scenes/main.json")
  t.press("right", 1)
  local hit = t.expect_event("script_event")        -- the frame the hit landed
  local rows = t.rumbles{ since = hit }
  t.expect(#rows == 1, "one rumble per hit")
  t.expect_near(rows[1].low, 0.8, 0.001, "heavy motor")
  t.expect(rows[1].frame == hit, "on the frame of the hit")
end)
```

A trigger that starts to push back and a light that is asked for are **`pad`** rows, in the
same way (docs/PROJECT_FORMAT.md → "Triggers", "The light"): `t.events{ kind = "pad" }`, or

```
    12  pad                     {"player":1,"left":"none","right":"weapon"}
    30  pad               Hero  {"player":1,"light":"#ff3300","seconds":0.3,"from":"reaction"}
```

**It is not in any digest and never feeds back.** A rumble changes no component,
a script's call returns nothing, and the row is the same whether a pad took it or
not — so a `.replay` of a game that rumbles is digest-identical on a desk with a
controller, without one, and with `input.haptics` off (`ops/rumble_tests.zig`
proves all three against one recording). A play test's rumbles stay in its
trace: `run_tests` and `bench` never forward them to the person's pad.

## Live control — the agent's loop

```
play_look                                                        many moments, one call
inject_input  →  step  →  events / get_state / probe_pixels  →  screenshot
```

**Injected input takes effect on the next stepped frame, never when it is injected.** That
one rule is what makes the loop compose: the press lands on the first of the stepped frames,
the game reacts inside them, and the trace shows both. It is also what makes a recorded
session reproducible.

| Tool | Answers |
| --- | --- |
| `inject_input` | press/hold/release an action, a key, a mouse button or a gamepad axis for N frames, or type a text (kind `text`, docs/UI.md → "Typing"), for player 1 or another `player` slot |
| `controllers` | this machine's controllers and the player each drives; with `controller` and `player`, gives one to another player |
| `rumble` | shake the live host's controller (a `player`'s, or one `pad`); answers how many took it, and writes a `rumble` row either way |
| `crowd_stats`, `crowd_spawn`, `crowd_query`, `crowd_damage` | a `Crowd`'s units (docs/SCALE.md): how many and how much a step costs; units into it; the ones in a radius; hurt or kill in a radius — each death a `crowd_death` row with the unit's id and where it fell |
| `step` | advance N fixed frames |
| `get_state` | the digest, the frame, the play state, the entity count, optionally the entities |
| `eval` | one Lua expression against the live world, read-only: `Enemy.Transform.position.y`, `vars.coins` (docs/SCRIPTING.md → "The console") |
| `run_lua` | a Lua chunk that CHANGES the world, with the scripts' API and budget: its value plus every entity it touched; one that fails changes nothing; `running_only` keeps a test's set-up out of the scene Stop restores (docs/SCRIPTING.md → "The agent's Lua") |
| `events` | what happened, filtered |
| `probe_pixels` | mean/min/max luma and per-channel means over a rectangle of a rendered frame |
| `run_tests` | the play tests, with the failing assertion and its event tail |
| `bench` | frame time by system; with `chrome_trace`, every frame as a timeline; `baseline` compares with (or writes) a baseline file that names its machine, `runs` keeps each timing's best |
| `snapshot` / `load_snapshot` | save / restore the live world |
| `list_snapshots` / `list_replays` | what is in `snapshots/` and `replays/`, headers only |
| `replay` | re-run a `.replay` in a second session and report where it diverged |
| `get_timings` | the frame times this session has already accumulated, measuring nothing |
| `screenshot` with `debug` | the picture with debug-draw layers over it — colliders, triggers, probes, frustum, lights, audio, waypoints, contacts |
| `get_debug_draw` / `set_debug_draw` | which layers the person's preview draws; turn some on for them to see |
| `get_perf` | what the editor's perf overlay shows — the budget, the last second of frames, every system, the counts — and every budget warning with the entity it names |
| `set_time_controls` | slow motion / fast-forward (`scale`) and `pause_on_error` for the live game ("Time controls" below) |
| `play_from_here` | play with the game camera starting at the editor's view, a saved view, or `position` + `look_at` |
| `restart_from_checkpoint` | Stop, load the open scene as the last checkpoint committed it, Play — nothing written |
| `net_simulate` | N sessions of the project in this process through a simulated network (latency, jitter, loss, duplication, reordering, one seed), in lockstep or rollback, with random inputs per player: in sync or the first desync tick, rollbacks, bytes — how netcode is verified with no second machine (docs/NETWORKING.md → "Verifying netcode") |
| `net_status` | the live match this editor hosts or joined (`zigame net host` / `join`): players, round trips, the tick, rollbacks or stalls, a desync tick |

### Play and look in one call

`play_look` (`ops/play_look_ops.zig`; `zigame play-look`, `/play_look`) plays a list of **moments**
and brings back what each looked like and what happened in it:

```json
{"moments": [
  {"name": "the start", "frames": 30},
  {"name": "running", "input": "up:hold", "frames": 90, "perf": true},
  {"name": "landed", "input": "jump", "until": "landed", "look": ["game", "editor"], "read": ["Hero.Transform.position"]}
]}
```

| A moment's key | What it does |
| --- | --- |
| `input` | words, or `inject_input`'s own objects: `jump` (a press of one frame), `jump:20` (twenty), `up:hold`, `up:release`, `key:F9`, `gamepad_button:south` |
| `frames` | fixed frames to step; 1 when absent, 0 looks at once |
| `until` | stop on the frame this happens: an event a script emits, a variable that changes (whoever writes it), a fight's `hit` or `ko`, or an event kind (`trigger_enter`, `collision_begin`). `frames` is then the longest wait, 600 when absent. Not happening is an answer, not a failure |
| `look` | the cameras to picture at its end: `game` (the default), `editor`, a saved view; `[]` for none |
| `read` | `Entity.Component.field`, `Entity.Component` or `vars.name`, as they stand at its end |
| `perf` | the time a frame of the moment took (the mean and the worst) and the entities; with a renderer, the draw calls and triangles of the moment's last frame, drawn once more from the game camera at the pictures' size |
| `name` | what its line and its picture are called |

**The whole run.** `from` is `start` (Stop, then Play, paused at frame 0) or `here` (the running
game as it is). `end` leaves the game `stopped`, `paused` or `playing`; when absent, it is stopped
after `start` and as it was found after `here`. Stop empties the trace, so `"end": "paused"` is how
`events` still has every row. `width` x `height` is each picture's size, 640x360 when absent: a
quarter of a 1280x720 picture's pixels, so about a third of its cost to a model. `sheet: true` puts
every picture on one labelled sheet. At most 24 moments, 16 pictures and `step`'s own most frames.
The pictures of a sheet are all in memory until the last one is taken, 512 MB of them at most:
sixteen of 3840x2160 fit, and a call that wants more is told the size that does.

**The answer** is a line for each moment (its frame, what happened with counts, then fields, times,
warnings and errors), and after it each picture under a caption. The command line prints the
pictures' files; `--json` prints everything. An event counts once, in the moment it was sent in,
however many rows `events` has for it.

```
zigame play-look . "30 name=start" "90 up:hold perf" "jump until=landed look=game,editor read=Hero.Transform.position" --sheet
```

**It is the same game as the calls one by one.** The op runs Play, Pause, `inject_input`, `step`
and `screenshot` themselves, so the same moments end on the same state digest, and a picture is the
one `screenshot` takes on that frame. One thing is better: in a live editor a few
frames pass between a `play` and the `pause` after it, a different number each time, and here none do.

**When a moment fails** (an input nobody knows, a picture that cannot be written, pause on error)
the run ends there: the first line says which moment and why, the moments before it are answered in
full, and the game is left as `end` says. A request that cannot run at all (a camera that is not
there, too many pictures) is refused before the game is touched.

Tests: `ops/play_look_ops_tests.zig` (the digests, `until`, the ends, the failures),
`gpu/play_look_render_tests.zig` (the pictures), `mcp/play_look_tool_tests.zig`,
`ops/play_look_report_tests.zig`.

### Frame numbering, and what Stop resets

**Play** snapshots the world to scene JSON in memory and **Stop** restores it; **Pause**
freezes `tick`; `step n` ticks n fixed 1/60 s frames (from Stop it takes Play's snapshot first
and leaves the game paused).

**Frame 0 is the moment Play started.** `Session.frame` counts stepped frames since the
last Stop or scene load, every event carries it, `get_state` returns it, and a `.replay`
row is indexed by it — so all four only mean the same thing if they agree on where zero is.

**Stop resets the harness**: the frame counter to 0, the event ring to empty, everything
held down to released, and the frame timings to nothing. A fresh Play therefore starts at
frame 0 *everywhere* — for the recorder, for injected input and for a replay of what was
recorded. Without that rule an editor recording numbered from the Record press and an agent
injecting at an absolute frame disagree by exactly the length of the previous session, and
the replay lands its input somewhere the bug is not.

**Stop also makes the physics world new** — a new Jolt `PhysicsSystem` or Box2D world,
not the old one emptied — because the `replay` op checks a recording in a second
Session whose world IS new, and an emptied one numbers the rebuilt bodies differently:
until 2026-09-26 a recording of any Play after the first parted from its replay at the
first frame two bodies touched (frame 9 in `src/ops/physics_reset_tests.zig`, both
engines). docs/PHYSICS.md → "A reset world is a fresh world".

One thing deliberately survives: the event ring's monotonic **`seq`**. It is how a reader
tells that events were dropped when the ring wrapped, so it belongs to the session, not to
the epoch, and it never goes backwards.

**A level loaded under the running game is not a new epoch** (docs/PROJECT_FORMAT.md
→ "Several scenes at once"). An `additive` load, an `unload` and a `swap` door change the
world in place: the frame count goes on, nothing is released, the trace keeps its rows (plus
one `scene_load` row with `"mode"`), and a replay that walks through the door keeps its
input on the frames it was recorded on. The level's entities get their live ids from a
deterministic rule — above every id the world has handed out, in file order — so the second
session a `replay` runs in gives them the same ids and the digest agrees frame for frame
(`src/ops/scene_ops_tests.zig`: a replay across a door, reproduced). A replay starts from
its header's scene loaded the way a game loads it, `SubScenes` included; a scene a person
added by hand in the editor before pressing Record is not in the header, so record from a
composition the start scene declares. Only a `replace` load starts a new epoch, as above.

**The recorder seam** is `Session.setRecorder(&replay)`. Point the session at a recording
and every injection — the person's keys arriving through `inject_input`, and the agent's —
is written to it with the session's own absolute frame number. `zigame run --record` sets
it. The caller owns the `Replay` and must clear the seam (`setRecorder(null)`) before
freeing it.

The editor's own recorder (`src/editor/recorder.zig`) writes rows at `session.frame -
start_frame`, because it could be started in the middle of a live session. Pressing Record
does a real Stop-then-Play first, and **Stop now zeroes `Session.frame`**, so `start_frame`
is 0 and the two numbering schemes are the same numbers. That is what makes it safe for the
editor to hand its `Replay` to `setRecorder` as well: both writers then agree, and input the
agent injected mid-recording lands on the frame it really happened on instead of being lost.

`probe_pixels` exists because a screenshot proves "something rendered" and nothing more.
"The top third has mean luma 0.25 and a maximum of 0.85" is a fact; a near-black frame with
the gamma turned up is not. Ask for the numbers first and look at the picture second.

### Who draws a screenshot

A `screenshot` (and `probe_pixels`, and a `bench` that renders) needs a `Renderer`, handed
to the session with `Session.setRenderer`: the editor gives it its live preview renderer,
`zigame screenshot` and `zigame mcp` a headless one (`gpu/headless.SessionRenderer`). A
Session without one answers `error.NotSupported`. The file is a PNG written by
`image/png.zig`, at `.zigame/screenshots/<UTC>.png` unless a path is given. While the game plays or
is paused, the tool's answer also has `"frame"`, the frame the picture shows; the chat puts it under
the picture.

### Seeing a collider in a screenshot

A screenshot proves something rendered; the physics is not in it. **`debug`** puts
the simulation over the picture (docs/PHYSICS.md →
"Seeing it: the debug draw"):

```bash
zigame screenshot . --debug colliders,triggers      # all, none, or any of the layers
```

```json
{"name": "screenshot", "arguments": {"debug": "colliders,contacts"}}
```

A screenshot that names no `debug` draws what the person has on in the editor
(`get_debug_draw`), so the agent's picture is the person's; a fresh CLI session has
nothing on, so a plain `zigame screenshot` is the same picture it always was — asserted
byte for byte. `probe_pixels`, goldens and `bench` never draw debug lines: they measure
the game. The tool's answer names the layers its picture carries (`"debug":
"colliders,contacts"`).

The loop for "the enemy sometimes falls through the floor": get the LIVE session to
the frame before the fall — `load_snapshot` one taken there, or `play`, `inject_input`
and `step` to it (the `replay` op cannot: it runs in a second session and leaves the
live world alone) — take a screenshot with `debug: "colliders,contacts"`, and read the
floor: no lines, grey dashes, the wrong colour, lines beside the mesh or a sliver each
name a cause. Then fix it and let a `tests/*.lua` play test guard it. The shapes are asserted as data in
`debug_draw/builder_tests.zig` and as pixels through this door in
`gpu/debug_draw_render_tests.zig`.

## Time controls

Slow motion, fast-forward, a step, a pause on the frame something broke, a Play that starts
where you are looking, and a restart from the last checkpoint — the loop that turns "it
feels wrong" into a frame number. Three ops (`src/ops/time_controls.zig` is the pure half,
`Session` the rest), three MCP tools, and the editor's Step and
Speed chips, time menu and chords;
`ops/time_controls_ops_tests.zig` proves every sentence below and
`editor/time_controls_tests.zig` the editor's half.

**A speed is a number of steps, never a step size.** `set_time_controls {scale}` is
simulated seconds per real second while playing — `0.25` quarter speed, `4` four times as
fast, `0.05 … 8` accepted. The simulation still advances in fixed 1/60 s steps; the scale
only decides how many of them a real second holds. So a run at 0.25x reaches **the same
state digest after the same number of frames** as a run at 1x, fast-forward likewise, and a
`.replay` recorded in slow motion replays exactly (the `replay` op runs at no speed at all:
frame after frame in a second session). What that rules out is `tick(dt * scale)`: a
quarter-length step would change every physics contact and every digest.

- The one place that says the scale is **`Session.stepScale`**, with the player's own
  `game.speed` in it (docs/CONTROLS.md). The game's window asks it where it counts the steps it
  owes (`runtime/frame_steps.zig`); the editor and the browser do through
  **`Session.advance(real_seconds)`**, the call a host makes once per rendered frame
  (`game.runEditorWith`, and `ui_dump.Scene` in the pane tests). `advance` folds the frame's
  wall time into the steps owed — counted in *steps*,
  because an f32 `fixed_dt` is a hair over 1/60 and a seconds accumulator turns sixty
  quarter-speed frames into 14 steps instead of 15 — caps a stall at 0.25 s, and runs the
  whole steps. Stopped or paused it ticks at real time (the audio preview, the bindings),
  and so it does **behind a screen that pauses the world** (`Session.stepScale`): nothing the
  scale slows is moving, so the menu answers at the person's speed and the scale is back when
  the screen goes (`ops/live_pause_tests.zig`); the scale only means something while the
  world plays.
- **`step` is never scaled**: `step 10` is ten frames at any speed.
- The scale is the **session's**: it survives Stop and scene loads, `get_state` reports it
  as `time_scale`, and it is never saved anywhere.

**Pause on error.** With `pause_on_error` on, the frame on which a script fails
(`script_error`) or the NaN guard finds a non-finite value (`nan_guard`) is the frame the
game stops on: the session pauses itself, **selects the entity** it happened on (the editor
mirrors the selection, opens the drawer on it and scrolls its tree to the row), writes a
`play_state` row `{"state":"paused","reason":"script_error","frame":N}`, and `get_state`
carries `paused_on_error: {kind, frame, entity}` until the next Play, Stop or scene load.
A long `step` stops on that frame too, so `step 600` over a bug lands on it. Play goes on
from there — a failed script instance is skipped from then on, so it pauses once, not every
frame. The editor turns the switch on for its session; every headless host (a test, a
bench, a replay, `zigame run`) leaves it off, and `run_tests` and `bench` switch it off for
their own frames — a failing script in a play test is the test's finding, not a reason to
freeze the run halfway.

**Play from here.** `play_from_here` starts Play with the scene's active camera (the one
the renderer draws from: highest priority, lowest id on a tie) standing where the view
stands and looking where it looks. The view is, in order: a saved camera view (`camera`: a
slot or a name), an explicit `position` + `look_at`, or — with neither — **the editor's own
camera**, which the preview reports to the session every frame (`Session.host_view`); a
host with no editor camera answers `NotSupported`. The mechanism is the order of three
steps: a real Stop if the game is running, a real Play — whose snapshot is the scene as it
is, camera and all — and only then the camera is moved. The override lives in the played
world, and Stop restores the snapshot, so **Stop puts the scene's camera back** without
anything remembering where it was; nothing is written to the scene file. A scene with no
camera gets a temporary one ("Play from here"), made after the snapshot and so gone at Stop
too. Only the camera's place and aim are the editor's — its lens (projection, field of
view, orthographic size) stays the game's — and a `FollowCamera` or a script that drives
the camera takes over from the first frame, as it would from the scene's own placement. A
view that cannot be one (a zero direction, an up along it, a NaN) is refused before
anything stops.

**Restart from the last checkpoint.** `restart_from_checkpoint` reads the open scene's
text as `HEAD` has it — the commit the last checkpoint made — and loads it exactly as a
scene load loads the file, then plays. Git is read, never written: no commit, no revert,
no checkout, and the file on disk is left as it is. What the live world gained since the
checkpoint — a `spawn` or `set_component` with no checkpoint behind it, a `save_scene`
nobody committed — is not in that text and is gone from the world; Stop afterwards comes
back to the committed scene, not to the edits. Prefabs, scripts and assets are read from
disk as they are now. The trace's `scene_load` row says `"from":"checkpoint"`. A project
with no history answers `NotSupported` and the game it had running is untouched (the text
is read before anything stops). It is not auto-approved for the agent — it drops unsaved
world edits, so the person sees the approval card — while `set_time_controls` and
`play_from_here` are, like `play` and `step`.

**No CLI door, by the same ruling `play`, `pause`, `step` and `select` have**: all three
act on a live session's play state, and a CLI process has none to act on. Their doors are
the editor's tool bar and chords and the MCP tools on the live editor (or a `zigame mcp`
host, which has no editor camera, so its `play_from_here` needs a view).

## Snapshots — testing from the middle of a game

`snapshot <name>` writes the **live** world to `snapshots/<name>.json`: the same typed scene
JSON, wrapped in a header with the source scene, the frame, the state digest and the seed.

```json
{ "zigame_snapshot": 1, "scene": "scenes/main.json", "frame": 812,
  "digest": "9a3c1f0e77b21d04", "seed": 1,
  "world": { "zigame_scene": 1, "entities": [ … ] } }
```

`load_snapshot <name>` makes it the world **and the state the next Play starts from**, so a
late level or a boss fight is testable without playing to it. Called while playing, it swaps
the live world and leaves the Play snapshot alone, so **Stop still restores the edit-mode
scene**. `t.load_snapshot(name)` starts a test there, and later cases in the same file reset
back to it rather than to the scene file.

**What a snapshot restores:** every entity with every component — positions, rotations,
scales, names, parents, script paths, whatever a script wrote into a component.
If a photo or folder request is still on its cooldown, the snapshot also
keeps the number of steps left in `photo_wait`. Pictures and disk writes
stay out of snapshots.
**What it does not:** state the physics engine owns and no component holds — linear and
angular **velocity**, a character's vertical velocity, contact and sleep state. A restored
world starts at rest. Anything a test needs to survive a snapshot has to live in a
component, which is also what makes it inspectable and tweakable.

## Performance

```bash
zigame bench <dir> [--scene S] [--frames N] [--render WxH] [--runs N] [--compare] [--write-baseline] [--baseline file.json] [--reason TEXT] [--chrome-trace out.json] [--json]
```

```
600 frames, 22 entities
  1.685 ms/frame (593.5 fps), worst 11.654 ms
  physics      0.022 ms
  scripts      1.661 ms
  animation    0.000 ms
  particles    0.000 ms
  audio        0.001 ms
  render       0.000 ms
  ui           0.000 ms
  allocations  0.2 per frame
  script mem   376.3 blocks per frame
```

The per-system split is **always** accumulating (the Session times every system of every
frame), so the editor's perf line and `bench` read the same numbers: `Session.timings` —
`msPerFrame(system)`, `frameMs()`, `worstFrameMs()`, `allocationsPerFrame()`. A test asserts
against it with `t.expect_frame_ms(max)`.

**`get_timings` is the door onto that accumulator.** It answers exactly what the status
strip shows and **measures nothing**: no frames are run, nothing is loaded, the world does
not move. Use it to ask "what did the frames that just happened cost", and `bench` when you
want a fresh headless measurement of N frames. There is deliberately no `zigame bench
--live`: a CLI process has no live session whose frames could be read, so the terminal's
door is `zigame bench <dir>` and `get_timings` is the editor's and the agent's.

#### Against the project's budgets

The last lines of a bench hold it to the budgets in `project.json` (`perf`, docs/PROJECT_FORMAT.md →
"Performance budget"): the frame always, the memory and the download where the project sets them.

```
  budgets      frame 24.6 of 16.6 ms, memory 21.6 of 256 MB, download 70.3 of 50 MB
OVER BUDGET: A frame takes 24.6 ms on the CPU and 0.7 ms on the GPU, and the budget is 16.6 ms. `zigame perf <dir>` (the get_perf tool) says what takes it.
OVER BUDGET: The game's own files take 70 MB in a build, and the download budget is 50 MB. The largest: …
```

- **The frame** is the slower of its two sides, on average, with every step of the game a picture owes
  in it: two at 33.3 ms. The CPU's wait for the GPU is not in it, since a game's window does not wait,
  and nor is what other programs had the processor for ("On a busy computer"), nor the frames that stood
  out, the first pictures above all: it is less than the `ms/frame` above. Without `--render` the picture
  is in neither side, and the row says `(no picture)`. With it one picture is drawn before the first frame that
  counts, so no shader of the scene is made in a number.
- **The memory** is what the game holds at the end of the run, counted as the perf monitor counts it.
- **The download** is what `zigame check` counts.

`--json` and the `bench` tool answer them as `budgets`. The exit code does not change: a compare
decides that. A script that wants a gate reads `over`:

```bash
zigame bench . --render 1920x1080 --json | jq -e 'all(.budgets[]; .over | not)'
```

The sum of the systems is deliberately **less** than the frame: the gap is the loop itself,
and a report that hides it lies.

### Why is it slow?

```bash
zigame perf <dir> [--frames N | --replay R] [--scene S] [--render WxH] [--json]
```

One answer for a person and for an agent: `zigame perf`, the `get_perf` tool and the **Why** page
of the editor's performance panel (`F3`, or `/settings` → Performance → **Why is it slow?**) are one
op (`perfReport`, `ops/frame_report_ops.zig`). It begins with the verdict, then names what costs the
most, on whom, and the next step (`/get_perf` in the chat is these sentences alone). The numbers come
after that:

```
Too slow: a frame takes 32.6 ms on the CPU, and 60 pictures a second leave 16.6 ms.
The script scripts/tower.lua on Tower takes 31.7 ms a frame. 41% of it is on line 9.
Next: Open scripts/tower.lua:9 and do less there every frame: keep an answer that does not change, or do a part of the work each frame.
```

A game that keeps its budget is told that nothing has to be done here. When one thing takes a quarter
of the budget or more, its next step is there too, for a slower computer than this one.

**Where the facts come from.**

- **The CPU:** each system's slice of the frame, and each script file's time over every entity that
  runs it ("What a script costs", docs/SCRIPTING.md). The line a slow script's time goes to is
  looked for with Lua's line hook on, in frames of their own that are in none of the times.
- **What runs in another's slice is timed for itself** (`harness/parts.zig`) and has a name of its own: each
  system of the project's native code, the fights, the `Mover`s, the ground a world makes as the game moves
  over it, cloth, the effects that play, `Spinner`s, the texts that are filled in, and a saved game being
  written. What is left is the system's. The built-in behaviours are one walk after the other: the report says who has one of them,
  and that it was not measured which takes the most.
- **The game's screens** have the time to draw them too, on a clock of their own, and the one with the most on
  it is named; what stands in each row a `List` shows is counted. It is not in what making the picture takes.
  With fewer than 50 things on them it is not their number that takes long, and the advice is to hide a part
  and ask again. The 3D models on them have a row of their own among the GPU's passes (`screen_models`).
- **What the processor makes for a picture beside its models** has a time of its own as well
  (`harness/picture_work.zig`): the waves of a `Water`, the particles it moves and turns to the camera, the pose
  of each animated model, the ground's pieces and what grows on them, cloth, `Sprite`s and tiles, crowds, decals,
  effects, the pictures a `ReflectionProbe` takes, what the rays of `bounced_light` have to know of what moved, and
  the textures and models that are brought in from the disk. The report says whose the most of it is and which
  field to set. What is left is told as "the rest of the picture", its models and its lights, and which of them
  was not measured.
- **Textures that come and go** are told with the reason: "the scene asks for 800 MB of textures and their budget
  is 512 MB, so they come and go", and the next step names `rendering.textures.budget_mb` with what it is now.
- **The GPU:** every pass's own time ("GPU time, pass by pass"). A light's shadow passes carry the
  light (`gpu/passes.zig`, `setLights`), so a lamp's shadows are the lamp's and not the models'.
  Shadow maps are kept from frame to frame (docs/RENDERING.md → "Kept shadow maps"): a light whose map
  nothing changed in has no pass and costs nothing, and of any other the report says how many pictures
  were drawn again. Finding their casters (`shadow_cull`) is shared among the lights by those pictures, and the
  blocks of the map of a sun that has a size (`sun_blocks`) are the sun's, as are the two maps of it that fur
  asks (`sun_things`, `sun_undercoats`).
  With `Environment.shadow_lights` many lamps' shadows are one pass, `lamp_shadows`, told by itself.
  What is drawn and is no model has a row too (`gpu/frame_others.zig`): the ground of a `Planet` or a
  `Terrain`, a `Water`, a `Cloth`, a `Crowd`, what grows without being an entity, and the pieces effects
  throw (`"draw": "mesh"`), all of them together.
- **An effect is told by its file** (docs/EFFECTS.md), with how many that play it are in the picture:
  the file is what to change. All effects share their passes, so what one file takes of them is an
  estimate, from what it draws, and says `about`. Where a picture has no room for all of them, the
  dearest says how much of them is drawn and how many are left out.
- **The `Decal`s** share the pass that draws them by the pixels their boxes cover, a lit one's counted four
  times, which is an estimate and says `about`. What a lit one or one with `only_parent` has drawn a second
  time, to know what it lies on, is a pass and a sentence of its own, with how many triangles that is.
- **How many pixels the scene has.** With a `rendering.resolution` it has a size of its own (docs/RENDERING.md →
  "Render scale"): `GPU 3.5 ms a frame (2560 x 1440, the scene at 1280 x 720)`. What a model or a pass shades is held
  against that one, what goes by the window against the window's, and the passes that make the whole picture out
  of the small scene are told under the setting, `resolution`. Where the graphics card is what is slow and a third
  of its frame or more goes by the scene's pixels, a lower `scale` is a step right behind what takes the longest
  (`harness/frame_report_pixels.zig`): with no `resolution`, or one at 1 or above. Not in a flat game, whose
  pixels are its look, nor where a `frame_rate` chooses the scale.
- **The air and the sky** have rows of their own: "The air that light shines through" is the passes `air_light`
  and `air_sum`, and its next step begins with a lower `air_quality`; "The full sky" is `sky_tables`;
  "The clouds in the sky" is `cloud_march`, and `cloud_noise` in the first frame alone (what lays them over the
  scene is in `main`). What the
  processor does for the two, the `FogVolume`s it sorts and the sky's tables it works out, is a part with a time
  of its own.
- **A frame that stood out is not what a frame takes.** A new picture is drawn cold: its shaders are
  made and its files read. So the first pictures are in no mean, and nor is one that took 1.75 times
  as long as the middle one and 4 ms longer (`harness/steady.zig`): it is told as a stutter ("The
  last ten minutes").
- **With and without:** a model, a material, a texture, the `depth` in a surface, a `SurfaceWear` or a lamp's
  light has no pass of its own. The report draws the slowest moment with it and without it, in turns, and
  compares the quickest of each (`ops/frame_trial.zig`): another program on the graphics card only ever makes a
  picture slower. It goes on until the two quickest of each agree within 2%, for two seconds at most, so a busy
  card is asked more often and not answered worse. The picture with everything is drawn the most often, between
  the others: all of them are held against it. A difference smaller than two such pictures are apart
  counts for nothing. What is told by another name is not counted for a model, though it changes with it: the
  shadows it casts are the lights', and the decals on it, what is drawn again under them, particles and
  effects have a time of their own. Nor is a light held to what takes as long in the dark: what lies under the
  decals, how things move, an effect. The rays of `bounced_light` are left out of every picture: it learns the
  most right after something was taken away. The world is as it was afterwards.
- **The depth in a surface and what wears it** are each tried by themselves: where both are dear, each is told
  by itself, and a texture is taken off with the depth left in, so its time holds none of the depth's. A
  `Terrain` is in every picture; what is tried of it is these two. As a game plays nothing is taken away: there
  the next step for a surface that has either is to ask for a run, which says how much of its time that is.
- **Measuring changes nothing of what it measures:** a timed frame draws the same picture as any other, keeps as
  many of its draws and asks for the same levels of its textures (`gpu/measured_kept_tests.zig`).
- What was not measured either way is a share (of the pixels and the triangles) and says `about`. What the
  graphics card drew beside everything that has a row is told as that, and given to nobody.
- **Where it is not known who takes the time, the report says so.** It says what was measured, that the cause was
  not, and how to find it: leave a part out and ask again. It does not name the nearest model instead. What a
  system works on is counted and not timed one by one, so a name leads only when more than half of it is
  that one's: with 8 rope links among 61 bodies awake the advice is about all of them.

**A frame is what one picture owes.** The game makes 60 steps a second whatever its budget is, so at 33.3 ms (30
pictures a second) each picture has two steps to wait for, and the report counts both: "Too slow: a frame, which
is 2 steps of the game, takes 45.9 ms on the CPU, and 30 pictures a second leave 33.3 ms." A bench does the same.

**Over the memory budget**, the first line is the one `--memory` begins with: the file that holds the most. The
panel's Why page only looks and counts nothing itself: there it is the kind of thing that holds the most, and the
page beside it has the names.

**As it plays, or a run.** Without `frames` or `replay`, `get_perf` answers for the last second of the
game that is playing, and nothing is run. When the performance panel is not open, nobody is timing
the graphics card: the moment is then drawn out of sight until its pictures stop getting quicker, for
a quarter of a second at most, and the quickest is the answer. When nobody knows yet which line the script
that leads spends its time on (a frame that stood out and other programs do not count), its next calls are
watched, for as much of its work as it does in a frame.
No other script is slowed, and what was watched is in none of the numbers, no stutter and no budget
warning. Asked again a moment later, the report names the line, and nothing is watched any more until
a script changes.

`zigame perf`, and `get_perf` with `frames` or `replay`, play the scene **as it is saved** in a session
nobody sees. The first time through finds the slowest second (a second counts as slow at 1.15 times the
middle one; otherwise the last is as good as any). The run is deterministic, so the second time goes
back to that second, measures it, tries the suspects and finds the lines. The game that is open is not
touched.

**Where on the picture** is a view: `zigame screenshot --view overdraw`, and `lights`, `detail`, `shadows`,
`textures` and `hidden` (docs/RENDERING.md → "Views of what a picture costs").

**What it costs.** While nobody asks, one thing: each script's time is added to its file's, 17
instructions for every entity with a script. In a frame with a thousand of them that is 0.4% more,
about four microseconds. The times by system and by pass are the ones the panel and `bench` already
read, the hooks are off, and no test picture is drawn. What is made for a picture is timed in the
editor and in the game's window, and only where the scene has any of it: two looks at the clock for
each kind, and for each model that is posed.

**The proof** is games slowed on purpose, for one reason each: a script, a light, a texture, the depth in
a surface, what wears it, decals, and what is drawn a second time under them.
`ops/frame_report_ops_tests.zig` and `ops/culprit_surface_tests.zig` have them on a graphics card whose
times are exact, with textures there is no room for as well, and
`gpu/frame_report_scene_tests.zig` on the real one. The report names the culprit first each time. And
every template, asked once right after its start, keeps its budget (`frame_report_template_tests.zig`,
in both folders).

**A new part of the engine has to be told apart**, or the report gives its time to a neighbour or to nobody.
Something drawn that is no `MeshRenderer` gets its owner in `gpu/frame_others.zig` (`ownersOf`), a pass over the
whole picture its row in `harness/frame_report_words.zig` (`effects`, and `window_passes` where it goes by the
window's size whatever the scene's is), work inside another system's slice of the
step a kind in `harness/parts.zig` with a `timing.begin` and `end` round it, work of the processor for each picture
such a kind with `WorldRenderer.work`'s `begin` and `end`, a texture or a buffer that is kept its name in
`gpu/held_memory.zig` (a test says so when it has none), and a kind of file that names other files
its reader in `assets/usage.zig`.

#### On a busy computer

A clock goes on while other programs have the processor. With many of them at work it said 85 ms of a
script that takes 26, and what looked dearest was whatever had happened to wait the longest. So the time
the game was ready to go on and was not let is counted apart (`harness/work_clock.zig`):

- **A run is timed without it.** The report says how much it was, and in the JSON it is
  `other_programs_ms`: "Other programs had the processor for 23.1 ms of each frame meanwhile. None of these
  times has that in it."
- **A run plays the frames that stood out again**, and those that are slow again once more. That finds what is
  not counted: another thread that waited, the graphics card. A run is the same every time, so a frame that is
  quick then was *held up*: "the same frame took 1.6 ms when it was played again". It is listed as that, and is
  in no verdict and no advice. A frame in which something was made or read for the first time is quick then for
  that reason, and is not asked.
- **A game that goes on is timed as its player sees it**, with that wait in it, and other programs are named
  beside what is dear in the game. When it would keep its budget without them they come first, nothing in the
  game has to change, and no budget warning is raised: "Slowed down by other programs: a frame takes 45.0 ms
  on the CPU, …"
- **In the last ten minutes** a frame is *held up* when what the game took of it would not have stood out.
  Those come after the game's own, and are not called its stutters: "Smooth, but for what else this
  computer does: that held it up 3 times in the last 40 seconds, for up to 82.1 ms." While you play there is
  no second time: physics that waits for another thread looks as if it took long. So a frame that stood out
  *alone*, with nothing made or read in it, says "physics took 70.0 ms of it, or the computer was busy", and
  the next step is a run, which plays such a frame again. What came back in another frame is the game's.
- **A bench** stays a wall clock's, as its baseline is. It says how much of each frame was other programs',
  and holds the frame's budget against the rest.

Less than half a millisecond, or than a tenth of the frame, is not mentioned. What the game itself waits for,
a file or the graphics card, stays in every time. Linux counts the wait for each thread; Windows and macOS do
not. There every time is a wall clock's, and a frame is held up only when nothing the game did explains it.

### The last ten minutes

A stutter is over before anybody looks. So the editor and `zigame run` keep the last ten minutes of
what is being played (`harness/frame_history.zig`): how long every frame took, system by system, and of
those that **stood out**, what happened in them. One stands out when it is over the budget, 1.75 times
as long as the ones before it and 4 ms longer; several within half a second are one stutter. What can
have happened is a scene or a level loaded, shaders made, assets read, Lua's garbage collected (half a
megabyte or more at once), many entities made or destroyed, or a script that failed. When none of them
did, the script or the system that took the time is named, or what the graphics card took longer over
than usual, and when it was nothing of the project's, that is said too: the computer was busy with
something else ("On a busy computer").

A game that keeps its budget and still stutters is told so, first, by the same report:

```
It stutters: 3 times in these 420 frames a frame took much longer than the usual 1.9 ms, up to 3861.4 ms.
Frame 179 took 3861.4 ms where 1.9 is usual: scenes/level2.json was loaded and assets/cliffs.png was read.
Next: Open scenes/level2.json behind a fade (a `SceneLoader` with `fade`), or load it `additive` before the player gets there.
```

Only what a person sees counts there: twice the budget or more, and not right after Play. The rest is
in the list of them, the first frames after Play below the others. The last 128 are kept, and a game
that may have had more is told so ("at least 128 times"). To open one, ask for it by its number:

```bash
zigame perf <dir> --replay bug.replay --frame 179
# the agent, of the game that is open: get_perf {"frame": 179}
```

The numbers start again at every Play and with every level. A stutter's number opens that stutter all the same,
whatever was played after it; any other number is the newest frame that has it.

| Where | |
| --- | --- |
| the panel's **10 min** page | a bar for each two seconds, as high as the slowest moment in it; the ones the game stuttered in are red. A game that is slow in every frame is told so: none stands out there. Under them the worst, the game's own first: what happened in a few words, how long ago and how long it took; how many more there are is counted. Press a bar or a row to open it: then all of it is told, with what to do and what took the time |
| `get_perf` | `hitches`: how many (`more`: maybe others before them), how many of them the game had no part in (`held_up`), and the numbers of the worst; with `detail`, what happened in the worst 20. Asked for one by its number, it opens it |
| `zigame perf <dir> --replay bug.replay` | the stutters of that recording, found again |
| `zigame run` | says it at the end, in the terminal |
| beside a recording | `replays/<name>.replay.perf.json`: the report, every stutter and where in the recording it is, the slowest moment of each two seconds, and the machine |

The file beside a recording is the half of a bug report a `.replay` cannot be: the recording is what
the player pressed, and this is what they saw, on their machine, from Record on. A frame's number is the
same in both. It names the machine, so no checkpoint takes it (docs/PRIVACY.md → "What a recording holds").

The last ten minutes outlive a Stop and a scene load, and go when the project is closed. They are a
clock's numbers: nothing of them is in the event trace, a digest or a `.replay`. They take 1.3 MB, and
to note a frame takes 27 nanoseconds; on Linux it is up to 1.4 microseconds more, for asking four times
how long other programs had the processor. A packaged game, a play test, `bench` and the runs of `perf` keep
none; `zigame run` does, with `--headless` too.

### What holds the memory?

```bash
zigame perf <dir> --memory [--frames N | --replay R] [--scene S] [--render WxH] [--json]
# the agent, of the game that is open: get_perf {"memory": true}
```

The same shape of answer, of the memory: the verdict, what holds the most or grew the whole time, and
the next step; then everything by kind (textures, models, sounds, scripts, physics, entities, the
picture itself) on the graphics card and in RAM, everything by file, and what grew. A `?` is what this
build does not count.

```
It grew the whole time, by 1.8 MB in 9 seconds. It holds 296 MB: 215 MB on the graphics card and 82 MB of RAM.
The script scripts/player.lua on Player keeps 2.0 MB, 1.8 MB more than 9 seconds earlier: 2.0 MB of it in `self.trail`, which has 12,000 entries.
Next: If `self.trail` should have stopped growing by now, take out of it what is not needed any more, in scripts/player.lua. To find out whether it stops, play longer: `zigame perf <dir> --memory --frames 2400` (`get_perf` with `memory` and `frames`).

After that:
  The texture assets/cliffs.png takes 85 MB of the graphics card's memory: 4096 x 4096 pixels, not compressed, never more than 1080 pixels tall in this run.
  The sound assets/music/village.wav takes 73 MB: 3 minutes 20 seconds of it, unpacked to be played at once.

           GPU            RAM    grew in 9 s
         85 MB              -              -  textures
        903 KB         2.6 MB              -  models
             -          73 MB              -  sounds
             -         2.0 MB        +1.8 MB  scripts
             -         3.0 MB              -  physics
             -          54 KB              -  entities
        129 MB              -              -  the picture itself
             -         767 KB        +331 KB  the engine's own

What grew:
       +1.8 MB  scripts/player.lua                  `self.trail`: 12,000 entries
       +331 KB  the engine's own lists and records

By file:
         85 MB  assets/cliffs.png         4096 x 4096 pixels, not compressed
         73 MB  assets/music/village.wav  3 minutes 20 seconds
        4.1 MB  assets/statue.glb         20,000 triangles, 20,000 triangles to bump into
        2.0 MB  scripts/player.lua        `self.trail`: 12,000 entries
```

**What it knows of each** (`ops/memory_report_ops.zig`):

| | |
| --- | --- |
| a texture or a model | its size on the graphics card by its file, whether it is compressed, and how large it is in the picture: one drawn 200 pixels tall needs no 4096. A run says how tall it was at most, by up to 60 of its pictures; a player who gets nearer than the run did needs more |
| a streamed texture | the mip levels that are on the graphics card, not what its file has: `1024 x 1024 of its 4096 x 4096 pixels`. And why it is not whole: the textures' budget keeps it small, it is blurred for want of room there, or more of it is on its way (docs/ASSETS.md → "Streamed textures") |
| what is made for an entity | a terrain, a planet, water, cloth, particles or a crowd is as large as a setting says, and the setting is named |
| a sound | what it takes unpacked, how long it is and which AudioSource plays it |
| a script | what every table, string and function it can still reach takes, over all entities that run it, and the one table or long text most of it is in, as the script writes it: `self.trail`, 12,000 entries (`scripting/heap_walk.zig`) |
| physics | a collision mesh by its file and triangles, and all bodies together |
| entities | by the name copies share: `Bullet x 8,000` |
| the picture itself | what is drawn into and from: shadow maps, the picture before its effects and before the game's own shader, the photos the player took, the picture in the player's own colours, screen effects, the light that bounces and what it bounces off; what the effect files play with: particles, pictures, live smoke; with a `rendering.resolution` also the scene at its own resolution, the picture at its full size and the frames it is rebuilt from; "the air that light shines through", as large as `air_quality` says, once for each view that has air (a screenshot's is half as large: it keeps no history); "the full sky"; and "the clouds", as large as `cloud_quality` says; and "rain, snow and sand", as many as `weather_quality` says |

**Growing.** `--memory` plays ten seconds of the saved scene out of sight and looks near the start, half
way and at the end, with Lua's garbage collected before each look. What took more at each look, by a
megabyte a minute or more and no slower in the later half, is told first. It is a memory leak, or it is
meant to fill up (a map that is built, the last minute of a race): the report cannot tell, so it says what
to do if it should have stopped, and which longer run finds that out. A run of under four seconds tells
what grew and claims no more. Of the game that is open, a look is made when somebody asks: what grew since
the first is told, and three looks some seconds apart tell what goes on. A Stop or a
scene load begins again, so a level that was loaded is not called growing. Neither is a texture whose mip
levels come in one after the other: it has an end.

**In the editor** the performance panel's **Memory** page has the same report. It looks once when it is
opened and once for each press of **Look again**; **Compare from now** forgets the looks before.

**What it costs.** Nothing while nobody asks: nothing is counted on the way. A look goes over all the
scripts keep, about as long as a full garbage collection, which is why the page never looks by itself.

**The budget** (`perf.memory_budget_mb`) is held against what the monitor counts ("The perf monitor" →
Memory). The shadow maps, the collision meshes and what outlines are drawn from are in the report and
not in the budget, so the whole can be more than the number that is held against it.

### GPU time, pass by pass

The `render` row is the CPU's: encoding the frame and, in a bench, waiting for it. What the
GPU spent is measured apart, on the GPU's own clock, one time per pass:

```
  GPU          13.577 ms (best 8.393), 10 passes
    main                     5.962 ms (best 5.855), 5.02 M pixels
    point_shadow             0.450 ms (best 0.434), 6 passes
    sun_shadow               0.158 ms (best 0.139)
```

- **Where it shows**: `zigame bench <dir> --render WxH` prints it, `--json` and the `bench` and
  `get_perf` tools give it as `gpu` (`ms_per_frame`, `best_ms`, `frames`, `pass_count`, and
  `passes`, the costliest first: `name`, `ms_per_frame`, `best_ms`, `recent_ms`, `passes`,
  `pixels`, `vertices`), and the editor's perf overlay shows the frame and its four costliest passes.
- **`effects`** beside it says which effects that was spent on: `ms` of `budget_ms`, the dearest by
  name, how many were thinned or left out, and the pixels, particles and cells of air they took.
  `null` when none plays (docs/EFFECTS.md -> "Budgets").
- **`pixels`** is how many times the pass ran a fragment shader in a frame. Over the picture's
  own size, it is how often each pixel was shaded: 2.4 screens in `main` is overdraw. It is a
  count, so it is the same on a busy machine. 0 where the GPU cannot count.
- **`vertices`** is how many times it ran a vertex shader: a corner the GPU still had from the
  triangle before is not shaded again, so a mesh in a good order shades 0.6 to 0.7 vertices a
  triangle and one in a bad order up to 3. A count too. `gpu_texture_bytes` and `gpu_mesh_bytes`
  beside `triangles` are what the renderer held on the GPU ("GPU memory" in the text).
- **`screen_models`** is all that draws the 3D models on the game's screens (docs/UI.md → "A 3D
  model on a screen"): each is a picture of its own, with passes of its own.
- **`gpu` is null** where nothing was timed: no render, a frame the GPU refused a part of (the stamps of
  that part are never written, and asking for them would halt the GPU), a GPU or a browser without timestamp
  queries, or the preview with the overlay closed (it times passes only while the overlay is
  open).
- **`not measured`** (null in JSON) is a time the GPU did not give: a pass with no time in any
  frame, and the whole frame where one of its passes has none. Such a sample is in no mean and is
  no best; it used to count as 0.
- **The frame's own time is what its passes cover**: two that run at once count once, and what lies
  between two of them is not in it. A picture is handed over in parts, the game's screens after the
  scene, and what the processor does before the next part is no work of the GPU's.
- **On a Mac** a pass's time runs from its first vertex to its last pixel, and an Apple GPU starts
  a pass's vertices while the one before still shades. The time the two share is the earlier one's,
  so the passes add up to the frame there too, and a small pass behind a big one reads as small, or
  as nothing at all.
- **`best_ms`** is each pass's cheapest frame. ⚠ **A GPU time is only as good as the clock it
  ran at.** A GPU left idle between frames lowers its clock, and another program's load raises
  it again: on a Radeon 8060S the same frame, the same 19.85 M pixels, read 27.2 ms for one
  pass and 10.0 ms in the next run, every pass faster by the same 2.6 times. So a lone `best_ms`
  can be a fast clock and not a fast build. To compare two builds, take turns (A, B, A, B), look
  at every round and not only the best, and where a pass neither build changed is in the frame,
  compare **the ratio to it**: 0.720 to 0.724 over runs whose milliseconds doubled. A bench
  waits for each frame before it starts the next, so the GPU sits idle while the CPU ticks and
  records, and its clock stays lower than in play: a player's window submits, presents and
  waits only for a free swapchain image. So a bench's milliseconds are the dear end of what a
  player sees, and cannot be held against another engine's free-running frame. A Debug host
  leaves the GPU idle for longer still, so its times only compare with a Debug host's. And judge by
  the passes, not by switching an effect off and subtracting. A Mac does not tell its clock: there, divide
  each run's `gpu_ms` by its own `postprocess_composite`, which goes by the size of the picture alone.

`gpu/passes.zig` is the one door: a pass begins with `passes.beginRender` or
`passes.beginCompute` and ends with `passes.endRender` (a compute pass with wgpu's own end), and its label is the name
in the table. A host times its frame with `FrameClock.begin` and `end` around the render and
hands `latest()` to `Session.noteRender`; the answers come back a frame or more later, and no
frame waits for them (`FrameClock.finish` does, for a host that waits for its frame anyway). Each
frame on its way has query sets of its own, and on Metal they are resolved only once the frame is
done: sent with the frame, the resolve ran while the last pass was still being drawn and read the
frame before's end (measured on an M5). Metal also writes no time between two passes, so there the
HUD's is its first pass's, and `not measured` in a frame where dvui began others. Nor does Metal run
a compute pass that dispatches nothing: that pass has no time, and then the whole frame has none. So
begin one only when there is something to dispatch. A host that never asks makes no query set. Passes
with one name add up (`point_shadow` is six faces), and past 96 names the rest are `other`. Not timed yet:
the standalone window, procedural meshing's compute and the copy to the swapchain
(`gpu/passes_tests.zig`, `harness/gpu_timings_tests.zig`).

### What a person waits for

Measured 2026-12-13 on Linux (32 threads, shared with other builds), ReleaseFast, the two builds
in turn, the fastest of nine runs (four for the long ones). "Large" is a finished game: 19 models,
20 sounds, 13 play tests.

| Wait | Before | After | What was wasted, and the test that counts it |
| --- | --- | --- | --- |
| `zigame test`, a template | 192 ms | 43 ms | a GPU opened for tests that look at no picture (`run_tests_world_tests`: 0 starts) |
| `zigame test`, large | 17.7 s | 9.2 s | test files one after another ("Files side by side") |
| the agent's `run_tests` in the editor, large | 18.8 s, no frame drawn | 10.3 s at 59 frames/s | the run was on the frame (`tests_background_tests`) |
| `zigame screenshot`, large | 1154 ms | 601 ms | sRGB mips through `pow` (`mip_chain_tests`), models loaded one by one (`loader_tests`) |
| pressing Play on a lane | 151-255 ms | 14-100 ms | the worker slept between pictures (`mailbox_tests`) |
| a stopped lane's pictures | 8.5 a second | 2.5 | the same picture drawn again (`picture_pace_tests`) |
| a packaged game's models all in, large | 1.2-1.4 s | 0.35-0.6 s | one loader thread (`loader_tests`) |
| the browser module | 13.7 MB | 9.2 MB | templates, Python and docs in a player's download (`web/download_tests`) |

Allocations a frame, by `bench`: 609, 553, 341 and 163 in four script-heavy games, now 3 or fewer
(`scripting/block_pool.zig`). Opening a project in the editor did not change: a cold driver cache costs 1.4-2.1 s,
nearly all of it making pipelines, a warm one 0.3-0.5 s.

### Targets

The scenes that drawing and loading are measured on. `zig build fixtures` writes each into a project
that is there (`zigame new` makes one); none is committed, and the same command writes the same bytes on
every machine.

| scene | `tools/zig build fixtures --` | what is in it | what it is for |
| --- | --- | --- | --- |
| `scenes/scale.json` | `--scale <project> [--static N] [--scripted N] [--asset-mb N]` | 10,000 cubes that stand still, 500 balls moved by a script each, pictures by the megabyte | what an entity costs, and a project's loading |
| `scenes/dense.json`, `scenes/dense_high.json` | `--dense <project>` | a town in a forest: a few thousand placed models, 36 of them distinct, seen from a street and from a hill | a full picture: the order of a mesh's triangles, detail levels, what is hidden |
| `scenes/street.json` | `--street <project> [--objects N]` | 100,000 still objects in a town of small houses, and a camera that walks down the street | what stands still, and what a wall hides |
| `scenes/town.json`, `scenes/town_still.json` | `--town <project> [--objects N]` | that street under a sun with four cascades that turns, forty lamps and a crowd of 200; the camera walks, or stands | the shadow maps (`ZIGAME_TEST_SHADOWS=whole` draws every one whole, every frame, to compare) |
| `scenes/land.json` | `--land <project> [--side N]` | hills eight kilometres across with a forest, rocks and bushes, and a camera that flies low between them | height maps and what grows on them |
| `scenes/night_street.json`, `scenes/valley.json`, `scenes/church.json`, `scenes/cave.json` | `--air <project>` | a street at night with a hundred lamps in haze, a wide valley with far hills, a church with tall windows, a cave with a torch | the air that light shines through, and the sky |
| `scenes/crowd.json` | `--crowd <project>` | 100,000 units on their way to a fort | docs/SCALE.md |

| at 1080p | draw calls | triangles | the GPU | drawing, on the processor | with everything collected anew |
| --- | --- | --- | --- | --- | --- |
| `scale` | 2 | 0.76 M | 0.6 ms | 0.7 ms | 5.0 ms |
| `street` | 6 | 20.4 M | 5.0 ms | 2.5 ms | 44 ms |
| `dense` | 119 | 7.8 M | 2.4 ms | 1.5 ms | 6.8 ms |
| `dense_high` | 132 | 10.1 M | 5.0 ms | 1.4 ms | 8.0 ms |
| `land` | 59 | 7.5 M | 9.3 ms | 2.6 ms | 4.5 ms |

(ReleaseFast, a Radeon 8060S. Best frames: a light scene runs on a slower clock, and an average moves by
half. The GPU is its passes together, `bench --render`. Drawing is the time around
`WorldRenderer.renderWithSettings`, its submissions included; `bench`'s own `render` waits for the GPU as
well. The last column is the same with `keep_draws` off and `hiding.mode` at `never`.)

### A timeline: the Chrome trace

For a rendered bench, each frame event also carries `tick_ns` and `encode_ns`
(CPU work), `render_ns` (wall time including the device wait), and `gpu_ns`
when device timestamps are available. `triangles`, `mesh_bytes` and `texture_bytes`
are the renderer's counts for that frame. The trace records the first run.

```bash
zigame bench <dir> --frames 600 --chrome-trace perf/bench.json                # every measured frame
zigame run <dir> --headless --seconds 10 --chrome-trace perf/run.json          # a real run, in real time
```

The `bench` tool takes the same thing as `chrome_trace` (and answers with the path), so the
agent can ask for one — which is the editor's door today: the perf line in the status strip
reads the accumulator, and there is no timeline button of its own yet. `bench` says **how much, on average**; the timeline says **which
frame, and what ran beside it**. Open the file in [Perfetto](https://ui.perfetto.dev) or
`chrome://tracing`: one process named after the project, one track called `simulation`,
every frame a bar and its systems — `ui`, `physics`, `behaviours`, `scripts`, `crowd`,
`animation`, `particles`, `audio` — side by side under it in the order the tick ran them. A frame's
`args` carry its number (the one every event and every `.replay` row carries) and its
allocation count, so the 5 ms first frame that loads every script and builds every body is
the first bar (50 allocations, against almost none in the steady state of `top_down_2d`), and
the frame a spawner went off in is the one with the allocations.

It is the Trace Event Format's JSON object form, written by `harness/chrome_trace.zig`:

```
{"traceEvents":[
{"name":"process_name","ph":"M","pid":1,"tid":1,"args":{"name":"proj"}},
{"name":"thread_name","ph":"M","pid":1,"tid":1,"args":{"name":"simulation"}},
{"name":"frame","cat":"frame","ph":"X","ts":0.000,"dur":4929.300,"pid":1,"tid":1,"args":{"frame":0,"allocations":50}},
{"name":"ui","cat":"system","ph":"X","ts":3.200,"dur":11.100,"pid":1,"tid":1,"args":{"frame":0}},
{"name":"physics","cat":"system","ph":"X","ts":14.300,"dur":914.100,"pid":1,"tid":1,"args":{"frame":0}},
{"name":"behaviours","cat":"system","ph":"X","ts":928.400,"dur":121.300,"pid":1,"tid":1,"args":{"frame":0}},
{"name":"scripts","cat":"system","ph":"X","ts":1049.700,"dur":3840.500,"pid":1,"tid":1,"args":{"frame":0}},
…
],"displayTimeUnit":"ms","otherData":{"generator":"zigame","frames":600,"dropped_frames":0}}
```

`ts` and `dur` are microseconds, written from integer nanoseconds with exactly three
decimals, so no float ever rounds a system's end past its frame's; `ts` 0 is the oldest frame
kept. Checked with Perfetto's own trace processor (v57.2) on a 600-frame bench and a
120-frame headless run of `top_down_2d`: every frame at depth 0, every system at depth 1
under its frame, no import errors.

**How it is kept.** `Session.timings` only accumulates; a timeline needs every frame. A host
that wants one attaches a `harness.FrameSpans` ring to `SystemTimings.spans`, and every
system's span is the stopwatch reading its lap started at plus the lap's length
(`SystemTimings.lap`) — ONE stopwatch lapped through the tick, so the spans of a frame are
disjoint and in tick order by construction, inside a frame span measured by a second
stopwatch started before them and read after.

- **Allocation-free.** The ring is allocated once, before the first frame (a bench's exact
  frame count; a run's `60 × --seconds`, or the newest five minutes when the run has no end
  it knows of, never more than an hour — `chrome_trace.capacityFor`). Recording only writes
  into it, so a frame allocates as much with a trace as without; a test compares fresh
  sessions with and without one, within the gate's half an allocation a frame: fresh sessions in
  one process can differ by a few blocks, trace or not (a later block grows in place or moves
  depending on what came before; on the Mac two plain runs counted 429.525 and 429.575 over 40
  frames). A run longer than the ring
  keeps its newest frames and `otherData.dropped_frames` says how many it let go.
- **A Stop or a scene load keeps it.** `SystemTimings.reset` keeps the ring attached: the
  frame numbers restart at 0, the clock does not, and it is still one trace.
- **What is not on it.** The render runs outside the tick, so it is not a span — the hosts
  bill its time to the next frame's `render` bucket (`SystemTimings.addRender`, "The perf
  monitor" below), which is a sum, not a place on the timeline (a headless
  bench renders nothing anyway); a `run` is paced in real time, so the idle time between
  frames shows as gaps. `run --replay` takes no timeline — the replay runs in a second
  session whose frames this one never sees; `bench` is the timeline of a headless run.
- **A system too quick for the clock is drawn 1 ns long.** The clock ticks in 100 ns on
  Windows, so a system with nothing to do often laps 0 and starts exactly where the next one
  does — and Perfetto, which sorts slices that start together longest first, drew 9 of 60
  such `scripts` spans of a headless run one level down, under `animation`. The writer lays
  each frame out in tick order (`Span.sequence`) with a 1 ns floor (`min_span_ns`, a
  hundredth of the clock's resolution); the ring keeps what the clock said.
- **Read one back with `chrome_trace.check`.** It holds a trace to all of the above — the
  object form, complete events, every system inside its frame, none empty, none overlapping,
  frames one after another — and returns a `shape` hash of everything but the clock, so two
  benches of one project compare equal. Every test of the feature goes through it, and it
  has a can-say-no test per rule.

**Physics no longer carries the UI's time.** The UI comes first in the
tick on a stopwatch of its own while the one physics is lapped from was already running, so
every physics number since then included the UI's slice. The first timeline drew physics
starting before the UI and swallowing it, and `check` refused it (`SpansOverlap`) in every
one of the four session tests before the fix. The UI is lapped from the same stopwatch as
everything else now.

### A headless run keeps real time

`zigame run --headless` plays at 60 frames a second of WALL time, like the window does, so
`--seconds 2` is two seconds of watching and a timeline of it has a frame every 16.7 ms. The
first timeline of one showed it did not: **3.4 s for a two-second run, a median of 30.8 ms
between frames.** The loop slept a fixed 16 ms after each frame — on top of the frame's own
work — and on Windows a 16 ms sleep ends on the first 15.625 ms timer tick after it is due:
two ticks.

`runtime/frame_pacer.zig` paces it against a **deadline per frame**, one period after the
last deadline (never after whenever the last frame woke, which is how lateness adds up).
It sleeps until 1.5 ms short of the deadline and yields the rest, so a waiting run burns at
most that much CPU a frame; a frame that overran lets the frames it owes run at once, unless
it is more than 0.25 s behind (a breakpoint), when it starts again from now — the windowed
loop's `max_frame_seconds`. On Windows the sleep is a **high-resolution waitable timer**
(Windows 10 1803 and later), which is not bound to the 15.6 ms tick and changes nothing for
any other process the way `timeBeginPeriod` would; an older Windows falls back to the coarse
sleep and still keeps the pace on average, a late frame only shortening the next wait.

| `run --headless --seconds N`, `top_down_2d`, this machine | before | after |
| --- | --- | --- |
| 2 s: wall time (three runs) | 3.57 – 4.56 s | 2.15 – 2.73 s |
| 2 s: span of the 120 frames on the timeline | 3.40 – 3.41 s | 1.983 s (119 periods) |
| 2 s: time between frames, min / median / max | 15.8 / 30.8 / 33.5 ms | 15.9 / 16.67 / 17.6 ms |
| 5 s: wall time, CPU time | 8.6 s, 0.20 s | 5.1 s, 0.38 – 0.44 s (7–9 % of one core) |

The wall times include about 0.15 s of start-up. `frame_pacer_tests.zig` runs the pacer on a
fake clock that sleeps the way Windows' default timer does (the fixed sleep took 3.720 s for
120 frames there, the deadline 1.984 s) and on an exact one (every frame within one yield of
its deadline at frame 600, no wait spending more than 1.5 ms yielding), plus an overrun, a
stall and a cancellation; one test paces the real clock and asserts only what cannot flake
(never faster than real time) unless the clock is trusted.

The **windowed** loop never had the problem: it ticks from the real elapsed time
(`accumulator += elapsed`) and waits on the present, so the simulation keeps real time
whatever the sleep does — a two-second windowed run put its 120 ticks in 1.86 s of timeline,
the first ones catching up on the start-up stall the accumulator caps at 0.25 s.

### What is counted, and what is not

`allocations` is a **real number**, not a placeholder: `Session.allocator` is a
`bench.CountingAllocator` wrapped around the host's allocator in `Session.open`, and
`tickSystems` folds the delta it saw while the systems ran into `timings.allocations`
(`SystemTimings.frame_allocations` accumulates the frame, `endFrame` folds it into the run
total and clears it — exactly as `current` folds into `totals` for the clock).

**Counted** — everything the simulation is built out of, because all of it is created with
`Session.allocator`:

| | |
| --- | --- |
| the ECS world | an entity spawned by a script is an allocation of that frame |
| the Lua runtime | its Zig side, and what **Lua's own heap** asks the host for. The tables a script builds are cut from chunks the runtime keeps (`scripting/block_pool.zig`), so a warm script takes nothing from the host; they have a count of their own, below |
| the physics world | its **Zig** bookkeeping: the world struct, the collision filters, the entity↔body maps, the contact queues. **Not Jolt's C++ heap** — see the note below |
| the audio engine | its Zig side; miniaudio's device thread has its own C allocator and never appears |
| animation, particles, Spinner | they allocate nothing, and the number is how you know |

**Not counted**, on purpose:

- **anything outside the tick.** The window is exactly the timed window, so an op answering
  a question, the editor drawing a frame, the renderer taking a screenshot and a scene being
  loaded all go through the same allocator and none of them land in a frame's number. They
  are legitimate per-frame allocations of a *tool*, and mixing them in would make the number
  a measure of who was looking at the editor.
- **the file watcher.** Its thread allocates on its own schedule; the counter is a plain
  `u64`, and a number that depended on when the filesystem answered could not be the
  deterministic thing CI gates. It gets the unwrapped allocator.
- **the second Session a `replay` opens.** It is given the host's allocator and keeps its own
  counter, so reproducing a bug never moves the numbers of the session that asked for it.
- **Jolt's C++ heap** — every shape, body and broad-phase node Jolt's own `operator new`
  allocates. Its allocation hooks are **process-global**: `zphy.init` registers them once and
  Jolt reads them on every allocation for as long as any physics system exists, so they are
  backed by an allocator the physics module owns for the lifetime of the process
  (`physics/jolt_world.zig` → "Global Jolt state", docs/PHYSICS.md → "Memory"). They used to
  take whichever allocator created the *first* world, which is how Jolt's heap came to be on
  the frame counter — and, once `Session.allocator` became a wrapper living **inside** the
  Session, a use-after-free waiting for a second long-lived Session. `globalAcquire` now takes
  no allocator at all. So Jolt's heap is **process-wide, not per Session**, and no report
  attributes it to anyone; what the counter still sees from physics is the engine's own Zig
  bookkeeping, which is what a regression in *our* code would move. Attributing Jolt's heap per
  world would mean a per-world hook, which Jolt's C API does not have (`JPC_RegisterCustomAllocator`
  is global and takes no context pointer) — it would take a hook that looked up "the world being
  stepped" in a module global, i.e. reintroducing global mutable state to measure it.
  Box2D is not in this story at all: the 2D backend never calls `b2SetAllocator`, so Box2D's C
  heap is plain `malloc` and has never appeared in a count.

**What the templates actually measure** (600 headless frames each, on the pinned build):

| template | allocations per frame | where they come from |
| --- | --- | --- |
| `empty` | **0.0** | nothing allocates, on any frame |
| `sandbox3d` | 0.0 | a few while the bodies are built and settle; its tables are 0.3 script blocks a frame |
| `top_down_2d` | 0.1 | chunks while the scripts' memory grows; its tables are 97.0 script blocks a frame |
| `platformer` | 0.2 | the same; its tables are 376.3 script blocks a frame |

So **the engine's own systems allocate nothing per frame**, and neither does a warm script.
What a game's code does build is tables: `self:get("Transform").position` returns one and
`self:set("Transform", {…})` takes one, and in Lua a table is two or three blocks of memory
(`get("Transform")` is 11). Until 2026-12-13 each of those blocks was an allocation of the
host's, 369 a frame in the platformer. Now Lua's blocks of up to 1 KiB are cut from 16 KiB
chunks the script runtime keeps and hands out again (`scripting/block_pool.zig`), so the
host is asked only while a script's memory is still growing.

**The tables are still counted**: `script_blocks_per_frame` (the `script mem` line of `bench`,
`Session.timings`, `get_timings`, the baseline) is how many blocks Lua was handed per frame,
pooled or not. Game logic here *is* Lua, and a script that starts building four thousand
tables a frame is garbage the collector has to clear; this is the number that catches it, and
the bench gate compares it exactly like the allocations. A baseline recorded before the count
existed has no such field, and then it isn't compared.

The mean is what the report prints and what the baseline stores; `SystemTimings.
worst_frame_allocations` is the stronger statement, because the **first** frame of any run
loads every script and builds every physics body. A steady state of zero and a mean of zero
are different claims, and the tests assert the first.

### Counts gate; the clock informs

`bench` reports two kinds of number and `--compare` treats them differently, because they
are different kinds of fact.

**Counts** — allocations and script blocks per frame, draw calls — are produced by the simulation
(above: what is counted). They do not depend on the clock — three runs of the platformer print the
same script blocks to the last digit — so they gate **everywhere**: draw calls exactly, allocations
and script blocks within half a block a frame (`bench.allocation_margin`; a block grown in place in one build is
moved, and counted, in another). One more allocation per frame than the baseline recorded
is a regression on a workstation and on the noisiest shared runner alike. A system, or a script,
that starts allocating in the hot loop is exactly the regression worth catching
automatically, and it is caught by a number that cannot flake.

**Timings** are wall clock, and a wall clock is only evidence on a machine that is not
sharing its cores. `--compare` fails on them where `bench.timingTrust()` says the clock can
be trusted (a developer's machine) and prints them as information anywhere else — the same
rule, and the same environment variables, as `t.expect_frame_ms`.

A timing has to clear **three** floors before its ratio is allowed to mean anything, and all
three exist because of a real false positive:

| Floor | Value | Why |
| --- | --- | --- |
| ratio | 20 % | the regression itself |
| absolute | 0.05 ms | at 20 µs a frame, the clock's jitter is bigger than the budget |
| relative | 2 % of the baseline **frame** | a system that is 0.8 % of the work cannot matter however large its ratio looks — this is what makes the rule travel between a 0.5 ms frame and a 6.5 ms one |
| delta | 0.1 ms | doubling 20 µs is still 20 µs |

> **The false positive these were written from.** CI run 33841167102, ubuntu-latest: a
> baseline of 6.459 ms/frame with physics at 0.051 ms, then a second run moments later, on
> identical code, of 8.068 ms/frame with physics at 0.064 ms. The old rule saw physics
> clear a flat 0.05 ms floor by 1 µs and then move 26 %, and failed the build — on a machine
> whose *whole frame* had moved 25 % between the two samples. The relative floor
> (0.02 × 6.459 = 0.129 ms) now excludes physics from consideration entirely, the delta
> floor excludes it again at 13 µs, and on CI the frame's own 25 % is printed rather than
> asserted. `bench_tests.zig` pins those exact numbers.

**A unit test follows the same rule.** It checks what happened, not how fast: that the editor's
frames go on while git works is counted while a hook the test controls holds git, never read off
a frame's duration; that a call returns while a server stalls is checked while the server still
holds the connection. An agent CLI's stand-in that must not be waited on does nothing until the
test writes the `go` file it waits for, so a call that waited on it would never return and the
suite's hang guard names it; that nothing it started lives on is read after that release, once
its pipes have ended, from the `survived` file a survivor writes. A wait is patience, not a limit: a minute or more, because a passing test
stops at its answer and a busy runner can take seconds where an idle one takes milliseconds. A
speed that must stay checked is asserted only where `bench.clockVerdict()` trusts the clock (not
on CI, not under `ZIGAME_BUSY`), and printed everywhere else. Any other bound on a time is ten
times or more what a busy machine took, so only a bug crosses it: a machine busy with other work
that no variable names is as likely as one that says so. A test that waits on another thread (a
worker's build, a socket's, a stand-in model's turn, a thread it let go of) waits for that event
itself, with no deadline: not a time, and not a number of frames, which is a clock too. A frame on
a busy software adapter can take over a minute; the hang stop names a wait that never ends. Such a
wait is a `Patience` (`harness/patience.zig`), which prints a line each minute naming what it still
waits for, and it fails at once when its event can no longer come: the stand-in exited, or the call
ended without it.

**A baseline recorded from different content is not compared at all.** If the entity count
differs from the baseline's, `--compare` says so and skips the timing comparison rather than
answering a question it cannot answer; re-record it with `--write-baseline`.

### The stack a call takes

In a Debug build a value that is handed on by value has a place of its own in every function on its
way. A big one that is made in one function and returned through three more takes its size many
times over: the editor's two panes are half a megabyte, and opening them took 12 MB. A program's
first thread has 16 MB, and what else lies on it depends on which test of the process came first. So
such an overflow comes by chance, and it ends the whole test program where a failure would name one
test. The engine's tests get 32 MB (`build.zig`), because the measurement below paints 16 of them. No
test needs more than 9 MB of its own: 8.9 on Windows and 7.5 on Linux, for the lanes' views, merging and
the fixtures that still keep a `PreviewPane` by value.

What is big is therefore made where it stays, on the heap: `ui_dump.Scene.create`, `Shell.init` and
`PreviewPane.initInPlace` fill their own place with `self.* = .{ … }`, where `self.* = try T.init(…)`
makes the value on the stack first. A fixture keeps the pointer (`scene: *ui_dump.Scene`), never the
scene itself. A test holds the number:

```zig
const bytes = try stack_depth.of(16 * 1024 * 1024, session, struct {
    fn open(live: *Session) !void { … }
}.open);
```

`harness/stack_depth.zig` paints the stack below the caller, runs the call and answers how many bytes
it wrote into. The room it paints (16 MB here) has to be deeper than the call can go. "The editor
opens in a small part of a program's stack" (`src/editor/ui_dump_tests.zig`) holds the editor's panes,
a sheet and the shell to 4 MB.

### What a piece of work leaves open

A file, a pipe or a folder that is never closed fails nothing until there are too many of them: a
program that a Mac's Finder started may have 256 open, one of a Linux desktop 1,024, and zigame asks
for 4,096. So work that opens something is done a few times over, and what is open is counted:

```zig
try open_files.expectNoneKept(8, session, struct {
    fn importAgain(live: *Session) !void { … }
}.importAgain);
```

`harness/open_files.zig` counts every file, folder, pipe and socket this program has open, on Windows
everything it has a handle to. The first time is left out, since some files are opened once and kept.

### The perf monitor

The editor's **perf overlay** (its **Frames** page) and the numbers under `get_perf`'s report
read one thing: `Session.perf`, a `harness/perf.zig` monitor the tick hands every stepped
frame to — each system's slice, the tick's own length, the render the host billed to the
frame, the allocations, and the script instance whose calls cost the most. It keeps the
last 120 frames in a fixed ring, so a frame of it allocates nothing, and it holds each one
against the project's **budget** (`project.json` → `"perf": {"budget_ms": 16.6}`,
docs/PROJECT_FORMAT.md → "Performance budget"; `zigame perf <dir> ls|set`, the
`get_perf_settings` / `set_perf_settings` tools, the overlay's 30 / 60 / 120 Hz buttons).

⚠ **It times the GAME, not the editor around it.** When the editor is slow and `get_perf`
is not, read the editor's five-second frame line (the `logs` tool): `ui … (chat …, preview
…) · tick · render · events · present · waiting`, milliseconds a frame per part of the
editor's loop (`editor/frame_phases.zig`).

**A frame's cost is the tick plus the render.** The render runs outside the tick, so the
hosts time it on the session's clock — the editor's preview in `PreviewPane.renderScene`,
`zigame run` around its `renderFrame` — and hand it over with `Session.noteRender`, which
bills it to the frame that is open, or without one to the next the tick closes
(`SystemTimings.addRender`, the `render` bucket every report already had). **Only while
playing**: a stopped or paused editor renders every display frame and ticks none, and those
renders would otherwise all land on the first frame after Play. It is the render's CPU time —
encoding and submitting the frame — not the GPU's execution, which runs asynchronously and is
`get_perf`'s `gpu` ("GPU time, pass by pass"). `noteRender` also keeps the renderer's draw calls
(one per mesh draw, sprite run and particle-emitter run) and triangles. The tick's length is the whole step: from before the motion record copies the
world (a window host draws between steps, docs/RENDERING.md → "Smooth motion") to after it
copies it again, the NaN walk included (`frame_steps_tests.zig`; until 2026-12-08 both
copies of a 100,000-sprite world went untimed).

**In the game window a frame is a picture, not a step.** `zigame run` runs as many fixed
steps a frame as real time owes, and hands the monitor the frame between two pictures:
`Session.beginHostFrame` before its steps folds every step's sample into one, and
`Session.endHostFrame` closes it with the window's own measure of the frame (its input, its
steps, its draw and its present, not the wait for a swapchain image) and of its render. Four
5 ms steps in a frame are one 20 ms frame, over a 16.6 ms budget; a 100,000-sprite game read
"38 ms a frame" while its pictures came 400 ms apart, because the monitor judged each step
(`frame_steps_tests.zig`). The editor does the same for its preview (`PreviewPane.advanceFrame` and
`drawFrame`): a frame is the steps the game was owed, with a level they loaded, and the picture of
them. The rest of the editor's window is not in it. At ten pictures a second the 10 min page so has the
picture and six steps in each frame, as long as a person waits for it. The Why page asks what a picture
takes at the game's budget, with the one step it owes at 60 a second.

**A single hitch is not a warning**. The monitor looks at the last **60** frames and
raises a warning when **45** of them are over the budget; then it is **latched** and says
nothing more until the window is back to **15** or fewer. So a scene load, a spawn wave,
thirty slow frames in a row or a busy machine's jitter never warn, a real problem warns
within a second, and a script that is slow for ten minutes is ONE warning. A frame that is over
only because other programs had the processor does not count ("On a busy computer").

**The warning names who did it.** The monitor picks the system with the most time in the
window's over-budget frames; the Session asks the world who is behind it
(`ops/perf_ops.zig`):

| System | Named |
| --- | --- |
| `scripts` | the entity whose script cost the most, summed over those frames, with the script's path — every Lua call (`on_update`, a timer, a listener, a coroutine) is timed per instance (`ScriptRuntime.slowest`) |
| `particles` | the emitter with the most live particles |
| `physics` | how many rigid bodies (no one body is "the slow one" in a broad phase), and how much of the time went to navigation, which walks in the same lap |
| `render` | the entity whose meshes had the most triangles in the last render (`WorldRenderer.frameStats`), with the frame's triangles and draw calls |
| `animation` | how many animators |
| `ui` | the screen in front |

A warning is logged once (`perf: scripts went over the 16.6 ms budget on 45 of the last 60
frames (20.0 ms a frame, scripts 20.0 ms) — Tower · scripts/slow.lua · 20.0 ms a frame`),
kept for `get_perf` until the next Stop or scene load (its short answer has the newest that fit into it,
and how many `older_warnings` there are, and of many passes the dearest and how many `cheaper_passes`;
`detail` has them all), and turned into ONE chat card by the
editor. It is deliberately **not** an event in the trace: the trace is the deterministic
record a replay and a play test compare, and a wall clock is not. `bench` and `run_tests`
switch the monitor off while they measure, so neither fills the overlay nor leaves a
warning behind.

**Tests set the clock.** `Session.setPerfClock` points the frame clock, the system laps and
every script's own timing at a `bench.Clock.virtual`. The ones in
`ops/perf_ops_tests.zig`, `editor/perf_overlay_tests.zig` and
`editor/gate13_perf_tests.zig` read `ScriptRuntime.instructions_total` — the Lua the
session has run, counted by the instruction hook — at 50 ns an instruction: a script that
loops 200 000 times costs 20 ms, everything else costs nothing, and "the budget is crossed
on frame 44, one warning, naming `Tower`" is the same number on every machine. Those tests
assert exactly that — a slow script's entity and not its neighbours', a steady scene
silent for 600 frames, a single 100 ms hitch silent — plus that `get_perf` answers the
very numbers `Session.timings` holds.

**Memory** is two numbers. The session's **heap** is `bench.CountingAllocator.live_bytes`:
what the session's allocator has handed out and not taken back — the world, Lua's heap, the
physics and audio engines' Zig side — and its peak, under the same "What is counted" rules
(not Jolt's C++ heap, not miniaudio's device thread, not the GPU). The **memory budget**
(`perf.memory_budget_mb`, docs/PROJECT_FORMAT.md → "Performance budget") is held
against `perf_ops.memoryUsage`, five categories that do include what the heap cannot see:

| Category | What | Where it comes from |
| --- | --- | --- |
| GPU textures | every texture the renderer's asset cache holds, with the mip levels of it that are there | `WorldRenderer.gpuMemory`, re-summed only when the cache changed, reported with each render through `noteRender` |
| meshes | every vertex and index buffer: the primitives built and every model's | the same |
| ECS | every component store, the names, the hierarchy, liveness and root order, **by capacity** | `World.storageBytes` |
| Lua heap | the one Lua state every script shares | the sandbox limiter's `used` |
| audio | decoded clips, each ONCE however many sources play it; a stream counts nothing | `AudioEngine.memoryBytes` |

**How the textures stand** is `textures` in `get_perf` and in `bench`'s JSON, as of the last render
(null in a host that draws nothing; docs/ASSETS.md → "Streamed textures"):

| Field | What |
| --- | --- |
| `blocks` | `bc`: a material's pictures are compressed; `none` in a browser and on a card without them |
| `streaming` | whether levels come and go; false holds every texture whole |
| `budget_bytes`, `held_bytes` | what textures may take, and what they do |
| `streamed`, `wanted_bytes` | the textures whose levels come and go, and what those levels take that the draws ask for, behind the camera too |
| `fixed_bytes` | what of the budget is not for those: the other textures, and a sixteenth (64 MB at most) that stays free. With `wanted_bytes` over the budget, levels go where others come |
| `blurred`, `short_bytes` | textures on the screen with fewer levels than it asks for right now, and what of those levels there is no room for |
| `loading`, `loading_bytes` | larger levels on their way |
| `raised`, `lowered` | how often a texture got larger levels and gave some back, since the start |

`blurred` that stays over 0 with `short_bytes` at 0 is a slow disk; with `short_bytes` over 0 the
budget is too small for what is on the screen.

Every stepped frame's sample carries the split; the monitor applies the frame budget's rule
to it with a latch of its own — 45 of the last 60 frames over the memory budget is ONE
warning naming the category holding the most, `get_perf` answers `memory`,
`memory_budget_bytes` and `memory_over_budget_frames`, and a slow AND big game warns once
about each (`perf_tests.zig`, `perf_ops_tests.zig`). What is in each of them, file by file, is
"What holds the memory?" above.

### The pacing line

The perf monitor times the work of a frame; it cannot say whether the frames that work made
reached the screen **evenly**. A window host — the editor and `zigame run` — logs that every
five seconds, and `zigame run` for the whole run when it ends (`harness/pacing.zig`;
docs/RENDERING.md → "Smooth motion" has the format): the interval
between frames (mean, p50, p95, p99, worst), how many frames ran 0, 1, 2 and 3+ fixed steps, how
much simulated time each playing frame moved the picture on (its p5 / p50 / p95, and the frames
more than a quarter step away from the mean interval), and the worst frame split into the
host's parts. A game that "feels laggy at 60 fps" reads as frames that ran 0 or 2 steps and a
shown advance of 0 or 33 ms; an even one as one step a frame and a shown advance at the refresh
period. Muted runs are representative: the same run with the mixer on the null device
(`ZIGAME_AUDIO=null`) reads the same. A game window whose steps cost more than the time they
simulate drops what it cannot afford (docs/RENDERING.md → "Smooth motion"), and its line says
so after the step counts: `3 dropped (the steps cost more than the time they simulate: the
game ran slow)`.

## Guards

Three failures no assertion catches, turned into events instead of silence.

- **A runaway script.** The Lua instruction hook (`scripting/runtime.zig`,
  `Options.instruction_limit`, 5 M per call) aborts an infinite loop inside the enclosing
  `pcall`: it becomes a normal script error, recorded as a `script_error` event with the
  file and line, and the offending instance is skipped from then on. The engine keeps
  running; the frame does not hang.
- **A NaN or an infinity in the world.** One bad divide turns a position into NaN, the
  renderer draws nothing, physics goes quiet, and every later assertion fails for the wrong
  reason. The Session walks every float field of every component every 30 frames and emits a
  `nan_guard` event naming the entity, the component, the field and the lane
  (`Transform.position.y is not a number`). It is reported **once** per run of bad values,
  not once per scan. When several values are bad it names the lowest entity id, and its first
  component in registry order. The walk sweeps each component store once (a lookup per kind of
  component, a read per component); it used to ask every entity for every one of the 94 kinds,
  a hash lookup each (`guards_tests.zig` holds it to 2,000 reads and at most 94 lookups for 1,000
  sprites; it made 94,000 lookups before).
- **A headless run that never ends.** Each test case runs under a wall-clock watchdog
  (60 s by default), so CI reports "the platformer test ran for 60 s without finishing"
  instead of timing out with no output. What a picture waited for the graphics driver to compile its
  shaders is not counted (`Renderer.VTable.compileNs`): that is no time of the game's, and on a
  Windows PC without a Vulkan driver, as CI's are, Direct3D 12's compiler works through every call of a
  shader: a game with large shaders of its own can wait more than a minute for it.

## In the editor

Everything above is also a click, because the tenet says so (a click, a CLI
command and an MCP tool over one `ops` function). 
 in one table:

| In the editor | Runs | Same as |
| --- | --- | --- |
| `/test [filter]` in the chat | `ops.runTests` | `zigame test . --filter X`, the `run_tests` tool |
| a failing case's **Fix it** | one agent turn carrying the assertion, the frame and the event tail | what a script-error card sends |
| a failing case's **Select `<name>`** | the shared `context.Selection` | clicking the entity in the preview |
| `/events [kind]` | `ops.events` | `zigame events . --kind K`, the `events` tool |
| **Record** on the tool bar (`Ctrl+Shift+R`) | writes `replays/<timestamp>.replay`, and what its frames took beside it (`.replay.perf.json`, "The last ten minutes") | `zigame run . --record out.replay` |
| a recording card's **Replay** | `ops.replay` in a second session — the live world untouched | `zigame run . --replay <file>`, the `replay` tool |
| `/replays` in the chat | `ops.listReplays`: every recording as a card with **Replay** | `zigame replay . ls`, the `list_replays` tool |
| **Step** / **Speed** on the tool bar, the time menu (`Ctrl+.`, `Ctrl+Shift+,` `.`, `Ctrl+F5`, `Ctrl+Shift+F5`) | `step`, `set_time_controls`, `play_from_here`, `restart_from_checkpoint` | the four tools ("Time controls" above) |
| **Snapshot** / **Load snapshot** (`Ctrl+Shift+S`; stopped, Load is **Play from a snapshot**) | `ops.snapshot` / `ops.loadSnapshot` (stopped: Play, then the load) | `zigame snapshot .`, the two tools |
| the perf line in the status strip | reads `Session.timings` | what `zigame bench` reports |
| the **perf overlay** (tool bar chip, `F3`) | reads `Session.perf` and `Session.timings` | the `get_perf` tool |
| its **Views** page | `ops.debugView`: the picture in the colours of what it costs | `zigame screenshot . --view overdraw`, `set_debug_draw`'s `view` |
| a perf warning card's **Select** / **Fix it** | the shared selection / one agent turn with the warning | a script error card's |

Three things worth knowing, because they are the difference between a recording that
reproduces and one that does not:

- **Record starts a fresh Play.** A replay run loads the scene and steps from frame 0, so a
  recording that began in the middle of a session would replay against a world that never
  existed. Pressing Record therefore stops and re-plays first (a real Stop, so anything
  tuned while playing is still offered back by the Keep card), and the rows are numbered
  from that moment.
- **A digest lands every 60 frames**, plus a closing one — and the closing one only while
  the world is still the played one. Finished after Stop (the world has been restored from
  the play snapshot), the file keeps the last periodic checkpoint instead, because a digest
  of the edit-mode scene would fail every replay of a perfectly deterministic session.
- **What is recorded is what the game was fed**, not what the keyboard did: keys pressed
  while the chat composer had focus never reached the game, and they are not in the file.
  Both hosts record pointer coordinates, mouse buttons and controller axes through the
  same change tracker. Initial screens and viewport resizes are preserved, so a menu click
  replays against the layout the player saw. Every row on a frame is processed, including
  frames carrying more than sixteen input changes and a digest.

Input the **agent** injects through `inject_input` is folded into the recording too, on
the frame it was injected on: both paths write absolute `Session.frame` numbers into
`Session.recorder`, and Stop resets that counter, so the two agree by construction (see
"Frame numbering" above). A recording is what the game was fed, whoever fed it.

## The UI dump and lint

The `visual quality:` regression group covers floor picking versus empty sky, clearing
selection during a drag, byte-identical clean pixels after deselecting on the reused
preview target, independent gizmo edge coverage, continuous rotation-ring joins and
overlay texture lifetime through 40 resizes. Render fixtures at 1.0 and 1.75 scale are
written to `.zig-cache/ui-review/gizmo-*.png`; the close-shadow fixture is
`shadow-quality.png`. Its 640-square top-down view checks contact and the 10–90% edge
transition numerically. Shadow matrix tests also require whole-texel movement in world
space. These GPU checks complement the editor layout lint; they do not replace it.

The `background deselection:` group reproduces the top-down center-cube report:
click Player, then gray floor pixels just outside the cube and farther away,
requiring empty selection, empty gizmo geometry and byte-identical pre-selection
pixels at 100% and 175%.
It also covers the object-list selection path for Ground, floor placement rays,
and a Ctrl-click that must toggle selection instead of being consumed as a box drag.
The rendered result is `.zig-cache/ui-review/background-deselected.png`.

The `arrow outline:` group measures the coloured arrowhead's distance from all three
outer edges, then checks dark tip pixels and an uninterrupted coloured shaft/head
join on the GPU at 100% and 175%, with game post-processing disabled. It catches the
old shared-tip triangles whose outline shrank to zero. Rendered fixtures are
`.zig-cache/ui-review/arrow-outline@1.00.png` and `arrow-outline@1.75.png`.

The editor's own layout is measured, not photographed. `dvui.debug.captureFrame` records
every widget of one frame — id, parent, source file and line, margin/border/content/
background rects, the text it draws, gravity, expand, colours, focus, visibility — and
`src/editor/ui_dump.zig` turns that into a tree a person or an agent reads, augmented with
what dvui's capture leaves out (the min size, the tags, a call site's measured text box).
`src/editor/ui_lint.zig` is ten pure rules over it.

**Why it exists.** A screenshot says "this looks off"; a dump says *which widget, at which
source line, is 6.5 px too far left*. It is also two orders of magnitude cheaper to read.
The rule for anyone working on editor UI: **dump and lint before and after, and screenshot
only for the things a number cannot show** (colour, glow, a font's weight).

```bash
zigame ui dump <project> [--pane shell|chat|preview|drawer|welcome|tour|views|graph] [--scale 1|1.75|2] [--ui-scale 0.8-2] [--theme standard|high-contrast] [--state rest|hover] [--live] [--format tree|json]
zigame ui lint <project> [--pane …] [--scale …] [--ui-scale …] [--theme …] [--state …] [--live] [--baseline <file>] [--json]
zigame ui shots <project> [--pane …] [--scale …] [--ui-scale …] [--theme …] [--live] [--out dir]  # a PNG per pane
```

**`--ui-scale`** is the person's interface size on top of the display (Settings →
Accessibility): dvui's `Window.content_scale`, which the
harness folds into its natural scale the way `Window.begin` does (`Harness.naturalScale`).
Unlike `--scale` it does NOT keep the logical window: the person's window is the same number
of physical pixels, so a bigger interface is a SMALLER logical editor — 1400 × 860 at 150 %
is 933 × 573 — and that is what has to still lay out. The chat keeps its 320-pixel minimum
there as it does in the shell (`ui_dump.Scene` applies `Shell.clampRatio`, which it did not
once: at 150 % the unclamped scene drew a 280-pixel chat and reported two
`elided` findings no real window has). **`--theme high-contrast`** draws the panes in the
high-contrast palette (`theme_dvui.high_contrast_tokens`).

**`--state hover`** parks the pointer in the middle of the preview before the frame is
measured, which is what puts the chips into their hover state and what a tooltip needs. It
mattered more when the toolbar was drawn only while the pointer was over the picture — a
resting dump had fourteen widgets in it and nothing to say about the buttons a person
spends the session looking at, and `hover` measured 13 findings at scale 1 that `rest`
could not see. The bar is a row of the pane since 2026-09-06 and is
in both states.

**A GAME's screens are measured the same way, by the same rules.** `ui_lint.zig` is pure —
a flat list of rectangles in, findings out — so the layout pass behind a game's screens
(`src/ui/layout.zig`) feeds it the same `Frame` the editor's dvui capture does, and four of
the ten rules run over it: `contained`, `overlap`, `clipped` and `hit_target`. The door is
`zigame screen <dir> layout [name] [--size WxH] [--json]` and the `screen_layout` op; the
other six rules are about the editor's own property grid and are skipped by name
(`src/ui/dump.zig` says which and why). A screen that is not up is loaded into a scratch
world and measured cold, so a game-over screen is checkable at 800×600 without showing it
to the player. ⚠ Words are judged by the lines the layout put them in, and it measures those
with the font itself, with a window or without one. What is wrong in every row of a list is
one finding, for the row where it is worst ("in row 2 and 17 more"); a row half out of its
list, or a page scrolled under its panel, is no fault, only what sticks out the way it does
not scroll. `zigame screen <dir> check` looks at all of a game's screens that way, in every
window and language and with a pad, and says what to write (docs/UI.md → "Checking every
screen").

**`--baseline <file>`** takes a `tests/ui/lint-baseline.json`-shaped file of findings that
are somebody ELSE's to fix — in this repository, the design system's, which arrives by a
package hash rather than by an edit here. What the file lists is printed apart, under "not
in this repo", and does not fail the run; anything else does. With no `--pane` or `--scale`
it measures EVERY pane at every scale, because "is the editor's own layout clean" is a
question about all of them — and at the interface sizes the ratchet measures on top of a
display (`ui_dump.sized_runs`: 1.0 × 1.5 and 1.75 × 1.25), keyed `<pane>@<scale>x<size>`:

```bash
zigame ui lint . --baseline tests/ui/lint-baseline.json   # exit 0 when only the DS is left
```

**The game's picture in a fixture or a screenshot.** The harness draws the preview as
"preparing preview…" unless asked for the scene: fine for measuring a layout, useless for a
surface that sits OVER the picture or for a screenshot of something that happens in it (a
popover over it, a camera that moved). Asked, it renders the scene every frame through
`PreviewPane.renderScene`, the call the running editor makes (`Shell.renderPreview`), on the
run's fixed clock with one `Session.advance` a frame, so two runs on one machine draw the same
picture. A test that draws a `ui_dump.Scene` sets `scene.live_preview = true` and settles past
the preview's 0.12 s resize debounce (`Run.settle_frames` is enough) before reading pixels; a
`ui_dump.Run` takes `.live_preview = true` in its options; a screenshot from the terminal is
`zigame ui shots <project> --pane shell --scale 1 --live --out <dir>`. A dump or a lint of such a
frame is the editor's: the game's own HUD, a dvui window of its own, is not in it. `ui_shots_tests.zig`
checks both halves (the sandbox's sky and ground in the picture's rect with it, the dark
placeholder without) and writes them to `.zig-cache/ui-review/preview-live@1.00.png` and
`preview-placeholder@1.00.png`. `tests/ui/drawer_live@1.75.png` is the one recorded fixture
that uses it: the glass drawer over the sandbox scene, with the tool bar's row above it and the
game's own `Sandbox` HUD label in the picture's top-left corner where the bar used to be.
**`live_preview_2d`** is the same render from the GAME's camera, which is what a 2-D
project is about — `chrome_tests.zig` renders the top-down template through it and counts
the amber pixels of `Pickups: 0 / 3` in the corner `gpu/hud.zig` puts it in, so "the editor
does not cover the game's HUD" is a measurement and not a look. Since the blur went on it is also the only fixture that shows a REAL
backdrop — the ground plane's horizon runs straight through the drawer and the sphere's
shadow shows under it — so it is the picture to look at when asking "is the glass actually
glass".

**The welcome sheet is a pane too** (`--pane welcome`, 2026-09-06): the window before any
project is open, drawn on its own rather than as a subtree of the two-pane frame
(`ui_dump.WelcomeScene`). ⚠ It is **sandboxed** — pointed at a recent-project file that
cannot exist, given a fixed `~/zigame` Location, a fixed version (`WelcomeScene.fixed_version`,
so a release's bump never moves a picture) and a fixed home `~` stands for
(`WelcomeScene.fixed_home`, longer than any line the sheet has room for) — because the real
sheet reads this user's recent list and this machine's home directory, and a fixture of that
is a picture of one developer's desktop, or of a test runner's own long home. `tests/ui/welcome@1.00.png` and `welcome@1.75.png` are its
fixtures; the lint over it was 3 `clipped` + 2 `elided` + 8 `grid` + 16 `snapped` the day it
was added and is **0 at 1.0, 1.75 and 2.0** now.

**So is the first-launch tour** (`--pane tour`, 2026-09-26): the shell drawn exactly as for
`--pane shell` with the tour started on its first step, and the dump is the bubble's own
subtree (`tour.zig`), so `tour@1.00` and `tour@1.75` are in the ratchet and have fixtures
like every pane. **Every other step is measured by `editor/tour_pane_tests.zig`**, from the rows of
`tour_steps.zig`: in a 1280 x 720 window and in the smallest one, at 1.0 and 1.75, the control it
names is on screen with enough of it to press or to read, the bubble is in the window and off that
control, and it lints clean. A new step is one row, measured as soon as it is written. The sheet
`/features`, in the smallest window with every row open (`features_sheet_tests.zig`), the help menu
(`help_menu_tests.zig`), each offer over the chat box (`tip_line_tests.zig`) and "New in 1.1"
(`whats_new_tests.zig`) are measured the same way. `ZIGAME_TOUR_SHOTS=<folder>` writes all of them as
pictures.

**And so are the lane views** (`--pane views`, 2026-12-10): the preview with three pretend
lanes (`lane_views_demo.uiDumpViews`: one at work, one done, one waiting for the person),
so the grid, its label rows and its pictures are measured with no worker running. Their
frames go through real rings, where a live editor's go, stamped so they never look stale,
and the dump is the grid's own subtree (`lane_views.zig`, from its outer box down, the main
view's cell included). `views@1.00` and `views@1.75` are in the ratchet and have fixtures.
The behaviour is `editor/lane_views_tests.zig` (filter `lane_views:`, which also runs the
grid's numbers and the worker's control lines): pretend workers writing known frames, a
frame's age at read under two frames at 30 fps, the keys, each view's own camera, the `⋯`
menu, Start again, and Play opening the picked copy through a fake launcher.

**And the state graph sheet** (`--pane graph`): the shell with the sheet open on a machine
made by hand (`state_graph_demo.zig`: eight states on the Animator and an `Arms` layer,
caught 40 % of the way from Idle to Walk with an attack on the arms), so its boxes
(`state-graph.node.<n>`), pills (`state-graph.label.<n>`) and band are measured with no
project, model or play behind them. The dump is the sheet's own subtree
(`state_graph_sheet.zig`); `graph@1.00` and `graph@1.75` are in the ratchet and have
fixtures. The layout itself is `editor/state_graph_layout_tests.zig` (filter `state_graph:`,
which also runs the live highlight under `Session.advance`, the inspector's button and the
PNG door): no box, pill or arrow crosses another over 3,000 random machines, adding a state
leaves every other in its column, and every arrow leaves and enters a box's side.

In the editor, `/ui-dump` in the chat writes `.zigame/ui/frame-<n>.tree` and `.json` for
the live window **at the real display scale** — the one thing a headless dump cannot
produce. In a test, `harness.dumpUi(body, writer, .tree)` and `harness.lintUi(body,
allocator)` do the same over any pane the harness can draw.

### A line of the tree

```
 6       Box drawTreeRow@inspect_drawer.zig:1895 b=1054.00,98.50,333.00,22.00 c=1058.00,98.50,325.00,22.00 min=195.00,22.00 e=horizontal bg --v
 7        · drawKindIcon@inspect_drawer.zig:3372 b=1082.00,104.00,11.00,11.00 min=11.00,11.00 g=0.00,0.50 --v
 7        Label drawTreeRow@inspect_drawer.zig:1933 b=1095.00,98.50,191.00,22.00 c=1101.00,104.50,179.00,10.00 min=53.00,26.30 g=0.00,0.50 e=horizontal --v
```

| Field | Means |
| --- | --- |
| the leading number, then the indent | how deep in the tree |
| `Box` / `#tag` / `·` | dvui's `Options.name`, else the `dvui.tag`, else `·` for the unnamed (an icon is unnamed: `IconWidget` sets no name) |
| `fn@file:line` | the `@src()` of the CALL SITE — where to go and fix it |
| `m=x,y,w,h` | the rect the widget was GIVEN, margin included (dvui's `rect_margin`), LOGICAL; omitted when there is no margin |
| `b=x,y,w,h` | the border rect, LOGICAL pixels, two decimals |
| `c=…` | the content rect (what children get), omitted when it equals `b` |
| `min=w,h` | what the widget asked for this frame (dvui's `min_sizes`), omitted when it asked for nothing |
| `g=x,y` | gravity, omitted at the default `0,0` |
| `e=…` | expand, omitted at `none` |
| `bg` | draws a background |
| `fav` | focused / active / visible, `-` for each that is off |
| `"text"` | what the widget shows: a call site's `noteTextBox` (then `tw=`/`th=` follow), else what dvui saw it draw — a label's string, a text layout's runs (so a text entry's content or placeholder, on its text layout), an icon button's accessibility `label.text` |
| `px=a,b` | the font sizes its letters were DRAWN in (a label's font, each run of a text layout; up to four), LOGICAL — held to the type scale; `text_sizes` in the JSON |
| `one-line` | a label drawn through `theme_dvui.oneLine`: words that may end in "…" (a path, a name), which `ui_lint.wordsCut` leaves out unless they are a sentence or a button's caption; `"may_cut":true` in the JSON |
| `p=x,y,w,h` | the border rect in PHYSICAL pixels — printed only at scale ≠ 1, where it is the truth and `b` is derived |

The JSON form is dvui's own shape (nested, with `children`) plus `tag`, `text`, `min_size`,
the logical rects (`margin` — null only in a hand-written frame — `border`, `content`,
`background_rect`) and the depth. **The logical layout does not change with the scale** —
the window is 1400 × 860 LOGICAL at every scale, and the render target is that times the
scale — so a dump at 1.0 and a dump at 1.75 describe one layout on two pixel grids and can
be read side by side. The one difference is under a physical pixel: dvui rounds every
laid-out border rect to whole physical pixels under `snap_to_pixels` (since 2026-09-24), so
a box asked for at x = 10 logical starts on physical pixel 18 at 175 % (10.29 logical), not
on 17.5 (`ui_dump_tests.zig` → "at 1.75 the logical rects move by under a pixel…").

### The rules

Each is unit-tested in `ui_lint_tests.zig` with a passing and a failing synthetic dump, so
a rule is trustworthy before it is ever pointed at the editor. Everything is measured in
logical pixels with a **half-pixel** tolerance, except `snapped`.

| Rule | Severity | What it says |
| --- | --- | --- |
| `centred` | warning | the lone leaf child of a filled box, button or chip is in the middle of it, on both axes (the icon-with-no-`gravity_x` rule) |
| `elided` | error | a leaf asked for more room than it got, so what it draws is cut off |
| `clipped` | error | a widget that told us its text does not have room to draw it — **either axis**, one finding each |
| `column` | warning | inside one container, every STACKED row of COMPARABLE HEIGHT has its first value widget on one left edge; lanes with the same index share an x |
| `row_centre` | warning | a child of a horizontal row that does not fill it sits on the row's centre line |
| `hit_target` | error | a clickable widget is at least 24 logical px on both axes |
| `grid` | warning | the gap between two siblings is a multiple of 4 (a ≤ 1.5 px divider is exempt) |
| `contained` | error | a child's border rect is inside its parent's content rect — except a popup (a context or dropdown menu, a floating window), which dvui places against the window; what is inside a popup is still checked |
| `overlap` | error | two siblings of a row or a column do not share pixels |
| `snapped` | warning | at scale ≠ 1, an edge that gets drawn lands within 0.01 of a whole physical pixel |

**`column` only compares rows of the same KIND** (added 2026-09-05). "A container with two
or more children side by side" is also what the window's title bar is, and what a
`dvui.paned` is — so the shell's root read as a two-row grid and the rule asked the PREVIEW
PANE's left edge to line up with the wordmark's readout. The live `/ui-dump` at 175 % was the
only thing that could see it (`preview_pane.zig:524 column`), because a headless dump draws
no title bar. A grid's rows are within `ui_lint.row_height_ratio` (**3**) of one another's
height — loose enough for a two-line row beside a one-line one, tight enough to keep a 36 px
caption row and an 824 px pane apart — and `ui_lint_tests.zig` holds both sides: the shell's
shape reports nothing, and the same two rows made the same height report the misaligned lane
straight back.

Two things the rules cannot see, written down so a finding is read correctly (a third,
the MARGIN, was on this list until the 2026-09-24 pin: dvui's capture records each widget's
margin rect now, and `elided` reads the cut as `min_size - margin rect` instead of
estimating the margin off the vertical axis — a guess that called a dropdown with a
horizontal-only margin "8 px cut off" and under-reported a widget squeezed on both axes by
exactly its vertical squeeze; `ui_lint_tests.zig` holds both cases):

- **The glyphs.** The lint is pure arithmetic over a dump and has no font, so the one rule
  about text — `clipped` — works from a box the CALL SITE measured and wrote down
  (`ui_dump.noteTextBox(id, text, width, height)`; `noteText` records the string alone and
  leaves both at 0, which the rule skips per axis). It is therefore exactly as wide as the
  call sites that opt in, and silent everywhere else. dvui's capture now says WHAT every
  label and text layout shows, so every text is in the dump — but not how wide it is, so
  that text alone never makes a finding. The drawer's number fields
  (`inspect_drawer.textFieldEx`) are the first, because they are where it bit: the Spinner's
  Speed box rendered `45` as `4⁝` while every other rule called the layout perfect
  (`tests/ui/drawer_end@1.75.png`, 2026-09-05). `clipped` is the twin `elided` structurally
  cannot be — `elided` compares what a widget ASKED for with what it got, and a control that
  asks for a constant width is never elided however long its text.

  **Height counts too.** A line box is cut at the bottom as easily
  as at the right, and every rule here was about width: `C:\games\MyGame` needed 16.90
  logical px of line box and was given 14.30, so 2.60 px of every descender was gone and
  the layout measured perfect. The cause was in the design system, and worth knowing
  wherever a control's height is chosen: **dvui sizes a single-line `TextEntryWidget` with
  `defaults.min_sizeM(defaultMWidth, 1)` and then CAPS it** (`max_size_content =
  min_size_content`) — both before `options.override(opts)`, and `defaults` carries no font,
  so the box is measured in the **theme's body font** while the glyphs are drawn in the
  caller's. Fixed in dvui-ds `0c43a12`: `TextInput.inputOpts` states the box from its own
  font, with the vertical padding derived from the spec height rather than tabulated.
- **What is clickable** is what the dump can *identify* as clickable: a dvui `Button` or
  `TextEntry`, or a widget whose name or tag contains button/checkbox/chip/toggle/switch/
  radio/tab. A hand-rolled click region on a plain box is invisible to `hit_target` until
  someone gives it a `.name` or a `.tag` — which is a good reason to.

The margin and the text came in one dvui bump (dvui `rect_margin` + `label`, the fork's
`Debug.captureWidget`/`captureLabel`; test "a captured widget carries its margin rect and
the text it shows" there, "the dump carries each widget's margin rect and the text dvui saw
it draw" here). A text's WIDTH still comes from this side (`noteTextBox`), because a box
measured by the widget that draws the text is a better answer than one dvui could hand back.

**And there is a third gap no rule can close: text that is not cut off but WRAPS BADLY.**
The welcome sheet's template cards were 85 logical px wide on a 1280 px window at
175 %, and every description broke inside words ("a spinning cu / be", "PlayerControll /
er"). Nothing is clipped, nothing is elided, nothing is off the grid — the lint reported
zero findings on that sheet. Only the live drive saw it, and the fix carries its own unit
test instead of a rule: `welcome.templatesPerRow` keeps every card above a stated
`min_card_content_width` by laying the gallery out in as many rows as it needs
(`welcome_tests.zig` → "the template gallery gives every card room for a word").

**And a fourth: lines drawn ON TOP of each other.** dvui does not pack a child whose gravity
in its box's own direction is strictly between 0 and 1 — it places it like an overlay
(`BoxWidget.rectFor`) — so a vertical list of text layouts that each carry `gravity_y = 0.5`
(right for a line centred in a ROW) draws every line on one spot. `overlap` reads a pair that
overlaps entirely as a deliberate stack (`orientationOf` → `.stacked`), so the lint said
nothing about the `/publish` sheet's changelog, target reasons and warnings until the Signing
row's paragraphs made it visible. The fix carries its own geometry test
(`publish_sheet_tests.zig` → "… stack one under another": every child of a tagged list starts
below the one before it ends); `publish_sheet.noteLine` is the list line, `wrapped` the row's.

### The ratchet

`src/editor/ui_lint_gate_tests.zig` draws every pane at 1.0 and 1.75 over a sandbox3d
project, lints it, and compares the finding **classes** (rule + source file and line +
widget, with a count) against `tests/ui/lint-baseline.json`:

- a class that is not in the baseline, or is there fewer times → **the test fails** and
  prints the exact lines to add. Something got worse.
- a class the baseline has and the run no longer produces → **the test fails** and prints
  the exact lines to delete. Something was fixed, and the baseline has to record that it
  was, or it can be broken again for free.

So the file only shrinks, and "Green" is finished when it is
empty — which it is, **every pane at every scale, since 2026-09-24**: the last five findings
(dvui's dropdown in a property cell, `DropdownWidget.zig` 68 ×2 / 99 ×2, and a label+icon
button, `button.zig:559`, all `snapped` at drawer@1.75) were fractions no widget could round
for itself, and went when dvui started rounding the layout under `snap_to_pixels` (below). Re-seeding after a deliberate change is
`ZIGAME_UI_BASELINE=write ./tools/zig build test:all` — thirty seconds and a reviewable
diff; doing that without reading the diff is how a ratchet becomes a rubber stamp. The same
comparison from the command line is `zigame ui lint . --baseline tests/ui/lint-baseline.json`,
which exits 0 when only baselined findings are left and prints them apart under "not in this
repo". **A finding is keyed by its source line, so editing a pane above a
finding moves it**: expect to re-seed whenever you touch the top of `chat_pane.zig`, `preview_pane.zig` or
any of the drawer's files, and check the diff is only line numbers.

**A test never names a pane's file.** A test that filters widgets or lint findings by a pane's or the drawer's
source asks the owner helper — `chat_pane.ownsSourceFile`, `preview_pane.ownsSourceFile`,
`inspect_drawer.isOwnSource` (or `.source_files`) — because each pane is now many `chat_*.zig` /
`preview_*.zig` / `drawer_*.zig` files. A new split file joins that type's `source_files`.

**The interface sizes**: the ratchet also draws every pane at
**1.0 × 1.5** (933 × 573 logical) and **1.75 × 1.25** (natural scale 2.1875), keys
`shell@1.00x1.50` and `shell@1.75x1.25` and so on, and both are **0 findings in every pane**
— shell 274 and 290 widgets, chat 226, preview 45 and 61 (the bar folds into `⋯` at 605
logical), drawer 322, welcome 94 and 93. Neither key is in the baseline file, so any
finding there is new.

**The measurement now** (`sandbox3d`, 1400 x 860 logical, the 2026-09-24 pin): **0
findings in every pane — shell 279 widgets, chat 223, preview 53 (rest and `--state
hover`), drawer 288, welcome 93 — at 1.0, 1.75 and 2.0.** It was 5 at drawer@1.75 the day
before. Where the last fractions came from, and why no widget could round them: a
dropdown's height is its FONT's line box (23.4 physical px at 175 %), the property grid
centres it in a 28 px cell, and a label+icon button sat under text — each hands a fraction
to whatever is laid out after it. dvui now rounds every min size UP to whole physical pixels
and every laid-out widget's border rect to whole physical pixels (`WidgetData.snappedRect`),
so the fraction stops at the first widget it reaches (the fork's CLAUDE.md, and dvui-ds
AGENTS.md → "Where a `snapped` finding actually comes from").


Also **0 in the editor's own files at scale 2.0 and with `--state hover`, at every pane** —
`hover` is the only state that draws the preview's tool bar at all, so it is measured too.
The **live** `/ui-dump` at 175 % (maximised, 3864 x 2100, drawer open) sees **439 widgets and
3 findings**, all three the design system's (`DropdownWidget.zig` 68/99, `button.zig:526`).

It was **366 findings over 223 classes in 10 files** when the tool landed, 269 of them in `inspect_drawer.zig` (155), `chat_pane.zig` (100) and
`preview_pane.zig` (14); the ratchet went 366 → 75 with "Green", → 19 when the look was
applied, and → **13 lines / 15 findings** here (the two `chat_pane.zig` card heights are
fixed by `snappedCell`, and the ds's `pill.zig` lines went with the pin bump). What the
fixes were is in: a measured label column, one
left edge per card, equal lanes on snapped boundaries, rotation in degrees, one control
height, a cell that rounds a chat card's height, and `src/editor/layout.zig` for the grid.

Three things that measurement taught, worth knowing before reading a finding:

- **The harness draws the editor's own theme now.** `ds.tokens.current` is a process global
  that `src/game.zig` fills when the editor starts, and the pane harness filled nothing — so
  every pane test, every `zigame ui` command and every PNG fixture was drawn with the design
  system's DEFAULT radii, font sizes and icon scale: a layout, and a picture, of an editor
  nobody runs. `Harness.initOn` installs `theme_dvui.tokens` (and the derived dvui theme, for
  dvui's own menu items and dropdown labels).
- **`grid` and `snapped` are one rule seen from two sides.** A gap of 2 or 6 logical pixels is
  off the 4 px grid AND a fraction of a physical pixel at 175 %; the editor's gaps are
  4/8/12/16 and its own paddings go through `layout.snap`.
- **Parity matters as much as size.** A snapped child centred in a snapped row still lands on
  a half pixel unless the two share their parity: a 28 px row is 49 physical pixels at 175 %,
  so a centred icon has to be an ODD number of physical pixels (12 logical is 21 ✓, 14 is
  24.5 ✗). That is why the editor's icon scale is 12/16/20.

### The fixtures

**Three of them are not a pane but a SURFACE** (`ui_shots_tests.zig`):
`assets_sheet@1.75`, `preview_drop@1.75` (a file hovering: the accent frame and
the pill) and `drawer_import@1.75` (the Import-settings card at the top of the
property panel). They need a project with real assets in it, so they build one,
and each is **linted as well as photographed** — a new surface has to measure
right and look right, and both questions are asked of the same frame.

**One is a STATE rather than a surface**: `drawer_end@1.75` — the inspect drawer
with the Cube's three cards scrolled to their end (`drawer_scroll_tests.zig`,
which owns it because the tests that scroll the panel and the picture of the
result belong together). It shows the one thing that file's geometry cannot: that
the gap under the last card reads as a gap, in the surface's own colours.

`tests/ui/<pane>@<scale>.png` is each pane rendered headless and **cropped to that pane's
own rect** (an uncropped "chat" fixture would fail whenever the preview changed and say
nothing about the chat). They are compared and recorded as every picture is ("Pictures" below).

**A popover's or a menu's picture is that surface alone** (`blessPopover`: the agent picker,
the bug menu, the Speed menu), without a margin and with its round corners cleared. Beside
it is the pane it hangs over, and a chat that stands a line higher is no other picker.

Three things make them reproducible, and all three were paid for:

- **The harness clock is synthetic** (`Harness.fixed_clock`): dvui's own animations run on
  `Window.begin`'s timestamp, so with a real clock the same 25 frames land at a different
  point of every fade on a busier machine — 42 differing pixels, from nothing that moved — and
  a text field's caret, which blinks 500 ms on and 500 ms off, is on or off by the machine.
  `blessTagged` refuses a harness without it.
- **The fixture project has no git**, though the lint's does. A checkpoint row carries a
  commit sha and a relative time, neither of which is the same twice; the lint needs the
  strip (it is part of the layout), a picture cannot have it.
- **The harness installs the editor's theme** (`ds.init(theme_dvui.tokens)` in
  `Harness.initOn`). Without it a fixture is a picture of the design system's DEFAULT radii,
  font sizes and icon scale — an editor nobody runs. Every fixture was re-blessed when that
  landed, which is why the type in them is a size smaller than it used to be.

A machine with no headless GPU adapter skips both, like every other pane test.

`settings_accessibility@1.75` and `settings_accessibility_hc@1.75` (`appearance_tests.zig`)
are Settings → Appearance in each palette, linted as well as photographed. The first render of
them is how the crash-report switch was found drawn ON TOP of the bus sliders (a `gravity_y = 0.5` cell straight in a vertical list is placed like an
overlay; the "fourth gap" above), which no rule reported; the test that holds it now checks
that each row starts below the one before it.

`settings_pages_tests.zig` lints every page of Settings and its search, in a usual and a small window
at 1.0 and 1.75, with no words cut off, and with `ZIGAME_UI_SHOTS=1` leaves a picture of each in
`.zig-cache/ui-review/settings/`. In the smallest window it holds that every page keeps room for a
setting and that every word of it is whole, neither cut off nor broken inside
(`ui_lint.wordsCut`, `ui_lint.wordsBroken`), what is scrolled out of sight too. Opened at any
setting, as the search and the tour open it, a page shows that one from its first line, as much as
there is room for.

### The blur under a sheet

The editor builds every frame twice: a layout pass with no render target, where drawing does nothing,
then the pass that draws (`src/game.zig`). A harness that draws one pass can't see what goes wrong
between the two, so `sheet_blur_tests.zig` has an `Editor` that draws both, as the editor does
(`Harness.openSettle`, `ui_dump.Scene.pass`). It hangs a wall of thin bars in the scene and measures how
much of their detail is left in the margin beside each sheet: every `preview_sheets.Sheet`, with and
without an open scene, stopped and playing, beside the drawer, over the lanes, at 1.0 and 1.75. A blur
leaves almost none; a dim alone leaves more than half. Two scans keep a new sheet from missing it: every
sheet the pane draws is a `Sheet`, and every glass scene is opened by `glass_capture.zig`.

A blur is drawn again when the scene says it changed, once more when the view has settled, and four times
a second besides, for what nobody counts (an agent's edit before its checkpoint, a texture that arrives
late). The tests count how often a still view is, and compare each frame with the one before it: a frame
that draws the blur must look like one that doesn't, or the window flickers.

### Pictures

**No test asks a GPU for an exact picture**. Two GPUs run the same
shader and round its blends differently, which Vulkan, Metal and WebGPU all allow. So a test
about a picture does one of two things:

1. **Draws both sides itself**, on the same device in the same test, and compares those with
   `reference_picture.expectSame(one, other)`: a feature switched off against the feature absent,
   forty glass cubes in one draw against forty draws, a scene loaded at once against one loaded
   behind its frames. This is the first choice. It needs no file, and it says what it protects.
   ⚠ Not byte for byte: one GPU doesn't draw the same bytes twice either. An Apple M5 drew one
   scene again with 6 to 53 pixels of a 1080p or 4K frame up to 12 of 255 off, so an
   exact comparison fails there by chance. `expectSame` lets one pixel in 1024 differ, 64 at most,
   by 16 steps at most. It is tighter than the tolerance below on purpose: that one would let an
   effect that should be off tint the whole picture by eleven steps. Bytes stay bytes where they
   are the point: an encoder, a file, what a readback copies.
   A frame that comes to **the same draws another way** (kept, culled, hidden, not posed) is held to
   the bytes too, by `reference_picture.expectExact(device.repeats, one, other)`: there one draw a hair
   away is the fault looked for, and a Radeon, lavapipe and WARP draw the same draws to the same bytes
   every time. (Only the reflections in screen space of lavapipe come out a level apart in a few pixels when
   the GPU lays the draws out: the one test with those lets eight.) An Apple GPU doesn't draw the same
   bytes, so there it lets 96 pixels differ by 32 steps, and one in 50 by 2:
   in a small picture of dense meshes a quarter of the frames an M5 drew twice had a few pixels off, 27
   values at most and by 24 at most, and with something hidden a few come out another shade every time,
   58 values at most. A film with TAA takes each of them along, onto the pixels beside it and fainter
   with every frame. Never another surface.
   A Radeon with RDNA 3 repeats itself because the tests ask its driver to. Mesa's compiler leaves out a wait there
   (26.2.4 and 26.3.2 do), and while other programs use the card too, one frame in a hundred or so has a few pixels
   at the edge of a shadow in another shade. `driver_waits.zig` sets
   `ACO_DEBUG=force-waitdeps` in a process of tests unless it is set, and then none has. Mesa keeps no shaders on
   the disk while it is set. To see it without, set `ACO_DEBUG=none`, a word Mesa does not know, and start ten
   copies of a render test at once.
   Two *ways* of drawing one thing (a model's triangles in another order) go through
   `expectClose`, at the tolerance below: on the M5 1,422 to 1,441 of 230,400 pixels differ, by 19
   at most, and the count changes from run to run; on a Radeon none do.
2. **Compares with a recorded picture** at the one measured tolerance:
   `reference_picture.expect(.ui, "publish_sheet@1.75", shot.picture())`. `.ui` is `tests/ui/`
   (the editor's panes and sheets, a game's screens), `.render` is `tests/render/` (the
   renderer's scenes). There is one set, for every machine and every system.

The simulation's digests are another matter: they are computed on the CPU and stay exact on
every machine ("The state digest").

**To add a picture**, or to record a look you meant to change: call `expect` with a new name,
then run that test with `ZIGAME_UI_FIXTURES=write`, on any machine. Only a picture that is
missing or past the tolerance is written, so the diff shows what really changed. Look at each
changed PNG before committing it. A picture that fails leaves `<name>.actual.png` (what was
drawn) and `<name>.diff.png` (what is past the tolerance, in red) beside the recorded one.
⚠ `zig build` caches a run that passed, and its key has neither the pictures nor the variable
in it. A failing run is never cached, so recording after a failure always works; after you change
or delete a PNG by hand, change a source line too, or the old pass is what you get.

**The tolerance** (`image/compare.zig`) is one rule for the whole repository, the editor's
pictures, the render tests and a game's `t.expect_golden` alike:

| Allowance | How much | Why |
|---|---|---|
| anywhere | 11 of 255 in any channel | a flat colour rounds to within a few steps, a wide blur to within eleven |
| on an edge | 25 % of the range the pixel's 3x3 neighbours span, on top | the pixel is a blend of both sides; a quarter of it is a quarter of a pixel, or one of its four MSAA samples |
| on a line one pixel wide | twice its height over both its neighbours instead, for 192 pixels, at most one in 1024 | the rim of a blurred panel shows the blur several times as strong. The line has to be there, at the same pixel, in both pictures |
| left over | 16 pixels, at most one in 4096; one that is off by more than 32 has to stand alone | a corner one rasteriser fills and another doesn't; a small picture is allowed none, and a marker of a few pixels can't vanish |

**Where the numbers come from**: the 77 recorded pictures, drawn at one commit by a
Radeon 8060S on Linux and by an RTX 4080 SUPER on Windows; and the 62 an Apple M5 drew between
2026-11-12 and 2026-12-13 that still show the same thing, against the same look drawn on the Radeon.

- 2 of the 77 are the same bytes. In the others up to half the pixels differ, most of them by
  one step or two. **28 have a pixel more than 8 steps off, and none has one more than 27 off**, so
  a flat limit of 8 would fail 28 pictures.
- Away from every edge the difference is the blur behind a glass panel: at most 9 steps between
  the Radeon and the RTX, 10 between the Radeon and the Mac, 11 between the RTX and the Mac. Hence
  11. The Mac's blur is the brightest and the RTX's the darkest, so a picture full of glass has
  the most room when the Radeon records it.
- The panel's own rim, one pixel wide, shows that blur without the panel's tint: up to 50 steps
  brighter on the Mac, over 94 pixels of a picture. A line there may be off by 178 % of the
  height it has in the fainter picture. Hence 200 %, and 192 pixels.
- What is left is one pixel, in `gate22_toon`. 16 is still dust in a window.
- A lone corner of a silhouette can be off by much more: one pixel of the cube in `drawer_live`
  changed by 110 between two versions of the engine. Hence "stand alone" and not a hard limit.
- The Radeon draws the same bytes each time (12 pictures drawn twice); the M5 doesn't (above).

`tests/two_gpus/` keeps pieces of four of them, two GPUs side by side: three of the RTX and the
Radeon, and a glass rim of the Mac and the Radeon. A test holds that they pass, and that the old
flat limit of 8 fails each.

What it still sees is tested, not assumed. In `compare_tests.zig`: text one pixel over, a button of
another colour, a soft shadow that is gone, a missing row, a missing hairline, a marker of nine
pixels, a border of another grey round a button. In `environment_render_tests.zig`, on a rendered scene: the sun's shadow switched off, and
one cube a darker blue. In
`reference_picture_tests.zig`, on the recorded pictures themselves: every word-sized block of text
in three of them moved by one pixel (right, then down) or erased, and every flat block twelve
steps of 255 off in one channel, one at a time.

**A picture draws the same thing on every system.** The editor does look different on a Mac
(Cmd for Ctrl, and the OS draws the window's edge) and on Windows (an example path with a drive
letter). `editor/host_look.zig` is the one place that decides it, and a test build always looks
like Linux; a test about another system's look sets `host_look.system` and puts it back, on any
machine. Where the words are the computer's own answer (what a signing test found, the files only
a Windows build makes), the test states them.

`picture_rule_scan_tests.zig` keeps all this: it fails for a test that compares a picture's hash
with a stored number, that reads the adapter's name to choose what to expect, or that opens a
recorded picture past `reference_picture`.

### The keyboard walk

`keyboard_nav_tests.zig` is the keyboard-only scenario:
 the shell, the drawer and ten sheets driven by Tab,
Shift+Tab, the arrows, Enter, Esc and `F6` alone, each panel walked until the keyboard comes
back to its first stop. What it reached is held against the dump: every widget
`ui_lint.isClickable` names in that panel's subwindow has to have been focused — or hold a
stop inside it (a tagged cell round a text field) — unless the test's `exceptions` list says
why not. On every stop it reads back the frame focused and unfocused and requires three
quarters of the stop's perimeter to change by 3:1. `ui_dump.Scene` makes the shell's two
hand-overs for it when asked (`claim_window_keys` for the `.window` chords, `hand_over` for
the sheets a `/` command opens, `Shell.handOverSheets`) and draws the focus ring last, as
`Shell.draw` does.

### The contrast audit

The capture also records the colours dvui resolved for every widget (`color_text`,
`color_fill`: the option it was given, else the theme's), and `src/editor/contrast_audit.zig`
reads them: every TEXT a frame draws (a label, a text layout) against the surface actually
under it — the nearest ancestor that paints a background, translucent fills composited down to
the first opaque one — at WCAG AA's 4.5:1. Pure, and unit-tested on hand-written frames
(`contrast_audit_tests.zig`). Two things it deliberately does not measure: **glyphs**, whose
colour is a `dvui.icon` render option the capture never sees (it recorded white for the dark
glyph on a solid accent chip, 1.94:1, the first time it ran) — their inks are in the token
table instead; and **an inactive control's label** (`contrast_audit.inactive_sources`:
the design system's `drawDisabledButton`), which WCAG 1.4.3 exempts and whose fill the capture
has wrong anyway.

`contrast_tests.zig` points it at the panes in the high-contrast theme — the shell with each
of twelve sheets opened in turn (`/settings`, `/input`, `/assets`, `/theme`, `/camera`,
`/prefabs`, `/screens`, `/scenes`, `/publish`, `F1`, Load snapshot, `/history`), the drawer
and the welcome sheet — and requires zero texts under 4.5:1; its first run found the tree's
entity id in `text_muted` on the selected row's tonal fill (4.27:1; 1.86:1 in the standard
palette), fixed to the tonal ink. Beside it, the **token table**: every pairing the palette is
drawn with (each text rung on each surface, the inks, the accent and status surfaces with the
ink meant for them, the focus ring at 3:1, a text field's border at 3:1) — and the same table
run over the STANDARD palette, which has to fail it (its placeholder ink is 3.0:1 on the
page), so the table can say no.

**Highlights are held to AA in every palette** (`contrast_audit.highlightSurfaces`,
`Options.only_on`). The standard palette's quiet rungs are tuned for the neutral surfaces
beside a rendered picture, not for a selected row, a kept-aside set, the solid accent or a
status chip/panel — and an audit of the high-contrast palette alone never saw the history
sheet's kept-aside row, whose meta line was the placeholder grey on its tonal blue (1.08:1):
no frame it read had a kept-aside row in it either. So `contrast_tests.zig` now (1) gives its
projects a kept-aside set (a script, a checkpoint, a rollback that keeps it) so the `/history`
frame draws that row, and (2) runs the STANDARD theme over the same twelve sheets, the drawer
and the welcome sheet measuring only the texts on a highlight, at 4.5:1. Its first run failed on
the old colours with four: the kept-aside meta (1.08:1; 3.76:1 in high contrast), the selected
asset row's detail and the selected template card's description (4.10:1) and its "Controls:"
line (2.19:1). Each now uses the fill's own ink, `accentOnSoft()`, as the tree's selected row
does.

## Finding code: tools/graph

`tools/graph` answers the structural questions an agent would otherwise grep and read for. It
parses every `.zig` file under the checkout with the pinned compiler's own parser
(`std.zig.Ast`) and answers in one line per hit, under about 60 lines (`--all`, `--limit N`,
`--json`, which show, outline, calls and examples do not have). A hit is `file:line`, then the enclosing fn and the line's code cut to about 120
characters, so the answer needs no second look. A list ends with a `complete:` line, which says
what was searched and that nothing was left out (or how many `--all` would add), and a `cannot
include:` line, which says what no parse can see. The skill is `/graph`; the command is in
docs/COMMANDS.md.

| Query | Answer |
| --- | --- |
| `show Session.advance` | its source with the doc comment, and `file:first-last`; a name that means several things shows the one the code uses most and lists the others. A type longer than 60 lines is shown as its fields and signatures, a longer fn is cut there (`--full` for all of it) |
| `show src/ops/ops.zig:2100` | the declaration that holds the line (a compiler error's `file:line:column` works); `file:100-160` is those lines |
| `outline <file>…` | what the file declares, in order: lines, signature, first doc line; nested types indented, tests by name; about 60 lines for any file, smaller members folded to their names, and in the largest the imports to their number |
| `def Session.advance` | `file:line`, signature, first doc line; an alias (`pub const advance = tick_ops.advance`) is followed to the fn |
| `refs <name>` | every mention, one line each, code and tests apart (`--tests`, `--no-tests`) |
| `refs Session.trusted` | the field's uses through any variable, sorted by the receiver's type (below) |
| `refs Session.advance` | a method's or a file's fn's uses, by what each use names rather than by its spelling (below) |
| `callers Session.advance` | the fns that call it, one line each (`x4` when one calls it four times); tests as a count (`--tests` lists them); where it is passed on as a value |
| `calls Session.advance` | what it calls, one level, in order: our fns with `file:line` and signature, the libraries' by name, and the calls no parse can follow |
| `examples ds.tooltip` | a fn or a type in use: the three smallest real uses of ours (`--limit N`), each with the statements around it or the whole small fn; one a file, tests last and marked |
| `cap set_theme` (`/theme`, `zigame theme`) | the op, the MCP tool and handler, the CLI usage lines and handler, the `/` row, the command's own COMMANDS.md line, the test files, and `missing:` |
| `tests <file>` | its test files: tier, the `-Dtest-filter` word with the count it matches, how the file is reached |
| `tests <word>` | the tests whose body names it or whose name contains it |
| `imports` / `importers <file>` | the edges with their line's code and block, and the layer: the chain from `src/core.zig`, or "engine only"; `importers` also counts `@import("zigame")` when build.zig makes that module from the file |
| `doc <path>` / `doc <word>` | the row of src/CLAUDE.md's table that covers the path, the folder's notes; each doc section that says the word with the line that says it, then `in code:` where the code declares it |

**The libraries.** `show`, `outline` and `def` also answer for what the engine is built on, at the
pinned version: `ds.tooltip`, `dvui.button`, `sdl3.poll`, `std.Io.Dir.openFile`,
`wgpu.WGPUDevice`, `b2World_Step`. `zig-pkg/` holds several versions of some packages; the index
follows the hashes from `build.zig.zon`, so the answer is the one the build uses, and the last line
says which folder that is. A library that is C (wgpu-native, Box2D, miniaudio, JoltC) is its
headers. Our own declarations come first and a library's are one line under them; `tools/graph
stats` lists the libraries. `refs --in dvui <name>` searches one of them instead of our code; every
other query is about our code only.

**Several queries in one command.** `show a b` takes several names, and `--` starts another query:
`tools/graph show Session.advance -- refs Session.advance --no-tests`. One command's answer is held
to 9,500 characters, because an agent's shell shows only the first 2 KB of an output over 10,000;
the line that says what was left out says how to get it.

**A field through any variable.** `refs Session.trusted` searches the files that can see the
type's file through `@import` (a relative path, or a module build.zig makes with `b.path`). For
each `x.trusted`, and each `.trusted =` in a struct literal, it works out the type of `x` from the
parse: a parameter's or a local's declared type, `self` and `@This()`, a field's type, the return
type of the fn a call names, a capture's operand, `allocator.create(T)`, and for a literal the
slot it fills (a typed const, a parameter, a field, a `return`). The answer sorts the uses:

- **the type's own:** the receiver's type is the field's container;
- **maybe:** the chain ends where the parser cannot follow (`anytype`, a generic's parameter, a
  type from std or a package); these are listed, never dropped;
- **another type's:** the receiver is another container with a field of that name. These are
  counted by type and left out, as are the enum literals `.trusted`.

**A fn through any variable.** `callers` and `refs Type.method` follow each use the same way: the
receiver's type, an alias (`pub const advance = tick_ops.advance`), another name for it (`const
step = tick_ops.advance`; the last line says which names were searched), and a decl literal (`const
s: Session = .init(gpa)`). Another type's fn of that name is counted and left out; a receiver the
parse cannot tell is "maybe". The fn may be a library's: `callers ds.tooltip`, `callers
std.ArrayList.append`, `callers b2World_Step` list our callers.

**The tiers and the filter word.** The test roots are `src/core.zig` (core `test`),
`src/engine.zig` (`test:all`), `src/core_wasi_tests.zig` (`web-test`) and every
`b.path("tools/…_tests.zig")` in `build.zig` (`test:tools`). A file's tier is the narrowest root
whose imports reach it. The filter word is the file's stem when that matches exactly the file's
named tests, else `dir.stem.test`. The filter is matched against `dir.stem.test.<name>`, with dots
for slashes, measured on the pinned Zig. The count is the number of named tests the word matches.

A filtered run's "N passed" also counts the unnamed `test {}` blocks it runs, so the answer
gives a range for that number:

- At least the blocks of the files scanned eagerly ("A test file a filter cannot find", below).
- At most the blocks of every file reached by an import outside a named test.

Which lazily used files fall in between depends on what the compiler analyses. Measured on
2026-12-09: core `test -Dtest-filter=ws_live_tests` reported 415 passed, which is 5 named
tests and 410 blocks. The answer had said 375–420.

**The hook.** `tools/code_graph/hook.sh` is a PostToolUse hook for an agent CLI: after a `sed`,
`grep` or `cat` of our code, or of a package or std, it adds one line that names the query, once for
each of the four kinds and each agent. It reads the command's words only, builds nothing, never
blocks (10–30 ms) and says nothing without a built binary. It is off; this in
`.claude/settings.json` turns it on:

```json
"hooks": { "PostToolUse": [ { "matcher": "Bash|Read|Grep", "hooks": [
  { "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/tools/code_graph/hook.sh", "timeout": 2 } ] } ] }
```

**The index** is in `.zig-cache/graph/index-<hash>.bin`; the hash changes with the parser code.
Each query re-reads a file whose size or modification time changed. The binary and the libraries'
indexes are in the main tree's `.zig-cache/graph/`, which every worktree uses, and a new worktree
starts from the main tree's index: a file with the same bytes is not parsed again. The binary is
built for this machine's CPU; `ZIGAME_GRAPH_CPU=baseline` builds one for any x86-64 CPU, which CI
caches, since its runners differ in CPU and a native binary stops on an instruction another lacks
(`bash tools/ci/graph_cpu_test.sh` tests the choice).

| Measured on this machine | Time |
| --- | --- |
| Nothing indexed yet: our 1,903 files and the libraries | 0.8 s |
| A new worktree's first answer, from the shared index | 0.15 s |
| `show`, `outline`, `def` | 40 ms |
| `refs <name>`, `callers Session.advance`, `examples` | 90–120 ms |
| `callers std.ArrayList.append`, which parses the 654 places | 0.3 s |
| First build of the binary, ReleaseFast | about 45 s idle, 72 s with other builds running |

**What it cannot answer.**

- A bare name is a name, not a type: `refs init` is every `init`. `refs Type.field`, `refs
  Type.method`, `callers` and `calls` go by type.
- No query sees a name built as a string: `@field(x, "trusted")`, a tool's name in JSON.
- `cap` reads the tool rows, usage lines, `/` rows and the handlers they name. A door wired
  some other way reads as missing.
- What a C macro makes is not in a header's outline.
- Declarations made at comptime, and the members of a generic's returned type per
  instantiation, are not in the index.

Its tests are in `test:tools`:

- `tools/code_graph/fixture_tests.zig`, `show_tests.zig`, `call_tests.zig` and `example_tests.zig` run every query on a small fixture tree.
- `c_extract.zig`, `shared.zig` and `hook.zig` hold the tests of a header's outline, of the index
  shared between worktrees, and of the hook.
- `real_tree_tests.zig` checks answers that stay true on this repo.

## Shards: one test binary on every core

Zig's own test runner runs a binary's tests one after another in one process, so a test
binary used one core however many the machine had. `build.zig` runs each of the two big
binaries (the core tier of `test` and `test:core`, `test:all`'s whole engine), filtered or
not, as **several processes at once**, all of one compile: a Run step per shard, which `zig
build` runs side by side. The runner is
ours, [`tools/test_runner/runner.zig`](../tools/test_runner/runner.zig) (Zig's own plus
shards): shard `i` of `n` runs only its share and reports only those tests to the build
runner, so the Build Summary's counts are the whole suite's.

```bash
tools/zig build test -Dtest-jobs=8              # 8 processes (default: the cores, at most 16)
tools/zig build test -Dtest-jobs=1              # one process, as Zig's own runner
tools/zig build test -Dtest-jobs=8 -Dtest-shard=3   # shard 3 of 8 alone
tools/zig build test:engine -Dtest-jobs=12 -Dtest-part=2/3   # shards 2, 5, 8 and 11 of 12: one of three machines
tools/zig build test -Dtest-times=zig-out/times # every test's time, a file per shard
tools/zig build test:engine -Dtest-weights=tools/test_runner/slow-tests-lavapipe.tsv   # dealt by other weights
tools/zig build test:engine -Dtest-filter=wire -Dtest-filter=server -Dtest-seconds=120 # wire's first, none after 120 s
```

**A failing test names its shard:** its step is `run core tests, shard 3/8` (`run all
tests, …` for `test:all`). The split depends only on the binary, `-Dtest-jobs` and the
weights file, so shard 3 holds the same tests on every run: the same command again runs
only the shards that failed (a passing shard's result is cached for the same environment), and `-Dtest-shard=3` with
the same `-Dtest-jobs` runs that one alone. `-Dtest-part=i/n` splits the shards between n
machines, part i taking every n-th from shard i, so each part gets its share of the slowest
tests (CI's GPU jobs: "CI" below). The binary runs by hand as well:
`<test binary> --shard=3/8 --world=<dir>` prints a line per test, as Zig's runner does.

**The split** ([`tools/test_runner/shard.zig`](../tools/test_runner/shard.zig)) deals out
whole files, never single tests, so what a file's tests share in a process (a gate's steps
read one run of the gate) is made once and not once a shard. A file weighs its line in
`tools/test_runner/slow-tests.tsv` (a line names a file, or one test; a file with no line of
its own weighs its tests' lines); those files are dealt out first, heaviest first, each to the
shard with the least so far; every other file goes round-robin by its place in the binary. A
name the binary no longer has is ignored. To remake the list after the suite has changed, run
with `-Dtest-times=<dir>` and keep every file of a tenth of a second or more, under the file's
header: `grep -hv "^#" <dir>/*.tsv | awk -F'\t' '{f=$2; i=index(f,".test."); if (!i) i=index(f,".decltest."); if (i) f=substr(f,1,i-1); s[f]+=$1} END {for (f in s) if (s[f]>=1e8) print s[f]"\t"f}' | sort -rn`.
A times file also names each test as it starts (`# started <name>`), so a shard killed
mid-run, as by a CI time-out, says which test it was in: the last `# started` line with no
time after it.
`-Dtest-weights=<file>` deals by another such file: CI's Linux GPU jobs pass
`tools/test_runner/slow-tests-lavapipe.tsv`, its nightly Windows ones
`tools/test_runner/slow-tests-warp.tsv` and its Mac ones `tools/test_runner/slow-tests-mac.tsv`, the
same recipe over their own times, since a file's cost on a software GPU is not its cost on a GPU
(the Direct3D 12 and Blender files, heavy there, cost nothing on Linux, and the render tests cost
several times more), nor on a Mac what it is on Linux. A file a crash cut short keeps the more of its
time there and its earlier weight; a file a run never reached weighs its weight in another list times
that run's ratio to it in the file's module.

**As many as fit in a time:** with `-Dtest-seconds=<n>` no test starts once a process has run its
tests for that long, and the files are dealt and run in the order of the `-Dtest-filter` words that
pick them, so what is left out is what the last words name. A test left out counts as skipped, and
its line in the times file is `# left <name>`. It is how CI runs the tests nearest a change ("CI" below).
With `-Dtest-own=<file>` the tests that file names, one whole name a line as the runner prints them,
run before every file, each dealt to a process by itself: a file runs in its own order, so a slow
test in it can leave the ones below no time. They have a time of their own, `-Dtest-own-seconds=<n>`,
and the others' begins when they are done.

**What a test costs besides its time:** next to each `<shard>.tsv`, `-Dtest-times` writes
`<shard>.tsv.cpu`, a line a test: `<wall ns>`, `<CPU ns>` (the test process's and every
program's it started), `<programs started>` (Windows only; 0 elsewhere), `<cleanup ns>` (the
allocator's leak check and the test's `io` after it returned), `<memory bytes>` and `<peak
bytes>` (what the process held once the test had ended, and the most it had held by then:
committed bytes on Windows, resident ones on Linux, 0 elsewhere) and the name; its last line,
`(process)`, is the whole shard. A wall time far over the CPU time is a test that waited: on a
sleep, the GPU, a disk or a program. On a GPU that runs on the CPU every texture is the
process's memory, and the shards of a job share the machine's, so a shard that grows test after
test, or one test that needs gigabytes, fails an allocation in whatever test runs next;
`tools/ci/test_times.sh` names each shard's peak, the tests after which a shard held the most
more, and the tests that raised its peak the most.

**A shard's world is its environment.** Shards run at the same time, so two tests in two
shards must never share a place. Each shard process makes a folder of its own, of a random
name inside the one the build gives it (`--world`), removes it when its run ends, and names
it in `TMPDIR`, `TMP`, `TEMP`, `HOME`, `USERPROFILE`, `APPDATA`, `LOCALAPPDATA` and
`XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`, `XDG_STATE_HOME`, for the tests and for
every program they start. It
drops `ZIGAME_TRUSTED_PROJECTS`, `ZIGAME_PERMISSIONS`, `ZIGAME_EDITOR_SETTINGS`,
`ZIGAME_RECENT_PROJECTS` and `ZIGAME_AGENT_ACCOUNTS`: a test build writes those files only where
such a variable says, so one set in the shell would be one file for every test of the shard.
`CLAUDE_CONFIG_DIR` and `CODEX_HOME` go too: no test meets the person's agents. `ZIG_GLOBAL_CACHE_DIR`
keeps Zig's own cache where it was. So a new test:

- takes its folders from `std.testing.tmpDir` (a random name) or from those variables, never
  a fixed path in the repository, the cache or the system's temp folder;
- listens on port 0, or picks a port from a random place per process (`freePort` in
  `src/mcp/project_port_tests.zig`): every shard is given the same `--seed`, so a port made
  from `std.testing.random_seed` is the same port in all of them;
- never counts on another test having run before it: that test may be in another process.

**On CI** each job runs its list of `-Dtest-filter` words this way, on all of its runner's cores
("CI" below): a filter narrows the binary, and the shards split what is left.

**The clock is busy in a shard.** Its siblings load the machine, so the runner sets
`ZIGAME_BUSY=1` in every shard of more than one: a wall-clock budget (`t.expect_frame_ms`,
a pacing or overlay timing) is measured and printed there, never failed on, as on CI. Run
with `-Dtest-jobs=1` on an idle machine to hold the budgets.

**What a test leaves running dies with its shard** (Windows). A program a test starts
inherits the shard's pipes to `zig build`, and `zig build` reads them until every holder has
closed them: one still running a minute after the shard's last test failed the shard with
"test runner failed to respond". The runner puts itself and everything it starts in a job
that Windows kills when the runner exits. A test still waits for what it starts.

**A shard lets go of another shard's pipes** (Windows). `zig build` starts a binary's shards
at once from several threads, and the pinned std makes a child's end of each of its pipes
inheritable just before it starts that child. Windows gives a new process every inheritable
handle of its parent, so a shard started in that moment held another shard's output open
until it ended itself, and `zig build` failed the other shard a minute after its last test
had passed ("test runner failed to respond"). Before anything else, the runner closes every
inheritable pipe it was given other than its own standard input, output and error. This guards
a race of the pinned std only: Zig's master serializes its Windows spawns with a lock
(`process_spawn_mutex` in `Io/Threaded.zig`), so the next Zig bump can drop `strays` in
`tools/test_runner/runner.zig` once `runner_tests`' "a shard lets go of another shard's pipe
it was started holding" passes without it.

**A shard that does not end says why** (Windows). Once `zig build` says `exit`, the runner
names the programs its tests left running, then writes every five seconds which step of
ending it is in (leaving its world, exiting) and what its job still holds, so the output of
a shard `zig build` gave up on shows where it stopped.

## Seconds after a save: `tools/watch.sh`

A filtered build compiles its test binary from the start each time: half a minute on an idle machine, minutes on a busy
one. The pinned compiler can also keep the binary and patch in what an edit changed (`-fincremental --watch`), and
`tools/watch.sh` puts that in three words:

```bash
tools/watch.sh start test:engine taa_render_tests culling_render_tests   # in a terminal of its own, or the background
tools/watch.sh wait       # after saving: waits for that save's result, prints compile errors and failed tests; exit 0, 1 (failed),
                          # 2 (still building after 100 s, or the seconds you give), 3 (no watch runs), 4 (no build after
                          # the last save: nothing it builds reads that file, a GPU file under test:core, say),
                          # 5 (start the watch again: a file changed that it reads only at the start)
tools/watch.sh stop
```

Measured on Linux with two render test files (687 tests with what the filter pulls in): the first build 150 s with a cold
cache, then 3 s after an edit to `world_renderer.zig`, 3 s after one to `pbr.wgsl`, 1 to 2 s for a test. It keeps about
3 GB while it runs, 1 GB for `test:core`, and a cache of its own in `.zig-cache/watch`.

Two more watches can run beside that one, each with its own cache in `.zig-cache/`. `start program` keeps `zigame` and the
game template built (Debug, in `.zig-cache/watch-program/out/bin`), `start check` finds compile errors only and takes
`-Dtarget=x86_64-windows-gnu` as well. `wait` and `stop` then name the one you mean: `tools/watch.sh wait program`.

A watch uses zigame-zig, the pinned compiler with our mends, where `tools/zig_bump.sh own` has installed it. Without it, it
runs with the pinned one, which can keep old code after a struct changes its size: `start` and every `wait` say so.

**What needs the watch started again.** `wait` finds these itself, by their content since the start: `build.zig` and what it
imports, a `build.zig.zon`, the pins, and any C or C++ file or header in the tree, whose new library the kept program never
takes in. It names the file and exits 5. A changed document is only named: the program carries a copy of the old docs. Two
more it can't see: a variable that becomes `threadlocal`, and a change to the compiler's own `std.lang`.

Closing the terminal ends a watch. One that a script or an agent started in the background runs on, with its 1 to 3 GB,
until `stop`.

A watch never packs its program, so one for Windows takes about four times the memory: 1 GB for the GPU tests of two files.
Windows loads none over 2 GiB; the linker then says "the image takes ... in memory", and fewer tests help.

**What a watch may be trusted for.** With zigame-zig, the tests near a change to Zig code or shaders need no second run
before a commit: in sessions of 40 and of 100 edits (structs grown, fields swapped, types, signatures, enum tags and
defaults changed, files renamed) no test ran old code, and a clean build at the end agreed on every one. With the pinned
compiler, run the same filters once with `tools/zig build`. A pull request's checks on GitHub always build from the start.
If a watch and an ordinary build disagree, the ordinary one is right: remove `.zig-cache/watch` and start again.

`bash tools/ci/watch_test.sh` tests the script with a stand-in for the compiler.

## A test file nobody imports

**Every `*_tests.zig` under `src/` is in the `zig build test:all` binary**, kept there by
[`src/test_reachability_tests.zig`](../src/test_reachability_tests.zig).

`std.testing.refAllDecls` references a module's decls and **not** its `test` blocks, and a
plain `@import` pulls in none either. So a `_tests.zig` that no test root names compiles
nothing and runs nothing — while looking exactly like a file full of passing tests. The
pass count goes up every week, `test:all` stays green, and the file rots against the API
underneath it with no diagnostic anywhere.

**The instrument is the binary itself.** `builtin.test_functions` is what the compiler
really built, name by name (`gpu.headless_tests.test.<name>` — the file's path relative to
the module root, `/` → `.`), so the test walks `src/` on disk the way the shared-device
scan does and asks the binary for each file's tests by name. No import-graph parsing, no
approximation of what `refAllDecls` reaches: a file is either in or it is not.

**What it found on its first run** (red first): **eighteen files, 126 tests,
none of which had ever compiled.** The same run counted 1,900 tests in the binary from 202
files on disk; it counts 2,040 from the same 202 now.

| Dead file | Tests | Why it was out |
| --- | --- | --- |
| `gpu/forward_pipeline_tests.zig` | 7 | imported by **nothing** — not even its own sibling |
| `gpu/compute_tests.zig` | 4 | `gpu/compute.zig` imports it, and nothing imports `gpu/compute.zig` |
| `procgen/**` — all **fourteen** files | 104 | `engine.zig`'s `procgen` namespace is a struct, and `refAllDecls` is not recursive |
| `scene/camera/orthographic_tests.zig` | 4 | the same, through the `scene` namespace |
| `util/thread_pool_tests.zig` | 3 | reached only through `procgen.thread_pool` |

The fix is two lines of the same shape `core.zig` already had: `engine.zig`'s test block
walks the members of its `gpu`, `scene`, `platform` and `procgen` namespaces (not just the
namespaces), and `gpu/forward_pipeline.zig` pulls in its own `_tests.zig` sibling like
every other file in the tree.

**The allow-list is one entry and it is a ratchet.** `src/core_web_tests.zig` is the
`web-check` step's own root — it `@import`s the wasm artefact that only that step's module
provides — so it cannot be in this binary, and `zig build web-check` runs it on every
build. An entry nobody uses fails the test, exactly like the lint baseline.

⚠ **Under `-Dtest-filter` the test skips**, and that is the point rather than a shortcut: a
filtered build does not compile — or list — the tests it filters out, so every file in the
tree would read as dead. `build.zig` hands the filter down in `test_build.filter` so the
skip is a fact and not a guess. Two things about filtering are worth knowing while you are
here: the needle matches the **fully qualified** name, so `-Dtest-filter=procgen.gpu`
compiles one subtree's tests and nothing else (30 s instead of 17 min); and **anonymous
`test {}` blocks are never filtered out**: a filtered run's "passing tests" are the import glue
as well, hundreds of them, and a word that names no test would be green by them alone (next section).

⚠ **The remaining hole is one tier down.** This runs in `test:all` (the widest binary), so
a file the ENGINE root reaches and the CORE root does not still runs there and silently
not in the fast `zig build test`. Catching that needs a per-file tier map, which nothing in
the tree has yet.

### A filter that names no test

**A run fails when one of its `-Dtest-filter` words is in no test's name, and says which word.** One of several words
too, however many tests the others found. A word must be in a name of the run, not of each of its programs, so
`test:tools -Dtest-filter=changelog_tests` is fine though the docs site's program has no such test. (Of two
steps on one command line, each is a run.) An unnamed `test {}` block is no test here.

```
error: -Dtest-filter=a_hill_is_walked_over: no test of this run has that in its name
```

A name is the file's path in `src/`, with dots, then the test's own words with their spaces: a word with underscores where
the test has spaces names nothing. `tools/graph tests <file>` prints the word to use. The other steps of the run
still say how the tests that were found went.

`lookForFilters` in `build.zig` asks the test programs, which know their tests, one after the other (`--words` and
`--left` in `tools/test_runner/runner.zig`). `-Dtest-planned` turns it off. That is for CI's own runs, whose words come
from `tools/graph plan`: the plan fails by itself on a test file no filter finds, and one list goes to every system, also
where a file has no test on one of them. `bash tools/test_runner/words_check.sh tools/zig build` makes a run with a
made-up word, and CI does when the tools or the build change.

### A test file a filter cannot find

A file can be IN the binary and still be invisible to `-Dtest-filter`. The compiler
collects a file's tests when it first scans the file, and it scans a file either
**eagerly** — the root's `test {}` block names it, `refAllDecls` reaches a `pub const`
that imports it, or an eagerly scanned file's own `test {}` block does — or **lazily**,
because some test's BODY happened to use it. An unfiltered run analyses every body, so a
lazily reached file's tests run and the count looks right. A filter analyses only the
bodies it matches, so under `-Dtest-filter=physics.mesh_shapes_tests` nothing uses
`physics/`, the file is never scanned, and the run reports the import glue — "87 passed"
in the core tier — for a filter that compiled none of the tests it named.

**How it was measured.** Under a filter that matches nothing, the binary
holds exactly the anonymous `test {}` blocks of the eagerly scanned files. A throwaway
anonymous test that writes out `builtin.test_functions` under such a filter gives that
set; a file is findable by a filter iff one of the files that `@import`s it from a
`test {}` block is in it. Thirteen core-tier files were not — every other file in both
tiers was:

| Not findable in `zig build test` | Reached only through |
| --- | --- |
| `physics/physics_tests.zig`, `phase10_tests.zig`, `mesh_shapes_tests.zig` | `ops.zig`'s `Session` fields — core.zig exports no `physics` |
| `project/audio_settings_tests.zig`, `physics_settings_tests.zig` | op bodies that parse the settings |
| `scene/entity_remap_tests.zig` | the duplicate op's body |
| `scene/mesh/{cone,cube,cylinder,plane,sphere,torus}_tests.zig` | `mesh_winding_tests.zig`'s test bodies |
| `editor/ui_lint_tests.zig` | the UI-dump tests' bodies |

The fix is `core.zig`'s test block naming each of those files (`_ = @import(...)`), which
makes their `test {}` blocks eager; each filter above went from the 87-test glue to the
file's own tests. `test:all` needed nothing: `engine.zig` exports those subtrees as `pub
const`s. The rule for a new file is the one that was always there, taken one step
further: a `_tests.zig` is pulled in by its sibling's `test {}` block, and **that sibling
must itself be reached from a root's `test {}` block**, not merely from code a test runs.

CI holds every file to it, because it picks the tests nearest a change by filters ("CI" below):
`tools/graph plan --tier all` names any test file a filter cannot find, with the chain that reaches
it, and the plan fails until a root's test block names the file that reaches it: `core.zig`'s for the
core tier, `engine.zig`'s for the files only the engine's binary holds.

## The museum: games older versions made

`tests/museum/<version>/<game>/` holds projects **as a released zigame wrote them**, each with a
`play.replay` that release recorded: its inputs, and its state digest every 30 frames.
`src/ops/museum_tests.zig` copies each to a temporary folder and asks four things of today's
engine:

- the game replays, and every digest is the one its own version recorded;
- `check` finds no error in it;
- loading and saving its scenes changes no byte;
- the files are still the ones that were frozen (`tests/museum/museum.zig` keeps a hash of each).

`tests/museum/files/<version>/` holds what a game's folder does not: one file of each other kind
that release wrote (a save, a player's progress, a snapshot, a bench baseline, import settings, a
Tripo job), and three small games with players' saves in them. `keys` is loaded by an entity's id
where the saves have no `Persist` key, and `gained` has a variable its first save does not know. A
behaviour switch keeps each as it was for a game from 1.0.0, so both ways of the two switches are
tested on what that release wrote (docs/PROJECT_FORMAT.md → "Behaviour"). `coins` is the first
version of a game whose next one calls them gold: the example in docs/SCRIPTING.md → "A save from an
older version of the game" is run on its save.

It covers what the public surface cannot (docs/PROJECT_FORMAT.md → "What a version promises"):
a name that is still there and behaves differently.

**With the version that made them:** `tools/ci/old_games.sh <zigame>` downloads the released 1.0.0,
lets `zigame upgrade --try` play each of these games on both, and fails when a picture, a screen, a
test or a recording differs. A picture that 1.0.0 drew wrong may look different when the script has it on
its list: with the reason, and how far it may go, so that a dark or a shifted one still fails (one
as small as a digit can pass). It also checks that a command on an old project is handed to its own
version, that a killed zigame takes the older one with it, and that a game's tests pass once it is
upgraded. The release's nightly trial runs it on Windows and Linux, and on macOS with `MAC_CHECKS`, as
only a build made with `-Drelease=true` hands a project over.

**One game per release holds the whole surface:** `<version>/every_component/` has every component
and every field of `src/surface/<version>.txt`, each away from its default on some entity, and
plays for 600 frames (bodies fall and break, a spawner and a turret fire, the walker crosses the
terrain, animations, particles, cloth and a crowd run, a timer and a script count). The others
use a few components each; with this one, a field whose digest moves on any component of that
release is a game that stops matching. A test opens it and names each component no entity has
and each field held only at its default (rows of a row table count), so a release whose
surface is kept without such a game, or a game that lost a field, fails.

**One plays the menus:** `1.0.0/top_down_2d_paused/` opens and closes the pause menu while a
direction is held, by the keyboard and by a controller. The tick a menu closes in is where the
player's input is read in more than one place.

**One draws everything with its own shaders:** `1.0.0/own_shaders/` has a coast whose materials
share one shader, and a card of seventy tiles in three (`scenes/card.json`), each tile drawn by
functions of 1.0.0's shaders. The coast's and one of the card's have helpers called `air_density`,
`sky_view`, `probe_light` and `lit_vertex`, as a later zigame may call its own (docs/RENDERING.md →
"Custom materials"). `old_games.sh` compares both pictures, and
`gpu/custom_material_render_tests.zig` compiles every shader of every game here for both kinds of
mesh, skinned and not.

**A game that stops matching is a break, not a digest to re-pin.** Keep the old behaviour for
what an old project can contain. A field added to an existing component is the usual cause:
mark it `.since` ("The state digest").

**A release adds its own games** (a pre-release adds none, as it freezes no surface): make them
with that release's download, not with a build of the tree, let it replay a list of inputs with
`--digest`, put every 30th digest in the recording as a `{"frame":N,"digest":"…"}` row, then add
the folder and list it in `museum.zig`. The test prints the hash to write there. Its `every_component` is built through that release's own commands (`scene
place` with a row per component, `scene set` for the entity references, `prefab make`, `scene
ragdoll`, `asset add`), so every file is as that release writes it; `check` must pass on it.

## The web build's digest check

The browser build (docs/WEB.md) is only the same game if it reaches the same state:
**the same `.replay`, fed through the web module's ABI one 1/60 s frame at a time, must
give the digest `zigame run --replay --digest` prints on every frame.** One command, with
the pinned Zig's `zigame` and the web module built (`zig build`, `zig build web`) and Node
22 on `PATH`:

```bash
node tools/web/digest_check.mjs --template top_down_2d
# web == native: 601 frames of web.replay (15 rows, 591 distinct states), every digest equal; final 4a9b817bed7228ba
node tools/web/digest_check.mjs --project <dir> --replay <file.replay> [--verbose]
```

`--template` makes a fresh project (`zigame new`) in a temp directory, `--physics 2d`
switches it to Box2D (`zigame physics set`; either engine runs on the web — Jolt unless the
module was built `-Dweb-jolt=false`, which refuses a 3D project with a sentence, exit 2),
and the replay defaults to
`tools/web/fixtures/<template>.replay`. The native half is the replay op in a second
Session; the web half is `zig-out/web/zigame.wasm` under Node's WASI with the project
preopened at `/game` (`tools/web/wasi_game.mjs`, the ABI as a page calls it). The first
frame that differs is printed with both numbers; exit 0 equal, 1 diverged, 2 could not
run.

What makes the two comparable: the web game starts the way `zigame run` does (default
scene, playing, start screens up), so the recording's header names that scene and lists
those screens — `zigame run --record` writes both. Rows are raw input: `key`,
`gamepad_button` and `gamepad_axis` rows feed the page's `zigame_web_key` /
`zigame_web_gamepad` exactly; `mouse_*` rows go through the web pointer, which also
reports `MouseInside` and `mousedx`/`mousedy` as a real pointer does, so a script reading
those may not match; an `action` row has no browser input and is refused. Natively,
`src/web/game_host_tests.zig` pins the other half: the same keys through `web.Host` and
through a `.replay` agree on every frame.

A digest that parts **mid-run, once bodies touch**, is floating point: the first run of the
unmodified template (Jolt) agreed for 150 frames and parted at 151, because native Jolt was
compiled with multiply-adds fused on this FMA CPU and wasm32 has no FMA; Jolt is now built
`-ffp-contract=off` everywhere (docs/PHYSICS.md → "Determinism").

A digest that differs at **frame 0** is a hash that is not the same across targets, not a
simulation difference: the first run of this check found one (a row count hashed as a
`usize`, four bytes on wasm32 — docs/WEB.md → "The digest across targets"), and
`src/core_wasi_tests.zig` now runs the digest's pinned-number test as wasm.

## The web build in a browser

The digest check proves the module simulates the same game; **the play check proves a
browser tab plays it**. One command (Chrome or Edge with WebGPU, `zig-out/bin/zigame`,
`zig-out/web/zigame.wasm`, Node 22):

```bash
node tools/web/play_check.mjs --template top_down_2d
# ok   the page starts the game in the canvas (WebGPU bridge, in-memory WASI, zigame_web_start)
# ok   frame 0's world on the canvas is the native render of the same scene … mean |diff| 0.000/255, max 1
# ok   frame 0's HUD labels, painted by the page, sit where dvui puts them … 3108 inked pixels, 1.8% of them differ by > 64
# ok   the title screen is painted over the world where the engine's layout puts it …
# ok   every recorded frame is one 1/60 s step
# ok   the digest of every frame in the browser equals native … (601 frames, keys typed as real keyboard events)
# ok   after Play the HUD is up and its bound text resolved (no title, a "Pickups: n / 3" line) — "Pickups: 1 / 3"
# ok   the WebGPU bridge reported no error while the game drew every frame
```

Headless Chrome opens `tools/web/play-check/index.html` — the real page runtime
(`web/zigame.js`, `startGame({ drive: "manual" })`, the one `zigame build --web` ships) over
the project, served by `tools/web/serve.mjs` — and the check plays the recording through it: each `key` row is a
real keyboard event (DevTools `Input.dispatchKeyEvent`, so it travels `KeyboardEvent.code`
→ the module's key table → `zigame_web_key`), a pad row a Standard-Gamepad report, one
1/60 s `zigame_web_frame` per recorded frame, each of which draws into the canvas and
paints the screens and the HUD over it. Frame 0's world (the screens' layer hidden) is
compared with `zigame screenshot` of the same scene with its `Label`s and `Screens`
removed; its labels alone with `zigame screenshot` of the real project (a screenshot shows
labels and no screen); the title's Play button against the rectangle the layout gives it.
Captures land in `.zig-cache/web-play-check/`: `native.png`, `native-labels.png`,
`web-world0.png`, `world0-diff.png`, `web-labels0.png`, `labels0-diff.png`,
`web-frame0.png` (the title screen), `web-final.png` (HUD and all) — read them.

Mutations it catches: a module linked without `--export-table` ("the module does not
export __indirect_function_table"), a host that never draws (frame 0: mean |diff|
170.334/255), a page that paints no widgets (Play: "0.0% of it painted"), a label one
pixel off (9.7 % of the inked pixels disagree; the bar is 5 % — the whole-frame mean
cannot see it, text is ~1 % of a frame), and every digest mutation `digest_check` catches.

## Fuzzing

A project is plain files, and people share them: a model from a marketplace, a sprite sheet, a
friend's save, a bug report's `.replay`, a whole project off GitHub, and an update manifest a
shipped game fetches from the network. Every reader of those files is fed bytes nobody at zigame
wrote. The rule `src/fuzz/` holds each of them to: **on any input at all, return — a value or an
error — and never panic, never hang, never let the file decide how much memory it takes, never
leak on the way out.** Where the engine also writes the format, a second rule: **what the engine
wrote, it reads back, byte for byte.**

```bash
tools/zig build fuzz                              # the fuzz tests alone, corpus mode, every time (~10 s)
ZIGAME_FUZZ_ITERATIONS=20000 ZIGAME_FUZZ_SEED=7 tools/zig build fuzz   # longer, elsewhere
tools/zig build fuzz -Dgpu=false --fuzz=200K      # coverage-guided, 64-bit Linux only (below)
```

`zig build test` runs the same tests with the defaults (200 variants per target, the fixed seed
`0x2160F022`), so every CI run exercises every parser without a fuzzer.

### The targets

One file per reader under `src/fuzz/targets/`, each parsing the way the engine parses and then
**using** the result the way the engine would:

| target | reads | then checks |
| --- | --- | --- |
| `png` | `image/png.zig` — textures, sprite sheets, icons, screenshots | the picture is the size its first bytes say; the sprite-grid detector runs; a small image re-encodes to the same pixels |
| `height_map` | `image/png_gray.zig` and a raw file's size — a `Terrain`'s height map, at the 8193 a side it may have | every sample is read back; the map, its tiles' lowest and highest, heights and normals anywhere on it are finite |
| `jpeg` | `image/jpeg.zig` — textures from a camera or an asset site, and the ones inside a glTF; the frame, tables and scans are edited as well as the bits | the picture is the size its header says; the EXIF orientation is read from any bytes |
| `hdr` | `image/hdr.zig` — an `Environment`'s HDRI sky | decoded whole and at the importer's 64-texel width |
| `gltf` | `assets/gltf.zig` — `.gltf` and `.glb`, external buffers and images through an in-memory resolver | every index a consumer walks is inside its array (`checkModel`); every clip animates; the model merges; the resolver is never handed, and no dependency is, a path outside the model's folder (docs/ASSETS.md → "External files") |
| `scene` | `scene/serialization.zig` — scenes, screens, snapshots | saved, loaded, saved again: the same bytes **and** the same state digest |
| `prefab_scene` | `scene/prefab.zig` — a scene holding instances (plain, overridden, nested, a cycle, a missing file) | collapsed, expanded, collapsed again: the same bytes and digest |
| `prefab_file` | the same passes over a prefab FILE, instanced twice by a fixed scene | as above |
| `places` | `assets/places.zig` | every transform indexed by cell |
| `tilemap` | `assets/tilemap.zig` | auto-tiled |
| `update_manifest` | `package/update.zig` — `latest.json`, parsed before its signature is checked | the signature check, the targets table, the version compare |
| `replay` | `harness/replay.zig` | written back and read again: the same bytes; the zigame it was made on, read alone, is the same one |
| `project_json` | `project/manifest.zig` and every other reader of `project.json` (input map, theme, editor block) | `zigame check`'s diagnosis agrees with the loader; re-encoded, it reads back; rewritten in today's keys it says no old one; turning one behaviour moves no other (docs/PROJECT_FORMAT.md → "Behaviour") |
| `import_sidecar` | `assets/import_settings.zig` | encoded and read again |
| `material` | `assets/material_file.zig` | encoded and read again |
| `strings` | `ui/strings.zig` | written and read again |
| `loose_json` | `project/loose_json.zig` — `.gemini/config.json`, in which a repository names a folder Antigravity CLI runs hooks from (docs/PRIVACY.md → "Trusting a project") | whatever a strict reader finds there it finds too, in whole letters |
| `subtitles` | `project/subtitles.zig` — `subtitles.json` (docs/AUDIO.md → "Subtitles") | every line is whole letters inside its limits, in the sound's order; a line put in is there when the file is read again, one taken out is gone, and the same change twice writes the same bytes |
| `save` | `save/save.zig`, through `readWith` with its extras (`script_states`, `procgen`, `crowds`, `agents`) | applied to a scene, its `crowds` restored by the load's ids and stepped, saved with its extras, applied to a fresh copy: the same save; as a sample save (docs/PROJECT_FORMAT.md → "Sample saves") it has lost nothing; put back as a check does it, everything the load takes away is lost or named |
| `tar` | `package/archive.zig` — the single-file payload and a downloaded update | every entry's path is one the extractor would write |
| `pe_header` | `package/pe_subsystem.zig` — the launcher header `zigame build` makes a GUI program (docs/PACKAGING.md → "The launcher is a GUI program") | a refusal writes nothing; an acceptance changes only the subsystem's two bytes, leaves them saying GUI, and a second patch is a no-op |
| `net_packet` | `net/channel.zig`, `net/input_wire.zig`, `net/state_sync.zig` (`InputMessage`), `net/actions.zig`, `net/cues.zig`, `net/roster.zig`, `net/description.zig`, `procgen/edit_sync.zig`, `net/session.zig` — a datagram or message from a peer, or from anyone who found the port (docs/NETWORKING.md → "Channels") | a verdict on any bytes; the ack it answers with is a packet the peer takes; reliable and unreliable messages round-trip in order; accepted input, state-sync, action, cue and edit-sync payloads encode back cleanly; a joined player's messages (custom, the edit kinds, `bye`, any kind) get past the handshake and what the host keeps stays within `session.InboxLimit`; what a copy of another version says of itself makes sentences of plain text, and it can read why it is turned away |
| `zip` | `assets/zip_reader.zig` — a kit's archive, from `import_assets` or a `fetch_asset` download (docs/ASSETS.md → "Importing a kit") | every entry it lists has a name the reader's own rule accepts (none climbs out), and reads back exactly the size it declared |
| `packed_file` | `project/packed_files.zig` — an archive in a project, which a build looks into to tell an older build from the game's own (docs/PACKAGING.md → "What is copied, and what is not") | what it says of the archive is safe to print |
| `credits` | `assets/credits.zig` — `credits.json` (docs/ASSETS.md → "Credits and licences") | every kept path is canonical and covers itself; `CREDITS.md` renders; encoded and read again: the same bytes |
| `moves` | `fighting/frame_data.zig` — `*.moves.json` (docs/FIGHTING.md) | `order`, `find`, button bits, action names, startup/active/recovery/advantage and combo scaling |
| `procgen_graph` | `procgen/graph.zig` — `*.gen.json` (docs/PROCGEN.md) | flat and spherical `surfaceAt` (deterministic), `caveAt`, `biomeAt`, materials and scatter rules; chained erosion is refused |
| `wfc` | `procgen/wfc.zig` — `*.wfc.json` (docs/PROCGEN.md) | `deadSide` and `solve`: every solved cell is in bounds, borders and adjacent sockets match, and solving twice gives the same digest |
| `procgen_edits` | `procgen/edits.zig` — `*.edits.json` (docs/PROCGEN.md) | every loaded edit passes `problem()`, `shapeDistance`, `bounds`; re-encoded and reloaded: the same bytes |
| `sound_recipe` | `sound_design/recipe.zig` — `*.recipe.json` (docs/AUDIO.md) | written back, parsed again and written again: the same bytes |
| `cue` | `cues/cue_file.zig` — `*.cue.json` (docs/PROJECT_FORMAT.md → "Cues") | encoded, read again and encoded again: the same bytes; any text is looked through for the effects it names (`effects/ahead_files.zig`), and nothing is said of one that is not there |
| `script_words` | `project/lua_words.zig`, `project/net_script_check.zig` — a script as `zigame check` reads it, never run (docs/NETWORKING.md → "What `zigame check` says") | every word is a piece of the file, in its order; whatever is said is said of a line that is there |
| `named_looks` | `project/named_looks.zig` — a scene, prefab, material, script or model's head, by its words, for the start on Direct3D 12 (docs/RENDERING.md → "Spikes") | a file names what each half of it names, and read twice nothing more; a scene is a picture with post-processing, without, or both |
| `progress` | `save/progress.zig` — `progress.json` (docs/PROJECT_FORMAT.md) | records, volumes, `formatTime`; written back, parsed again and written again: the same bytes; as a sample it has lost nothing |
| `player_settings` | `runtime/player_settings.zig` — `player settings.json` (docs/CONTROLS.md) | every player's map keeps the game's actions in the game's order, a button prompt on any device is whole characters; written back, parsed again and written again: the same bytes |
| `cube_lut` | `assets/cube_lut.zig` — `.cube` 3D LUTs (docs/RENDERING.md) | `rgb.len == size³ × 3`, `sample` stays finite on edge and extreme probes, `toRgba8` produces `size³ × 4` bytes |
| `model_picture` | `assets/fbx_textures.zig` — the TGA and BMP textures an FBX or OBJ names (docs/ASSETS.md → "FBX and OBJ") | written again as PNG, which the engine's reader must load; a size the file can't hold is refused before its memory is asked for |
| `draco` | `assets/compressed/draco.zig` — a mesh packed by Draco (docs/ASSETS.md → "Compressed models") | every triangle names a vertex that is there, every vertex has a value of every attribute |
| `meshopt` | `assets/compressed/meshopt.zig` — vertices, triangles and index sequences, with the filters; five bytes in front say what glTF's JSON would | no read or write outside what was given |
| `ktx2` | `assets/compressed/ktx2.zig` — ETC1S and UASTC textures, with and without Zstd | the picture has `width × height` pixels |
| `webp` | `assets/compressed/webp.zig` — lossy, lossless and alpha | the picture has `width × height` pixels, and is as large as its canvas |
| `packed_model` | `assets/compressed/convert.zig` — a whole glTF or GLB (no external files) rewritten as a plain `.glb` | a refusal says why; what it makes holds nothing packed, and the engine's reader takes or refuses it |
| `garment` | `cloth/garment.zig` — a `Cloth` with `preset: mesh` from a glTF or GLB (no external files), built pinned by `pin_mode` and tethered | every render mapping, triangle, edge, bend quad and tether names a particle that exists; at most `max_particles`; rest positions and masses finite; three steps leave every position and velocity finite (docs/CLOTH.md → "Limits") |
| `crowd_state` | `crowd/system.zig` `Crowds.restore` -> `Simulation.restore` -> `Units.read` — the binary crowds blob a save carries (base64) and a peer's state snapshot holds | a refused blob leaves every crowd as it was; an accepted one steps once, saves, restores into a fresh copy: the same bytes |
| `saved_coat` | `fur/codec.zig` -> `fur/pack.zig` — the changed fur an entity of a save carries (base64), taken as it is once inflated, so that its sum holds | a coat that is read has the bytes its head promised; written again and read back it has the same squares |
| `engine_release` | `package/engine_release.zig` — the latest release's `runtimes.json` as the editor's version check reads it off GitHub, and the `update_check` block of `editor.json` | a release is believed only with a plain version and a page under the repository; a kept block, sanitized, only ever opens a page under the repository and round-trips |
| `engine_list` | `package/engine_store_list.zig` — `zigame-engines.json`, the signed list of releases, read off GitHub, from the store and from beside an engine kept in a project | as it arrives nothing in it is believed; signed with the target's own key, every release it lists has a plain version, an https address and a whole digest |
| `timeline` | `story/timeline_file.zig` — `*.timeline.json`, a scene on a time line (docs/STORY.md) | the plan's rows are in order and none is over before it starts; every value, cover and camera is one there can be; played in a small world, skipped by running and skipped by a jump it leaves the same digest |
| `talk` | `story/talk_file.zig` — `*.talk.json`, a conversation | no line leads out of the file; walked as `zigame check` walks it; read line by line and hurried through with the same answers, the game's variables are the same |
| `quest` | `story/quest_file.zig` — `*.quest.json`, a quest | never more done than there is, every count a number; the same game twice gives the same digest |
| `animation_states` | `animation/states_machine.zig` — `*.states.json`, an animation state machine (docs/RENDERING.md → "Animation") | each layer has a first state; every state and parameter is found by its own name; every transition's and event's state, and every `when`, is looked up as the step and `zigame check` look them up; encoded and read again: the same bytes |
| `effect_file` | `effects/format.zig` — `effects/<name>.effect.json`, an effect (docs/EFFECTS.md) | written and read again: the same bytes; played for 24 ticks while it is thrown about, its settings as far as they go: no particle ends up nowhere, and every light, mark, beam, trail, shake and screen effect answers what it looks like |
| `old_names` | `scene/old_names.zig` — the old names in a scene, a prefab or a screen (docs/PROJECT_FORMAT.md → "When a name changes"), with made-up renames | every place it finds is in the text, each after the one before; rewritten, the file says no old name but those it lists to stay, and is the same scene |
| `old_script` | `scripting/lua_old_names.zig` — the same in a project's Lua | as above; a script that Lua takes can be read, and still compiles |
| `old_script_play` | the same — a script that the bytes choose, which says old names in the ways a game's does | it prints the same where the names are the old ones, where they are today's, and there once more rewritten |
| `old_calls` | `project/old_calls.zig` — old commands in a shell script or a workflow, whose lines go through the CLI's own parser, and old tools in `.claude/settings.json` | a script is never changed; rewritten, the settings are still JSON and name no old tool |
| `format_steps` | `project/formats.zig` — a file of an earlier format, with made-up steps (docs/PROJECT_FORMAT.md → "Every file's number") | what an upgrade writes says what a reader makes of the old file, has no step left to take, and is the same by way of the version between |
| `json_rewrite` | `util/json_rewrite.zig` — a JSON file written again after a change to what it says | unchanged it is the same bytes; changed it is JSON that says exactly that |
| `shader` | `project/shader_check.zig` and `gpu/custom_module.zig` — a custom material's shader and the module it is compiled in (docs/RENDERING.md → "Custom materials"), with a small made-up engine | nothing of the module but a name is changed and no line moves; it declares no name twice that the file declares once; a breach is said on a line the file has |
| `ui_data` | `ui/data_json.zig` — a JSON file a `List` shows (docs/UI.md → "Lists") | every row is in the table; the same rows given again are nothing new; a sort loses no row; a line cut to its room is still text |
| `ui_font` | `ui/font_metrics.zig` — a project's font, as the widths a screen is laid out by | every word has a finite width and every line a height |
| `ui_screen` | a whole screen (`ui/*.json`): `ui/layout.zig`, `ui/kept.zig`, `ui/interact.zig`, `ui/names.zig` — shown in a window of some shape, with tables and a game behind it, and worked by a pointer, keys, a pad and typing | every box is one a painter can draw and every line is text, also while it moves; a layout from nothing is the one that was kept |
| `ui_text` | `ui/edit.zig`, `ui/field_shape.zig` and `ui/text_rules.zig` — a text field: the `allow` and `pattern` of a screen's file, then a text that is typed with walks, clicks, erasing, undo and an input method between (docs/UI.md → "Typing") | the text is text and what the field allows; the caret stands between two letters and has a place in the field; every step back leads to an empty field, and every step on leads here again |
| `nav_level` | `nav/system.zig` `Navigation.tick` and `nav/questions.zig` — the bodies, agents, areas, links and doors a scene can hold, with any number in any field (docs/NAVIGATION.md) | every agent that stood somewhere still does; a way has a length; the level goes the same way on one thread and on three |
| `skeleton_body` | `physics/skeleton_body.zig` — `*.body.json`, a skinned model's physics body (docs/PHYSICS.md → "A body from a skeleton") | put on a small skeleton it is one body: each part after the one it hangs from, every number finite, every bone with the part it goes with; every mistake has its sentence; encoded and read again: the same bytes |
| `pose_file` | `animation/pose_file.zig` — `*.poses.json`, the poses kept beside a model (docs/RENDERING.md → "Poses kept as a file") | put on a small skeleton each is a clip that can be sampled: every bone it moves is there, every turn a turn, every place finite; encoded and read again: the same bytes |
| `clip_file` | `animation/clip_file.zig` — `*.clips.json`, the clips one model borrows from another (docs/RENDERING.md → "Clips from another model") | borrowed from one small skeleton by another with other names, whatever bones were paired, turned and stretched, each is a clip that can be sampled: every bone it moves is there, every key whole, every turn a turn, every place finite; encoded and read again: the same bytes |

The web page's `game.tar` reader is JavaScript (`web/zigame.js`) and is not fuzzed here;
`node tools/web/page-tests.mjs` covers it.

### What every input is held to

- **Memory:** a `BoundedAllocator` (`bounded_allocator.zig`) with a budget of a fixed floor plus
  a multiple of the input's length (`Budget`, 16 MiB + 256 bytes per input byte by default; the
  PNG target allows deflate's 1032:1). A parser whose allocation follows the file's NUMBERS
  rather than its SIZE crosses it the first time a length field is mutated, and the report names
  the request: `asked for 12884902016 more bytes holding 57742 (past the budget)`.
- **Leaks:** every allocation made during the input must be freed when the target returns —
  error paths included.
- **Time:** an input that keeps its thread on the CPU for more than 10 s is a finding (`slow`):
  CPU time, because a runner shared with other jobs stretches the wall clock and not the work,
  and ten times the slowest case any target has taken on a CI runner (a garment stepped, about
  1 s). One still running after 60 s of wall time is a hang: a watchdog thread prints the case and
  ends the process with code 3, because a hung main thread cannot report itself (in
  coverage-guided mode too, from its first input).
- **Properties:** a target answers `error.FuzzOracle` when the round trip breaks, after printing
  the first difference of the two texts. Any other error is a refusal — what a parser is for.

### Corpus mode: deterministic, in every `zig build test`

`runCorpus` runs every seed under `tests/fuzz/<target>/` as it is, then N variants made by the
mutator (`mutator.zig`) from a `std.Random` seeded once: stacked byte edits (bit flips, the
integers that break length fields in both byte orders, inserted and deleted runs, a splice with
another seed, a truncation, up to 2,000 arrays inside each other in a number's place) and, for
JSON, edits of the parsed **document** — a value swapped for a number no field can hold, a key
renamed to a component or field name, an element duplicated three hundred times — re-serialised,
so the variant still parses and reaches the loader's own checks. A seed that nests more than 64
levels gets byte edits only. Two targets bring their own structure: `png` repairs
every chunk's CRC after an edit and edits the inflated pixel stream (recompressed), and `gltf`
edits a `.glb`'s JSON chunk and rebuilds the container.

The same seed and iteration are the same bytes on every machine, so a finding is a triple:

```
fuzz: scene: asked for 12884902016 more bytes holding 57742 (past the budget)
  variant: ZIGAME_FUZZ_SEED=0x2160f022 iteration 2798 (2808 bytes)
  input: "{\"zigame_scene\":1,\"entities\":[{\"id\":2147483648,...
```

| variable | what it does |
| --- | --- |
| `ZIGAME_FUZZ_ITERATIONS` | variants per target (default 200; `nav_level`, which plays a level with each, takes one in eight: `Target.share`); also lengthens the property tests (a fifth as many cases) |
| `ZIGAME_FUZZ_SEED` | where the variants (and the property tests) start; decimal or `0x…` |
| `ZIGAME_FUZZ_ONLY` | run only these targets (names separated by spaces or commas), corpus and coverage-guided alike |
| `ZIGAME_FUZZ_INPUT` | run this one file through the target `ZIGAME_FUZZ_ONLY` names, and nothing else: how a coverage-guided finding runs again |
| `ZIGAME_FUZZ_REPRO` | make the variants up to this iteration without running them, then run only it |
| `ZIGAME_FUZZ_CURRENT` | write every input to this path before running it — after a panic, the file holds the input that crashed; with `REPRO`, it is how a reported variant becomes a file |

So a finding becomes a regression file in two commands:

```bash
ZIGAME_FUZZ_ONLY=scene ZIGAME_FUZZ_SEED=0x2160f022 ZIGAME_FUZZ_REPRO=2798 \
  ZIGAME_FUZZ_CURRENT=tests/fuzz/scene/repro-entity-id-2147483648.json tools/zig build fuzz
# list it in tests/fuzz/corpus.zig; `fuzz: every seed reaches ...` fails until the parser is fixed
```

**The corpus** is `tests/fuzz/<target>/`, embedded through `tests/fuzz/corpus.zig` (the
`fuzz_corpus` module: a compile input, so a new seed re-runs the tests). A test walks the folders
on disk and fails when a file is not listed, and another fails when a seed does not reach the
parser's far side — a seed refused on its first byte explores nothing — unless its name starts
`refused-`. A reproducer is `repro-<what>.<ext>` and may be accepted or refused, never a finding.
`tests/fuzz/.gitattributes` keeps git from converting line endings in there (the CRLF tilemap is
a seed on purpose).

### Coverage-guided: `zig build fuzz --fuzz=<limit>` (64-bit Linux)

Every target also has a `std.testing.fuzz` test (`fuzz.smithOne`): in a plain run it replays the
seeds once; under `--fuzz` the compiler instruments the test binary and Zig's fuzzer drives it,
with the same verdicts. On this Zig pin `--fuzz` exists only off Windows (`--fuzz not yet
implemented for windows`) and on 64-bit hosts; `--fuzz=200K` runs that many inputs of each
fuzz test, in one process, and bare `--fuzz` runs until stopped, one process per core, and serves
a web UI. `ZIGAME_FUZZ_ONLY` picks the targets. Pass `-Dgpu=false` on a machine without the
design system's dependencies: the fuzz step is core tier. The step builds with LLVM on purpose:
the self-hosted x86_64 backend emits no coverage points and the run ends in `corrupted coverage
file: pcs_len was zero`. Coverage-guided mode mutates bytes near the seeds; the structure-aware
edits are corpus mode's, which is why both run.

A target may do less with an input there (`Target.run_guided`), and `ZIGAME_FUZZ_INPUT` runs a file
both ways. `nav_level` does: it plays a level on one thread, with two tiles at first and 40,000 pieces a
tile instead of 150,000. The threads of an instrumented binary all count in the same counters and hold
each other up: three take longer than one, and a dense level went past the 10 s an input may take.

A finding ends the run. Zig keeps the input in `.zig-cache/f/crash` (a little-endian u32
length, then the bytes the target was given), and a hang is named by the watchdog, as in corpus
mode. `tools/ci/fuzz.sh` prints that input in base64 and the command that runs it again:

```bash
ZIGAME_FUZZ_ONLY=png ZIGAME_FUZZ_INPUT=fuzz-finding-png.bin tools/zig build fuzz
```

**In CI**, the nightly run: `tools/ci/fuzz.sh` builds the instrumented binary once, then runs
the targets that share a budget in `tools/ci/fuzz_budgets.txt` together, for that many inputs
each. A run that ends its budget passes and prints each group's runs and coverage; only a
finding fails. The budgets are measured: on a runner three times slower than the machine they
were measured on, the whole step (the corpus pass, the build and these runs) ends within a third
of its time limit. A run still going at `GUIDED_MINUTES`, counted from the step's start and set
below the step's limit (which is there for a hang), stops and passes with a warning that names
the targets it did not finish. No pull request runs it: it takes far longer than a few
minutes, and what it finds is most often in code the pull request did not touch.

### Property tests

`properties_tests.zig`, in the same step, checks the formats the engine writes against random
values, not files:

- **scene JSON:** random worlds generated from the Component Registry's descriptors
  (`world_gen.zig` — every field at its range's ends, zero, the largest and smallest floats,
  subnormals, strings of exactly the capacity with every JSON escape, full row tables, sparse ids
  up to the bound, shuffled sibling and root orders) saved, loaded and saved: the same bytes and
  the same state digest; and worlds holding bytes that are not UTF-8 still save as a scene that
  loads;
- **the prefab pair:** random prefabs instanced one to three times, then overridden, given and
  stripped of components, renamed, pruned and added to, collapsed, expanded and collapsed again;
- **PNG:** random pictures, filters and compression levels, every pixel back;
- **`.replay`:** random recordings of every row kind, every row back.

### Adding a target

A file under `src/fuzz/targets/` exporting a `fuzz.Target` (a name, the format the mutator
should assume, a `run` function, and optionally a budget, a dictionary of tokens, a `repair` and
a structure-aware `mutate`), a line in `targets.zig`'s `all`, a folder of seeds under
`tests/fuzz/` listed in `corpus.zig`, its two tests in `fuzz_tests.zig`, and its number of
coverage-guided inputs in `tools/ci/fuzz_budgets.txt` (`bash tools/ci/fuzz_test.sh` fails without
one). Seeds should be small (a few KiB) and should each reach a different part of the parser.
The coverage-guided fuzzer hands over up to 64 KiB, whatever `max_input_bytes` says: a target that
can't take that much reads only the start of it, and a test gives every target one that long.

### What it does not cover

Native only: the browser build is `wasm32`, where `usize` is 32 bits, and an addition such as a
PNG chunk's `pos + 12 + len` can wrap there and not here. The two such sums the fuzz stream
noted (the PNG chunk offset, the GLB chunk length) are fixed and have hostile-input tests that
`zig build web-test` runs as wasm32 (table above); a length a FILE supplies is checked with
`util/span.zig`'s `fits` (`start <= total and length <= total - start`), never with a sum. A
type that std picks by the width of `usize` is as easy to miss: `std.math.log2_int(usize, …)`
answers a `u6` here and a `u5` there, so name a type for it before you add to it. The rest of the
web build's checks (`node tools/web/…`) run real projects, not hostile ones.

## The window on Linux

What only a compositor can show is checked in a headless nested session, never on the desktop
you run from: labwc on wlroots' headless backend (Wayland) or Xvfb with openbox (X11), the
editor's ReleaseFast build on Mesa's lavapipe, a scratch HOME and settings, and every tool from
nixpkgs through `nix shell` (`tools/linux/nested_session.sh`).

- `tools/linux/titlebar_double_click.sh [wayland|libdecor|x11]...` double-clicks the title bar's
  empty strip with a virtual pointer, checks that the window then fills the output (from a
  picture over a magenta desktop on Wayland, `_NET_WM_STATE` on X11), double-clicks again and
  checks it restored, under SDL's xdg-shell path, its libdecor path and X11. The double-click on
  a draggable area is SDL's (`SDL_OnWindowDraggableAreaPressed`): it takes the press that would
  start a move.
- `tools/linux/window_corners.sh <out>` opens a project at scale 1.75 over a magenta desktop and
  writes the window's four corners as PNGs. It fails unless the pixels along each corner's
  diagonal that lie outside the frame's arc are the desktop, whatever the window draws inside
  its frame, and no desktop pixel shows inside the window (docs/RENDERING.md → "The window's
  corners").

## CI

`.github/workflows/ci.yml` runs on every pull request, on every push to `main`, every night and by
hand. Someone waits for the first two, so they run what the change itself asks for, on Linux, in a
few minutes, and the night runs everything (`tools/ci/modes.sh`, `bash tools/ci/modes_test.sh`):

| A run | does |
| --- | --- |
| of a pull request, and of `main` after its merge | `tests near the change`: the tests nearest the changed files, on a software GPU. `linux checks`: the format, and each only for a change that needs it, zigame's build with its play tests, the compile for Windows and macOS, the tools' tests, `web-check` and the docs checks |
| every night, and by hand | everything: both tiers of tests on Linux and Windows, zigame with its play tests on both, the core tier and those on a Mac too when `MAC_CHECKS` is `on`, the benches and 5,000 variants of every fuzz target; at night the coverage-guided fuzzer too, and the whole GPU tier on Windows |

**A change that may break a test far from it** (the renderer, a component, the editor's frame, the
build) gets everything before its merge by hand: `gh workflow run ci.yml --ref <branch>`. **What fails
at night** is fixed, or the change that brought it taken back, before anything else merges, and no
release is built from a commit whose whole GPU tier did not pass (`tools/ci/release_gate.sh`:
docs/PACKAGING.md → "The engine's release"). The nightly run is scheduled for 01:17 UTC and starts
hours later, whenever GitHub gets to it. Its GPU jobs run three at a time on Linux and five on Windows,
where three of the core tier's jobs run at once, so a whole run never holds all twenty of the runners
that pull requests wait for.

**What a change needs.** The `changes` job reads the paths a change touches against its
base, and `tools/ci/changes.sh` says which checks they need. The first rule a path matches wins:

| A change to | needs |
| --- | --- |
| `src/` | the tests nearest it; zigame's build, its play tests, the server program's build and the compile for Windows and macOS; the docs checks; `zig build web-check` and `node tools/web/check.mjs --no-browser` |
| `docs/*.md` | the docs checks, the tools' tests, and the tests that read these docs (the engine embeds them) |
| `README.md`, `AGENTS.md`, `CHANGELOG.md`, `CONTRIBUTING.md`, the rest of `docs/`, `.github/*.md` | the docs checks and the tools' tests |
| `THIRD_PARTY_NOTICES.md`, `LICENSE` | the tests that read them |
| `web/` | `zig build web-check`, `node tools/web/check.mjs --no-browser` and the tests that read it |
| `tools/web/` | `zig build web-check` and `node tools/web/check.mjs --no-browser` |
| `tools/perf_check/` | `zig build test:rest`: the tools', perf-check's and the server's tests |
| `tools/server/*.zig` | the tools' tests; the builds and compile checks of a change to `src/` (`link_check.zig` reads the server program) |
| `.github/workflows/release.yml`, `tools/ci/release_*.sh`, `tools/ci/channel_pre_test.sh`, `tools/ci/engine_list_test.sh`, `tools/ci/old_games.sh`, `tools/ci/defender.ps1`, the rest of `tools/`, `src/CLAUDE.md`, `src/*/CLAUDE.md` | the tools' tests, `zig build test:tools` |
| `game/`, `vendor/`, `tests/`, `assets/`, `build.zig`, `build.zig.zon`, `.zigversion`, `.gitattributes`, `tools/zig*`, the rest of `tools/ci/` and `.github/workflows/`, `.github/actions/` | all of the above: it can reach any test |
| `CLAUDE.md`, `.claude/`, `.gitignore`, `flake.*`, `Taskfile.yml`, the rest of `.github/` | nothing |

The docs checks are `zig build changelog -- check` and `zig build docs-site`. Several paths add up. A
path no rule names needs everything, and `bash tools/ci/changes_test.sh` fails until a rule names it;
run it after you change the table. The scripts' own tests (`tools/ci/*_test.sh`, `tools/mac/*_test.sh`)
run in the `changes` job: seven that read files outside `tools/` every time, the others when a script or
a workflow changed.

**The tests nearest a change.** `tools/graph plan` orders the test files by how many imports lie
between them and a changed file: first the tests of the file's own family (for `chat_transcript.zig`,
each `chat_*` test file that reaches it), then the test files of what imports it, and so on, the
quickest first among equals. A test file that asks a changed file's type for its fields
(`std.meta.fieldNames(gltf.Primitive)`) comes before all of those: it holds a list against them, and one
field more breaks it. A test file that takes its tools from another test file is as near as that
one, so a slow file can be made into several. It takes as many as four processes run in two minutes by lavapipe's
measured times, and one job runs them in that order, in one binary: `zig build test:engine` holds the
core tier's tests too. After two minutes no test starts (`-Dtest-seconds`, "Shards" above), as a
test nobody has timed may be slow. A test that has started is not stopped, so a file that takes longer
than the two minutes goes in only when its tests are short (15 seconds on average), or when it is of
the change's own family or imports a changed file. What was left out is the night's: the `changes`
job's log names the files the plan had no time for, and the job's last step the files whose tests did
not start.

**A change's own tests run before all of these:** the ones it adds, then the ones it edits, each by
itself (`-Dtest-own`). `tools/ci/own_tests.sh` reads their names from the diff, and the plan takes a
changed test file in whether it fits or not. None of them starts after four minutes, and the two
minutes of the others begin when they are done: slow new tests take no time from the tests that always
run. One that did not start, because the ones before it took too long or because Linux does not build
it, is named in a warning on the run's page: the job is green all the same, and says nothing about that
test. Run it by hand:
`tools/zig build test:engine -Dtest-filter=<its file>`.
`tools/ci/plan.sh` turns the plan into flags (`bash tools/ci/plan_test.sh`). For any change under `src/`
it adds the tests that hold a budget or a whole list over one of the engine's tables (recipes, features,
components, settings, tools, commands), because a row added anywhere can break one of them, and the tests
that read all of `src/`, which a line in any file can break: `tools/ci/plan.sh --tables` prints them all.
They come before the changed files and count as no change (`--also`), so the tests named like them stay
as far away as they are. A new test of either kind goes in that list, in a file that takes a second or
two. The recorded picture of the features sheet comes with a change to `src/project/features.zig` alone.
To see what a change would run by its imports alone:

```bash
tools/graph plan --tier all --shards 1 --procs 4 --budget 120 \
  --weights tools/test_runner/slow-tests-lavapipe.tsv src/gpu/culling.zig
```

A test that opens the source tree when it runs (one that names `"src"` in a string: the scans for
blocking calls, libc's environ, shader writes) is as near to any change as a test that imports it:
keep such a scan in a small file of its own (`*_scan_tests.zig`), apart from tests that draw. A
file under `src/` that is not Zig (a shader, a fixture) is followed through the Zig files that
`@embedFile` it. One nothing embeds (a C source build.zig compiles, a note) can reach any test, as a
change to the build can: the plan then takes the nearest and the quickest files of the whole engine,
and a notice on the run says how many it left and how to run them all. A test file no filter can
find could never be picked, so the plan fails on one by name ("A test file a filter cannot find"
above).

**The core tier at night** runs in two or more jobs a system, each `zig build test:core` with a list of
`-Dtest-filter` words from `tools/graph plan --shards N`, which splits the test files by the runner's
own weights (`--weights`: the lavapipe, WARP and Mac files, "Shards" above). There are as many jobs as it
takes for none to be dealt more than ends in its time on a slow machine (`--most-seconds`,
`tools/ci/plan.sh`): of two Windows machines in one night one took twice the other's time for the same
tests. So a tier that grows gets another job, not a job that is cut off. One more is made, too, where a
shard's words no longer fit on a Windows command line. A job splits its share
again, into a process per core ("Shards": `-Dtest-jobs` is the cores unless given), so its steps are
`run core tests, shard 3/4`. The job tells `zig build` to run as many steps at once (`-j`): unasked it
runs one fewer than the cores, and the last shard would begin only when another has ended.
`--summary new` prints each step it built or ran and how long that took; each test's time is in the
job's `core-test-times` artifact, and the `Test times` step names the test a job that ran out of time
was in.

**The checks of each system.** `linux checks` builds zigame and runs **`zigame test`** for every
template and example, the Phase 13 gate and a determinism check that replays the platformer twice and
diffs the per-frame digests (`tools/ci/harness.sh`). It builds `zigame-server` too (`zig build server`),
which fails when one of its commands reaches graphics code. Two compile checks stand in for the systems a
pull request does not run on: `zig build check -Dtarget=x86_64-windows-gnu`, zigame's code for
Windows as far as the compiler's errors go, and `zig build mac-check`, the core tier's tests compiled
and linked for macOS. At night it adds `zig build test:rest` and the benches (`tools/ci/bench.sh`: the
counts and the report's shape gate, three timed samples are printed, then the same for the scale
scene, `zig build fixtures -- --scale`, 10,502 entities: "Targets" above), and `windows checks` and
`macos checks` do the same there. `CI` being set turns frame budgets into measurements.

**Fuzzing** is the night's (`tools/ci/fuzz.sh`): 5,000 variants of every target, then the
coverage-guided fuzzer, each target for its own number of inputs ("Fuzzing" above → "In CI"). Only a
finding fails it. The seed is printed with the command that reproduces a finding. The nightly run
takes its run number, so it reaches new variants every night, and what it finds becomes a fix with its
repro; a run by hand takes a fixed one (`FUZZ_SEED`, the harness's default `0x2160F022`), so on a branch it
fails only for what the branch brought. A pull request that changes a parser runs that parser's
targets over their corpus with the tests nearest it.

**The Mac.** GitHub often has no Mac free for hours, and what waits for one ends as failed without having
begun. So every check on a Mac is off until the repository's variable `MAC_CHECKS` is `on`:
`gh variable set MAC_CHECKS --body on`, and `gh variable delete MAC_CHECKS` turns them off again. That
goes for the jobs below and for what a trial of the release does on a Mac; a release itself is always
built, signed and tried on one. While they are off, nothing tries the release's build on a Mac before its
tag: turn them on the night before a release that had no candidate, or run the core tier on a Mac of your
own. `linux checks` still compiles and links that tier for one.

`macos-latest` is an arm64 Mac, and the core tier runs there in shards at night, so the
code under `builtin.os.tag == .macos` runs and the tests that run only on a
Mac do: the ad-hoc `codesign` of a launcher copied out of `zigame.app` (with a stand-in
codesign), the updater refusing an unsigned app at the real `codesign --verify`, the folders in
`~/Library` each per-user file lives in, miniaudio built with CoreAudio, a disk that ignores case (a
project and an output named in another case still keep the bundle out of its own copy), and the
updater's handover, whose ticket is a file lock. Beside it, `macos checks` runs the play
tests, the gate and the determinism check (`tools/ci/harness.sh`),
then `tools/ci/mac_app.sh` packages the platformer as a person ships it from a Mac and checks it
as macOS does. The `.app`'s `Info.plist` passes `plutil -lint`, its `CFBundleExecutable` is the
one file in `Contents/MacOS` and an arm64 Mach-O, the game is in `Contents/Resources`, and its
ad-hoc signature holds under `codesign --verify --strict --deep`. The folder bundle, the `.app`
and the single file each play two seconds headless, with `HOME` in the job's own folder (`bash
tools/ci/mac_app_test.sh` tests the script with stand-ins). A single file does not pass `--strict`
(its payload comes after the signature), and it plays. Only the GPU tier's Mac code (the Metal
surface, the editor's macOS look and keys, the windows) runs on no runner.

A Mac runner has three cores, so a job there is three shards, and `-j` has all three run at once:
unasked, `zig build` runs one step fewer than there are cores, and the last shard began when the others
had ended. The stack trace the tests' allocator keeps of every allocation is read off the frame
pointers on a Mac (`debug` in `tools/test_runner/runner.zig`); std's own way there looks every frame of
each one up in the binary's DWARF anew. Each job prints its slowest tests and uploads every test's
time as `core-test-times-macos-<job>`, as the GPU jobs do.

**The GPU tier on a software GPU.** The runners have no graphics card, so the GPU tests run on a
software one: Mesa's lavapipe
(Vulkan) on Linux, installed by the job as `mesa-vulkan-drivers`, and WARP (Direct3D 12), which
Windows has, on Windows. For a headless benchmark on a hybrid machine,
`ZIGAME_ADAPTER=low-power` asks for the energy-saving GPU without a software fallback.
This is a preference. Check the adapter name in the log before comparing cards.
`ZIGAME_ADAPTER=software` makes every headless device take wgpu's
fallback adapter (the CPU kind) even on a machine that has a GPU beside it, and turns "no
adapter" from a skip into a failure of every GPU test, so a runner whose driver did not install
fails instead of passing on skips; an unknown value is refused (`gpu/headless.zig`).

**The other kind of card.** Fog, clouds, rain with its wet ground, and fur at `auto` draw more on a card of its own than
on one inside the processor or in software (`adapter_class.isOwnCard`), and a test that names no quality tests only what
its own machine is given: no machine of CI's is ever given a card's. `-Dtest-card=own` has the card count as one of its
own, `-Dtest-card=shared` as one inside the processor, whatever it is; any other word stops the build. `ZIGAME_CARD=own`
does the same for `zigame screenshot` and every other headless device. What a driver gets wrong still goes by the
adapter there is. Run the tests of those four both ways, and name the quality in a test of what only one of them does:

```
tools/zig build test:engine -Dtest-card=own -Dtest-filter=air_ -Dtest-filter=clouds -Dtest-filter=downfall -Dtest-filter=wet_ground -Dtest-filter=fur_
```

- **Linux** runs all of `test:all` in six jobs that split the binary's 24 shards
  (`-Dtest-part`, "Shards" above): the first runs `zig build test:all`, which compiles the
  browser game too, and the others `zig build test:engine`, the engine's test binary alone. They
  deal the shards by lavapipe's own weights (`-Dtest-weights`, "Shards" above).
- **`gpu ubuntu shaders`** then has a headless Chrome read every shader those six drew with, since
  browsers refuse some that wgpu-native takes (docs/WEB.md → "Shaders").
- **Windows:** WARP draws about eight times slower than lavapipe, so a run by hand runs one job of
  the tier's tests whose code is Windows' own, listed in
  `tools/ci/gpu-windows-own.txt` as `-Dtest-filter` words: the device and its surfaces on
  Direct3D 12, the window code (`platform.`), the game window (`runtime.`), packaging
  (`package.`) and the window icon, in Windows' own windows (`tools/ci/gpu_windows_own_test.sh`
  checks every word names a module or a test file the run has the time for, and the run itself fails on one that names no test).
  The `gpu.d3d12_fxc_*_tests`, every shader through Direct3D 12's old compiler, are not in the list:
  they take over an hour, more than that run has, and the nightly run has them. Each of their steps says
  its name and its time, and one that isn't done after 30 minutes ends the test with its name.
  The nightly run runs all of the tier there in ten jobs of three shards, dealt by WARP's own weights; a run by hand does too with
  `-f windows_full=true`. Five of them run at once, and the night ends with the last. A file is never split, so a job takes at least as long as its heaviest one
  (`tools/test_runner/slow-tests-warp.tsv` has them in order).
- `-j4` runs a Linux job's four shards at once (unasked, `zig build` runs one step fewer than the
  machine's cores); the nightly Windows jobs pass `-j3`, since four shards at once on WARP ran a
  runner out of memory.
- A pane test's frame waits for the GPU to finish the frame two before it (`pane_test_harness`'s
  `close`), as a window's present does with two frames in flight: on a software adapter nothing
  else holds a test back, and a test that recorded frames faster than they were drawn kept every
  frame's capture targets alive until the runner ran out of memory.
- A pane test's frames are only measured unless it asks (`Harness.drawn`, false by default): laid
  out, answering input, every draw call a no-op. A test that looks at pixels, or counts what drawing
  makes, sets `harness.drawn = true` a frame before the one it needs (a blur shows a frame late);
  `Harness.readback`, the one way to the pixels, fails on a frame that was not drawn.
  `Harness.resize` gives the open window another size.
  A test over the live preview that asks nothing of the renderer in between sets `scene.renders = .when_drawn`:
  a frame that is only measured then keeps the game's picture it has. What is drawn for a person to look at and
  checked by nothing goes through `review_pictures.zig`, which draws and writes it with `ZIGAME_UI_SHOTS=1` only.
- `SDL_VIDEO_DRIVER=offscreen` gives the HUD and the editor's panes the hidden window they draw
  through on every job that runs them: with no display and no such driver, the pane tests skip.
  On macOS it is `SDL_VIDEO_DRIVER=dummy`: SDL gives an offscreen window an OpenGL context there,
  which fails, so every pane test skips. The two window-icon tests and the window-surface test skip
  under both, which have no window icons and give a window no native handles
  (`platform/window_test_support.zig`); the Windows set runs them.
- Each job writes every test's time (`-Dtest-times`), prints `tools/ci/test_times.sh`'s summary
  even after a time-out (the processor, each shard finished or the test it stopped in, each test whose process
  ended in it, the slowest, then each shard's peak memory and the tests that added to it or raised
  it the most), and uploads the files as `gpu-test-times-<os>-<job>`.
- Compare two runs' times on Windows only when both had the same processor (`processor.txt` beside the
  times): GitHub's runners have different ones. On the AMD EPYC 7763, which has no AVX-512, a quarter of the
  editor's tests, those that draw its panes, take 3 to 14 times as long as on an Intel one with it, in
  processor time too; most of the renderer's own take about the same on both.
- The pictures are held to the same tolerance as on a GPU ("Pictures"); there is no set of
  pictures per adapter. lavapipe runs with `GALLIVM_PERF=no_aos_sampling`: by default it filters
  an 8-bit texture in 8-bit fixed point, so a few of the comparisons FXAA's edge search makes
  close to its threshold (within 2 %) go the other way, and gate 22's toon bands land a few
  pixels off; filtering in float, as a GPU does, it draws the recorded pictures.
- What a software adapter cannot do, its tests skip there, each saying why: gate 25b draws its
  million instances in seconds a frame, so it draws two frames a run (`frameCount`), which every
  check needs, and skips its three swarmling tests, up to 64 M triangles a frame; and lavapipe
  rounds BC5's steps down to 8 bits, so the block texture test checks BC7 there and BC5 on a GPU.

A run by hand with `gpu_only` runs this tier alone on any branch:
`gh workflow run ci.yml --ref <branch> -f gpu_only=true`. The same run on a Linux machine,
beside its own GPU or without one:

```bash
ZIGAME_ADAPTER=software ZIGAME_BACKEND=vulkan SDL_VIDEO_DRIVER=offscreen \
  GALLIVM_PERF=no_aos_sampling tools/zig build test:all -Dtest-filter=headless_tests
```

It needs Mesa's Vulkan drivers (`mesa-vulkan-drivers` on Debian and Ubuntu). On Windows,
`ZIGAME_ADAPTER=software ZIGAME_BACKEND=d3d12` runs on WARP.

**The two checks `main` requires**, `ubuntu-latest` and `windows-latest`, are one job each that
passes when every job of its system passed or had nothing to do, and fails when `changes` did
not finish or any of them failed. A pull request has no Windows job, so `windows-latest` is skipped
there, which GitHub counts as passed. `macos-latest` is the same for the Mac's jobs; `main` does not
require it. They are given the results alone: the outputs of `changes` hold each system's lists of
tests, longer together than one variable may be on Linux (`bash tools/ci/closing_jobs_test.sh`).
A new push to a pull request cancels its running CI; no other run is ever cancelled.

**A compile error fails once.** Every job fetches the packages in a step of its own
(`.github/actions/zig-setup`), and every `zig build` goes through `tools/ci/retry.sh`, which
runs it again only when Zig's fetch printed a network failure at a `build.zig.zon` line (a
dropped connection, a mirror's 502), with a `::warning::` that names it; a compile error or a
failing test fails at once, even one that prints the same words, and so does a build that runs
past its limit, after printing every process still alive (on a Mac with the stack of each test
process, which names the test that never ended) and stopping its own, each parent
before what it started: a build runner whose test process ends first starts another, and the
times files would show a test that ended its process (`bash tools/ci/retry_test.sh` tests
it). It keeps that limit's clock itself, so it holds on a Mac too, which has no `timeout`
command (`timeout` stays as a backstop where there is one). No other failure in CI is ever
run again. On
Windows, Defender's real-time scanning is off for the job when it was on; a runner whose
Defender is not running, or refuses, goes on with a warning (`bash tools/ci/defender_test.sh`,
with pwsh). The files of a release are looked at with it on (docs/PACKAGING.md → "What signs a
release").

**Two caches a system.** The packages with Zig's global cache, and the build cache `.zig-cache/`:
every job restores them, and the system's checks job saves them (`.github/actions/zig-save`), at night
and, for Linux, on a push to `main` that finds one missing for the packages it pins
(`tools/ci/caches.sh`, `bash tools/ci/caches_test.sh`). Saved on every push, they pushed each other out
of the 10 GB the repository holds, and each job fetched and compiled it all again. The job that saves
a build cache starts from an empty one: nothing in one is ever thrown out, and saved over and over it
grew to 4.6 GB, half a minute to unpack in every job. Linux builds for any x86-64
CPU (`-Dcpu=baseline`, as Windows' `-Dtarget` does): the runners differ in CPU, and what one
built for its own is a cache miss on another.

**A package site that is down does not stop CI.** When the packages cache misses,
`tools/ci/packages.sh restore` takes the missing packages from this repository's release
`ci-packages`, one asset per set of pins (named by the digest of the hashes the manifests name),
and moves a package into `zig-pkg/` only when Zig's own hash of it (`zig fetch --debug-hash`) is
its name; with no asset for these pins it says so, and the build fetches from the network as
before (`bash tools/ci/packages_test.sh`). After a pin changes, `tools/ci/packages.sh pack` on a
`zig-pkg/` that Linux and Windows builds have filled writes the new asset, with
`THIRD_PARTY_NOTICES.md` beside the package folders, and `verify` checks it.

**No CI step discards a stream.** An early version piped the replay runs through
`2>/dev/null`; a Linux-only panic then showed up as a bare `exit 1` with no message
anywhere, and cost a whole cycle to diagnose. Every run now writes `runN.out`/`runN.err` and
prints **both** when it fails. If you add a step here, keep that: the point of CI is the
message, not the exit code.

The steps write `ci-projects/`, `runN.*`, `bench-*`, `scale-*` and `fuzz-*` at the repo root.

### Running the Linux job locally (Docker)

GitHub Actions is billed per minute and not always available, so the Linux runner's work is
reproducible in a container from any machine with Docker. From the repository root, in Git
Bash (or any POSIX shell), on the commit you want to check:

```bash
git archive --format=tar HEAD | docker run --rm -i ubuntu:24.04 bash -c '
  set -euo pipefail
  apt-get update -qq && apt-get install -y -qq curl xz-utils git ca-certificates >/dev/null
  mkdir /w && tar -x -C /w && cd /w
  tools/zig_bump.sh
  export PATH="$(dirname "$(tools/zig --where)"):$PATH"
  zig fmt --check build.zig src/ game/
  zig build test --summary all
  zig build
  bash src/ops/gate13/project.sh zig-out/bin/zigame ci-projects/gate13-bug
  if zig-out/bin/zigame test ci-projects/gate13-bug --filter enemy; then echo "guard passed on the bug"; exit 1; fi
  bash src/ops/gate13/project.sh zig-out/bin/zigame ci-projects/gate13 --fixed
  zig-out/bin/zigame test ci-projects/gate13
  for t in empty sandbox3d platformer top_down_2d; do zig-out/bin/zigame new "ci-projects/$t" --template "$t" && zig-out/bin/zigame test "ci-projects/$t"; done
  echo "linux job: ok"'
```

`git archive` sends the committed tree only — no `zig-pkg/` junction, no Windows
`.zig-cache/`, nothing uncommitted — and the container fetches every package itself (the
FreeType line is CI's mirror seed: Savannah 502s for hours). The container has no GPU
adapter, so pixel and golden assertions skip exactly as they do in the Linux checks job, and the
`CI` variable is unset, so frame budgets are asserted: add `-e CI=1` after `docker run` to
measure them instead, as the runner does. The last line printed is `linux job: ok`.

### Traps

- **On Windows, a `zig build` whose output goes through a Git Bash pipe (`| tee`, `| grep`), or
  into Git Bash's own window, can stop with exit code 3 and no message** once a step prints
  more than 64 KiB at once, as a failed test step's captured output does. Such a pipe is
  asynchronous, and Zig's standard library ends a program whose write to one does not finish
  at once ([ziglang/zig#35603](https://codeberg.org/ziglang/zig/issues/35603)). Run it from
  `cmd`, PowerShell or Windows Terminal, or send the output to a file and read that:
  `tools/ci/retry.sh` and `tools/verify.sh` do (`bash tools/ci/retry_test.sh` tests it).
- **A log shown with `tail -f --pid` can miss its last lines**: the tail of Ubuntu 26.04
  (uutils, on `ubuntu-latest`) now and then stops before it has printed them. `tools/ci/retry.sh`
  prints the log with `cat` from an offset only it moves, and once more after the command ends.

## How to test: what to run

Moved from AGENTS.md.

The engine and a game built on it are tested differently, and neither substitutes for the
other (docs/TESTING.md → "Two kinds of test: the engine's and a game's").

- **The engine** is Zig unit tests: `test` always, `test:all` when a GPU or editor layer
  changed, `web-check` when the core tier did. A change that could cost frame time runs
  `tools/zig build perf-check -Doptimize=ReleaseFast` on a test machine; a change to
  a reader of project files runs `tools/zig build fuzz` longer than the default.
- **The editor's own UI** is measured: `zigame ui dump` / `ui lint` (or `/ui-dump` in the
  chat) name the widget, its source line and how far off it is. Read
  `src/editor/CLAUDE.md` before adding a row or changing the chrome
  before touching the window's surfaces.
- **A game** is verified by playing it — `inject_input` → `step` → `events` / `get_state` /
  `probe_pixels` → `screenshot` — with answers as numbers you can quote (a state digest, an
  event trace, luma over a rectangle). Injected input lands on the next stepped frame. What
  should keep working becomes a `tests/*.lua` play test, what should stay fast a bench
  baseline, a bug a `.replay`.
- A destructive op's return value is not evidence: read the result back from where a person
  would — the file on disk, `git log`, the world.
- Every fix ships with a test that failed before it, and every phase gate is a headless
  scenario test (`gate_<n>_tests.zig`) written before any live drive.
- A test that makes allocations fail (`FailingAllocator`, `checkAllAllocationFailures`) counts
  them on `steady_memory.allocator` (`src/util/steady_memory.zig`). Zig's test allocator grows a
  block in place when the memory beside it happens to be free, so on it the count differs from
  run to run and such a test fails now and then. `steady_memory_tests.zig` scans `src/` for one
  that counts on another.
- A test listens on the loopback only. In a test build a match binds `127.0.0.1`, and a listener that
  asks for more is refused and fails the test (`src/util/listen_address.zig`): Windows asks the person
  about each new program that listens to the network, and every build of the tests is one.

