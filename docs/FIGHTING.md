# The fighting kit

What the Afterimage example is built on. A fighting game's rules are **data** — a moveset file per character — and a
**deterministic integer simulation** that steps two fighters a frame at a time. The same bits
come out natively and in the browser, so rollback netcode, replays and the agent's
"did my change make that move two frames faster" all rest on one number: the digest.

| Piece | Where | What |
|---|---|---|
| Motion inputs | `src/fighting/motion.zig` | numpad directions relative to facing, the input buffer, commands |
| Frame data | `src/fighting/frame_data.zig` | the `*.moves.json` format and its parser |
| The match | `src/fighting/match.zig` | two fighters, one frame: decide, advance, hit, push, settle |
| Training | `src/fighting/training.zig` | measured frame data, the advantage readout, the dummy |
| In a scene | `src/fighting/system.zig`, `components/fighter.zig`, `components/fight_stage.zig` | the `Fighter` and `FightStage` components and their system |
| Presentation | `src/fighting/camera.zig`, `components/fight_camera.zig`, `debug_draw/builder.zig` | the `FightCamera`, the `hitboxes` overlay layer |
| Animation | `src/fighting/animation.zig` | the clip and clip frame a fighter's model shows, from the fight's state |
| Checking | `src/project/fight_check.zig` | `zigame check` on movesets, fighters and stages |

## Units and frames

- **Distances are integers**: a `Unit` is 0.1 mm (10 000 to the metre). The moveset file says
  metres (`0.35`); the parser rounds once to Units. Velocities are Units per frame; gravity
  and friction Units per frame per frame. No float touches the simulation, so native and
  wasm32 agree bit for bit — `fighting/match_tests.zig` pins a seeded one-minute match to one
  digest and `zig build web-test` runs the same test in Node.
- **Frames are 1-based**, as the fighting-game community counts them: frame 1 is the first
  frame of a move, and a move's **startup** is the frame its first hit box appears. A move of
  `frames: 16` whose hit box shows on frames 5–7 has startup 5, active 3, recovery 9, and the
  fighter acts again on frame 17.
- **Advantage** is the defender's stun minus the attacker's frames left when the first active
  frame connects: `hitstun − (frames − startup)`. Hit-stop freezes both and does not count.

## The moveset file

A plain JSON file under `assets/` whose name ends in `.moves.json`. Everything but `moves` has
a default.

```json
{
  "name": "Rei",
  "health": 1000, "meter_max": 1000,
  "walk_forward": 0.035, "walk_back": 0.028,
  "jump_velocity": 0.12, "jump_forward": 0.03, "gravity": 0.0045,
  "friction": 0.001, "knockdown_frames": 40, "landing_frames": 3,
  "buttons": "LMHS",
  "actions": ["light", "medium", "heavy", "special"],
  "standing":  { "hurt": [[-0.25, 0, 0.5, 1.7]], "push": [-0.2, 0, 0.4, 1.6] },
  "crouching": { "hurt": [[-0.28, 0, 0.56, 1.0]], "push": [-0.22, 0, 0.44, 1.0] },
  "airborne":  { "hurt": [[-0.25, 0.2, 0.5, 1.3]], "push": [-0.2, 0.3, 0.4, 1.1] },
  "scaling": { "full_hits": 2, "step": 10, "minimum": 30 },
  "moves": [
    {
      "name": "5L", "command": "L", "level": "normal", "from": ["standing"], "frames": 16,
      "boxes": [{ "frames": [5, 7], "kind": "hit", "box": [0.2, 1.1, 0.55, 0.25] }],
      "hit": { "damage": 30, "hitstun": 14, "blockstun": 10, "hitstop": 8, "pushback": 0.012 },
      "cancels": [{ "frames": [5, 12], "into": ["special", "super"], "on": ["hit", "block"] }]
    }
  ]
}
```

- **A box** is `[x, y, width, height]` in metres in the fighter's own space: `x` forward from
  its origin (mirrored when it faces left), `y` up from its feet, (`x`, `y`) the corner at the
  back and the bottom.
- **Stances** give the hurt boxes and the push box the fighter shows when no move says
  otherwise. A move's own `hurt` or `push` boxes replace the stance's on their frames.
- **`buttons`** are the command letters in bit order (capitals, up to eight). **`actions`**
  names the input-map action each letter reads; without it L/M/H/S/P/K read `light`, `medium`,
  `heavy`, `special`, `punch`, `kick`, and any other letter its lower case.
- **A move**: `name` (unique), `command`, `frames`, and optionally —
  - `level`: `normal`, `command_normal`, `special`, `super` or `throw`. Commands are tried
    supers first, then specials, throws, command normals, normals; within a level the longer
    command first, then file order.
  - `from`: where it may start — any of `standing`, `crouching`, `airborne`.
  - `boxes`: `{frames: [first, last], kind: hit|hurt|push|throw, box}`. A throw grabs with
    `throw` boxes (and has no `hit` ones). Each group of hit boxes sharing a first frame hits
    once, so a multi-hit move lists one group per hit.
  - `hit`: `damage`, `chip` (through a block), `hitstun`, `blockstun`, `hitstop` (both
    freeze, default 8), `pushback` (m/frame, decays by `friction`; at a wall the attacker
    slides back instead), `guard` (`mid`, `high` — block standing, `low` — block crouching,
    `unblockable`), `knockdown`, `launch` (m/frame upward: a launcher), `meter_gain`.
  - `cancels`: `{frames, into: [move names or levels], on: [hit, block, whiff]}` — during
    those frames, having connected as `on` says, the move may be cancelled into those moves.
  - `movement`: `{frames, dx, dy}` velocities (forward-relative) on those frames.
  - `invincible`: `[first, last]` frames nothing can hit (a reversal's start).
  - `meter_cost` (a super), `tech_window` (frames a thrown fighter has to break a throw, 7).
  - `clip` (the animation it plays, its `name` by default) and `step` (frames a pose holds,
    the moveset's `animation.step` by default) — "Animation" below.
  - in `hit`, `impact_frames`: frames of the impact look on the fight's cameras when it hits.
- **`animation`**: which clip of the fighter's model each state plays — "Animation" below.

Every refusal names its place: `moves[3].boxes[1]: frame 12 is past the move's 10 frames`.
`zigame check` reads every `*.moves.json` under `assets/` and reports it that way. A key the
format does not have (`"startpu"`) is not an error: the file loads and the move gets the key's default, and
check warns with its place, the key and the nearest known one: `moves[3]: unknown key "startpu" (did you
mean "startup"?)`. The known keys are `moves_format.zig`'s lists, the one place the parser, the agent's
`moves.md` and the warning read (`frame_data.unknownKeys`).

## Commands

Numpad notation, relative to the way the fighter faces: 6 is toward the opponent, 4 away, 2
down, 5 neutral.

| Notation | Means |
|---|---|
| `L`, `5L` | a button, any direction (the stance picks standing or crouching) |
| `2M`, `6H` | a command normal: the direction held **on the press frame**; 2 means 1, 2 or 3 |
| `236P`, `623P`, `214K`, `41236S` | motions, each step within 10 frames of the next, the button within 8 of the last |
| `[4]6P` | a charge: back (1, 4 or 7) held 40 frames, then forward |
| `LM` | two buttons together: both held on the press frame, at least one new |
| `214~K` | negative edge: the release completes it too |

**The input buffer** keeps 64 frames. A press waits up to 4 frames for the fighter to be able
to act, and during hit-stop it waits the whole freeze as well, so a cancel typed in the
freeze comes out on the first frame after it. A press starts one move only.

**Blocking** is holding back on the ground while able to act (or already blocking): 4 blocks
mids and highs, 1 blocks mids and lows. There is no air block.

## The simulation

`Match` is a plain value — two fighters (state + input buffer), the stage, the hit-stop, the
frame — so copying it saves it. One frame, in order:

1. Each fighter's input is recorded, relative to the way it faced.
2. Hit-stop on: count it down and stop there.
3. **Decide**: start a move (or cancel into one), else walk, crouch or jump.
4. **Advance**: the move's frame and movement, gravity, landing, stun counting down.
5. **Resolve**, for both at once: hit boxes against hurt boxes, blocks, throws (two throws on
   one frame break each other; a held fighter breaks a throw by throwing inside its window).
   A trade hits both.
6. **Separate**: push boxes apart, the walls, the camera's reach (the one walking away is held).
7. A throw whose window ran out lands. Finished moves and expired stuns settle to neutral.
8. Fighters on the ground face each other; health at zero is a KO.

A hit in the air, or a launcher, juggles: the fighter lands into a knockdown, where nothing
hits it. Combo damage scales by `scaling`: `full_hits` at 100 %, then `step` % less a hit,
down to `minimum`.

## In a scene

- **`Fighter`** on each character: `moveset` (the file), `player` (its player slot, 1 or 2 —
  docs/NETWORKING.md → "Players"), `input_prefix` (`p2_` also reads `p2_left`, `p2_light`: two people
  on ONE keyboard, "Two people" below), `turn_model` (yaw ±90° to face the opponent, for a
  model that faces +Z). `health`, `meter`, `combo` and `action` are written by
  the fight every frame: bind a HUD `Bar` to `health`, read `action` from a script.
- **`FightStage`** names `fighter_a` (starts on the left) and `fighter_b`, and holds the walls
  (`half_width`), the camera's reach (`max_distance`), the start marks (`start_distance`) and
  the rounds: `round_seconds` (0: no timer), `rounds_to_win`, `intro_frames`, `outro_frames`;
  `time_left`, `round`, `wins_a`, `wins_b` and `phase` (`intro`, `fight`, `round_over`,
  `match_over`) are live. The stage's `Transform` is the fight's origin: fighters stand on
  its X axis.

Directions are the input map's `left`, `right`, `up`, `down` actions and buttons are the
moveset's `actions`, read from the fighter's own player slot — a second controller, or a remote
peer's inputs over the network — by their plain names and, when it has an `input_prefix`, by the
prefixed names too; a player nobody here holds a controller for also borrows the keyboard's slot
for its prefixed names. So the same scene plays on one keyboard, on two controllers and online.

The system ticks after the behaviours and before the
scripts. The whole fight lives in the two components and the stage (their runtime fields
included), so Stop puts it back as the scene had it, and a world snapshot is the fight's.

### Two people

**Two controllers** are `"input": { "local_players": 2 }` in project.json (or
`zigame.input.local_players(2)` when the title screen picks it) and one fighter with `player` 1,
the other with `player` 2. A person's Play then begins on the **join screen**: each person
presses a button on their own controller, or a key, and fights for the seat they took — the first
press is player 1's fighter, the second player 2's. Start plays with one seat taken, so one person
can fight alone and still drive the other fighter by its prefixed keys (`input.join_minimum`
raises that). A game with `"join_screen": false`, a play test and the agent's headless run are
dealt instead: the first controller fights for the first, the second for the second, and with only
one it is the keyboard against it (docs/PROJECT_FORMAT.md → "Gamepads", "The join screen").
`afterimage` is built that way. B and Esc never take a seat (only A, Start, Enter, Space or a
click, or the game's own `input.join_actions`), and Back with nobody seated goes back to the title:
the game hears `join_cancelled` (docs/PROJECT_FORMAT.md → "The join screen").

**One keyboard, two people** is `"keyboard_hands": ["p1_", "p2_"]` beside prefixed actions: the left
hand's `p1_` keys (WASD, F G H R), the right hand's `p2_` keys (the arrows, J K L I), and `"light"`
in `"join_actions"` so F and J take a seat. Each hand then sits where it pressed, labelled "Left hand"
or "Right hand", and its keys drive that seat's fighter by their plain names too (`p2_light` is
`light` in the seat the right hand holds), so a fighter reads the same names whichever hand sat
there (docs/PROJECT_FORMAT.md → "One keyboard, two people"). Give both fighters one player and they share its controls: told
apart by their prefixes, a prefixed fighter then reads only its own names; alike, one person
moves them both, which `zigame check` warns of.

**Which names reach which fighter.** A fighter on player N reads player N's slot by its plain
names and its prefixed ones, so a game that names every action with a prefix (`p2_light` on `J`
and on the pad's `west`) works on two pads: each pad presses the names in its own player's slot.
The keyboard's `p2_` keys reach fighter 2 only while nobody holds a controller for player 2 (one
keyboard, or one local player), so player 1's pad pressing `west` never moves fighter 2 through
`p2_light`. In a network match each machine's input is its own player's slot, and nothing is
borrowed. `zigame check` warns when a fighter reads no action the map declares, and, with two or
more local players, when none of its actions is on a gamepad button or stick.

## Presentation

- **Hit-stop** is the simulation's: both fighters freeze for the hit's `hitstop` frames (the
  bigger the hit, the longer), and a press made in the freeze waits in the buffer.
- **`FightCamera`** on a camera entity (with a `Camera`) names its `stage` and frames both
  fighters from in front of the stage's plane: `distance` when they are close, `zoom` metres
  more per metre apart, never past `max_distance`; `height` and `look_height` set the angle;
  `follow` is how quickly it catches up. It **shakes** on every hit by `shake` metres per frame
  of the hit's hit-stop, dying away with it, and **cuts to a close shot** (`cinematic_offset`:
  forward, up, toward the camera, from the fighter) when a fighter starts a super, for the
  super's startup and 24 frames more; a cut snaps, and so does the cut back. It writes only its
  entity's `Transform`, with `+ - * /` and square roots — no `exp`, no `atan2` — so the camera
  is as reproducible as the fight.
- **The overlay**: the debug draw's `hitboxes` layer (the bug chip, `set_debug_draw`,
  `zigame screenshot --debug hitboxes`) outlines each fighter's hurt boxes (green), push box
  (yellow, dashed), and the hit (red) and throw (magenta) boxes its move puts out this frame —
  the boxes the fight writes into the `Fighter` each frame, so the picture is what the
  simulation used.

- **Hit flash**: a hit sets the `HitFlash` of the fighter it hit — on its entity and on its
  children — to full strength (the presentation tick fades it); a block flashes nobody.
- **Impact frames**: a hit whose move has `hit.impact_frames` starts the impact look
  (`PostProcess.impact_frames`, its `impact_style`) on every `FightCamera` of the stage that
  carries a `PostProcess` — a super's manga flash. Both are components, so a rollback carries them.

**The event trace** gets a `fight` row per hit, block, throw, tech and KO, about the attacker:
`{"kind":"hit","move":"5L","target":2,"damage":30,"hitstop":8}`. So the agent's loop is the
usual one — `inject_input` → `step` → `events --kind fight` — and a play test asserts on it.

## Animation

A fighter's model is posed by the fight, never by a clock of its own
(`src/fighting/animation.zig`). Every `Animator` on the fighter's entity and on its children
gets, each frame, the clip the fighter's state names, at the state's frame over 60 — the
fight's frame rate — with `playing` off, so nothing else advances it:

- a **move** plays its `clip` (its name by default) at the move's frame: the pose a jab shows
  on its first active frame is clip frame 5 when its hit box is out from frame 5. An artist
  keys a move at 60 frames a second and the clip frame IS the fight frame;
- the **states** play the moveset's `animation` clips at the frames they have lasted (every
  hit, block, throw and KO starts its state at frame 0): `idle`, `walk_forward` and
  `walk_back` loop; `crouch`, `jump`, `hitstun`, `blockstun`, `knockdown`, `landing`, `thrown`
  and `ko` play once and hold their end.

```json
"animation": {
  "step": 2,
  "idle": "idle", "walk_forward": "walk_forward", "walk_back": "walk_back",
  "crouch": { "clip": "crouch", "hold": 6 },
  "jump": "jump", "hitstun": "hitstun", "blockstun": "blockstun", "knockdown": "knockdown",
  "ko": { "clip": "knockdown", "hold": 14 }
}
```

- Every entry is optional. A state the file leaves out plays a clip of its own name, except
  `landing` (the crouch's), `thrown` (the hitstun's) and `ko` (the knockdown's) — whatever
  those resolved to.
- An entry is a clip's name, or `{"clip": name, "hold": frame}`: the clip stops on that frame
  and holds it (a KO lying on the knockdown's floor pose; a crouch that stays down). A clip
  name is 1 to 63 bytes (what `Animator.clip` keeps).
- **`step`** holds each pose that many frames, counted from a state's first frame — `2` is "on
  twos": frames 1 and 2 show clip frame 1, frames 3 and 4 show 3. A move's own `step` wins.
  It is integer arithmetic on the frame, so frame 5 of a jab on twos is still frame 5; never
  set `Animator.step_fps` on a fighter as well (that one floors float seconds).
- **Hit-stop** freezes the frame and so the pose; **a rollback** restores the fight and so
  re-poses the model — `system_tests.zig` checks both, the second through a world snapshot
  restored mid-jab and played again frame for frame.
- A clip the model does not have draws its rest pose: name every clip the model carries.
  Put `root_motion` on the fighter's `Animator` when its walks carry their root (the art
  pipeline's do): the pose is then walked in place while the fight moves the entity.

Afterimage's Rei and Kai are made by the art pipeline (docs/ASSETS.md): 19 clips each, keyed at 60 frames a second against their moves files — Rei on
twos, Kai on threes, a KO held on the knockdown's floor pose, a crouch held down.
`src/fighting/afterimage_tests.zig` holds every clip either moves file names to its `.glb`
(present, and as long as the move) and plays a jab through `inject_input` and `step` to see
Rei's model on the jab's frame.

## The frame-data door

`fighter_frames` is one op with three doors — the MCP tool, `zigame fighter <dir> frames
<moveset> [--move NAME] [--json]` and `/fighter_frames` in the chat. For every move (or the one
named) it answers the file's startup, active, recovery, total, advantage on hit and on block,
damage and guard, **and the same frames measured by playing the move** (`training.measure`),
with `agrees` false where they differ; the CLI exits 1 then. It is the check behind "make her
crouching heavy two frames faster": edit the moveset, run it, read `startup` go down by two.

```
Rei (assets/fighters/rei.moves.json)
move             command  startup active recovery  total  on hit on block  measured
5L               L              5      3        9     16      +3       -1  agrees
2H               2H             9      3       25     36      -7      -15  agrees
Rising Blade     623H           3      6       37     45     -12      -22  agrees
```

An air move's recovery depends on where the jump lands it, so only its startup and active
frames are compared.

## Training mode

**In a scene** it is three `FightStage` fields: `training` on stops the timer, refills a
fighter's health the moment it can act again (the combo is over), and writes the last hit's or
block's frame advantage into the live `advantage` (positive: the attacker acts first — bind a
HUD to it through a variable); `dummy` says who drives fighter B — `player` (player two, as in a
match), `stand`, `crouch`, `jump`, `block_all` (holds back only while the other one attacks,
low against a low, so it never walks away), `record` (player two drives it and every frame is
kept, ten seconds at most) or `playback` (the recording, looping, mirrored to the side it
stands on). The pieces under it:

- **Measured frame data**: `training.measure(set, move)` plays a move from neutral with the
  opponent out of reach and watches which frames show a hit box — the same rule the hits use —
  and when the fighter can act again. `training_tests.zig` holds every move of the sample
  fighter to its file.
- **The advantage readout** (`training.Advantage`) counts, after a hit or a block, the frames
  until each fighter can act; `training_tests.zig` checks it against the file's advantage.
- **The dummy** (`training.Dummy`): stand, crouch, jump, block everything (low against a low),
  or record a person's inputs and play them back looping — stored relative to facing, so a
  recording made on the right plays the same on the left.

## Checking a fight

`zigame check` reports, as `path: severity: message`: a moveset that does not parse (by its
place in the file); a `Fighter` with no moveset, one outside the project or missing; a
`FightStage` whose fighters are missing, not fighters, or the same one twice; an unknown key in a
moveset (a warning, the file still loads); start marks past
the camera's reach (a warning); two fighters on one player's controls (a warning); a fighter that reads no action the input map
declares, unless a script calls `zigame.fight.set_input` (a game that routes every press from Lua,
as Afterimage does, is not told so on every check), or, with two or more local players, none on
a gamepad button or stick (warnings); and a clip the moveset names that the fighter's model lacks — the
glTF of every `MeshRenderer` an `Animator` plays on the fighter or a child — once per missing clip,
with where the moveset names it (`"Rei" (id 5): its model assets/fighters/rei.glb has no clip
"5X" (moves[0] 5L in assets/fighters/rei.moves.json); that move shows the rest pose`), a warning.

**Moved by a script.** `check` reads every `.lua` under `scripts/` and every script a scene
runs as text: `set_input` as a word in code (not in a `--` comment) anywhere answers for every
fighter, since which fighter a script drives is decided at run time. A fighter that reads
nothing the map declares, in a project where no script calls it, is one nothing moves.

## Online

The whole fight lives in components, so the rollback carries it untouched: the binary
world snapshot copies every store's bytes, the fighters' runtime state included, and what
moves by physics on a stage goes back with it (docs/PHYSICS.md → "Going back a few ticks").
`src/fighting/gate24_tests.zig` is the
gate: the Afterimage example, opened as a fresh copy, played by two rollback peers at 150 ms
(10 ms jitter, 2 % loss) over the simulated network with seeded inputs per player — every
digest they exchange agrees, the final worlds are one, and each peer rolled back hundreds of
times (never deeper than 8 frames) — and every move of both movesets plays the frame data its
file says. Each peer sends about 3.6 KB/s at the gate's 150 ms (16.9 KB/s until 2026-10-03, when
rollback's input frames became repeated until acknowledged and run-length coded — the same
rollbacks on the same ticks; docs/NETWORKING.md → "Bandwidth"). `src/gpu/fight_overlay_render_tests.zig` is its overlay screenshot: a jab on its
active frames with the `hitboxes` layer, the hurt, push and hit boxes measured in the PNG.

## Scripting, projectiles, dashes, and combat rules

- **Double-tap dash commands:** `motion.parse` accepts double-tap direction-only motions (`66`, `44`, `22`) with rising-edge and neutral-separator checks so holding forward never retriggers a dash while incomplete quarter-circles (`236` missing a button) still report `BadCommand`.
- **Deterministic integer projectiles:** a move may declare `"projectile": { "frame": 10, "speed": 0.16, "offset": [0.4, 0.8], "size": [0.35, 0.35], "lifetime": 90, "max_active": 1, "hits": 1, "hit": { ... } }` (inheriting the move's `hit` if omitted). `Match` stores up to 8 live `Projectile`s in integer units, steps them deterministically, resolves opposing fireball clashes, applies hit/block/chip/counter-hit rules, hashes them in `Match.digest`, and displays their hitboxes in the overlay. A projectile above 1,000 m (`match.ceiling`, the most a moves file may give any distance) is gone, and a fighter stops rising there and falls, so an upward `vy` or a jump with `"gravity": 0` never overflows the integer position.
- **Counter-hits, wakeup throw invulnerability, and buffered crouches:** interrupting an opponent during attack startup/active scores a counter-hit (`+10%` damage, `+3` hitstun, `+2` hitstop, `counter_hit = true`); rising from knockdown grants 5 frames of throw invulnerability (`throw_invuln`); buffered crouching normals evaluate down-direction on the buffered press frame so releasing down early never drops them; training mode recovers automatically from lethal combos instead of ending the round.
- **2D fighters:** `fighting/system.zig` drives `SpriteAnimator` clips/frames and flips `Sprite.flip_x` alongside 3D `Animator` poses (skipping ±90° Y rotation on sprite-only fighters).
- **Lua API (`zigame.fight.*`, read-only `fight.*` in console) & events:**
  - `zigame.fight.state(entity)` returns `{ health, max_health, meter, max_meter, state, move, frame, facing, hitstun, blockstun, stun, combo, grounded, throw_invuln, x, y, vx, vy, rounds, round, round_state, match_over, time_left }`.
  - `zigame.fight.stage(stage_entity)` returns `{ phase, round, wins_a, wins_b, time_left, hitstop, shake, match_over, training, advantage, fighter_a, fighter_b }`.
  - `zigame.fight.projectiles(stage_entity)` lists active projectiles in world metres (`{ owner, side, x, y, vx, vy, width, height, remaining, hits_left }`).
  - `zigame.fight.set_input(entity, { dir = 1..9, left, right, up, down, buttons = {"L"} | bitmask })` drives a fighter deterministically for one tick (CPU AI opponents, demos). In training mode it drives fighter B too: the dummy steps aside for that tick.
  - `zigame.fight.rematch(stage_entity)` resets rounds, wins, meter, and projectiles cleanly after `match_over`.
  - Combat and lifecycle events (`hit`, `block`, `throw`, `throw_tech`, `ko`, `round_start`, `round_end`, `match_end`, plus `fight_*`) are delivered to `zigame.on` (with `{ kind, attacker, defender, stage, move, damage, hitstop, counter_hit, x, y }`) and emitted to `session.bus` for reaction rows.

## Verifying

- `tools/zig build test` runs the kit's tests (motion, frame data, the match, training, the
  system, the Session through `inject_input`/`step`/`events`, check).
- `tools/zig build web-test` runs the kit's tests as wasm32 in Node: the golden digest is the
  same number there.
