# zigame — project templates

What `zigame new` copies into a fresh folder, and what each one is for. Five ship today;
the welcome sheet's gallery lists them in this order, and every one is a working game the
moment it is created — press Play, or `zigame run <dir>`. Six finished **examples** grown
from them open as a copy too ("Examples" below).

```bash
zigame new MyGame --template platformer
zigame run MyGame --seconds 10
```

Templates are **embedded in the binary** (`src/project/templates.zig`, `@embedFile` over
`src/templates/<name>/`), so `zigame new` needs no network, no cache and no install
directory. `Project.create` writes the template's files, then the manifest with *your*
project name, then `.gitignore`, the agent files and the schema export, then `git init`
plus a first commit — the same path whether it came from the CLI or the welcome sheet.

**A template's behaviours are packages** (docs/PROJECT_FORMAT.md → "Packages").
 The coins and the score are `coins`, the follow camera is `camera`; the pickups and the
counter are `pickups`. All three are carried in the binary too (`src/packages/builtin/`),
so `Project.create` lays each one down as `packages/<name>/` and pins it in `project.json`
exactly as `zigame add zigame:<name>` would — offline, no URL. The scenes name them by
path (`packages/coins/scripts/coin.lua`), and **every knob of every one is a
`zigame.fields` field**: a slider in the drawer, a value in the scene file. Tuning a coin
never edits the package, which `zigame check` holds to its content hash; to change what a
behaviour DOES, copy its file into `scripts/` and point the Script at the copy. Any other
project can have the same behaviours with `zigame add zigame:coins`.

| Template | What you get | Controls |
| --- | --- | --- |
| `empty` | A camera and a sun. | — |
| `sandbox3d` | A noon sky, ground, a spinning cube, a metal crate that reflects the sky, a sphere that bounces on Play, a coin sound and a HUD label. | none bound |
| `platformer` | A side-view platformer: a `PlayerController` with coyote time and a variable jump, the ground plus five platforms and a summit, ten coins, a score label, a follow camera. | WASD / arrows / stick, Space / A |
| `top_down_2d` | A top-down starter: an orthographic camera, a walled plane, a `PlayerController`, three pickups, three patrolling enemies, a counter bound to the game's variables. | WASD / arrows / stick |
| `platformer_game` | **A finished game's skeleton**: a title, three short levels in an order with progress kept, a level select, options, credits, pause, game over, level complete and Quit — every button one reaction row, no script. | WASD / arrows / stick, Space / A, Esc / Start |

---

## `empty`

Two entities: `Camera` (perspective, looking slightly down the −z axis) and `Sun` (a
directional light). Nothing else, no scripts, no assets. This is the one to pick when the
agent is going to build the scene from a sentence — there is nothing to delete first.

## `sandbox3d`

The default. Camera, sun, a 10 m ground plane, a `Cube` with a `Mover` in `rotate`
mode (this is what `Spinner` was — see below), a `Sphere` with
a `RigidBody` that falls and bounces when you press Play, and a HUD `Label`. The sphere
also carries an `AudioSource` for `assets/coin.wav` with `play_on_start` off, so the sound
is there to be triggered (by a script, by the `play_sound` op, or by the agent) and does
not greet you on every load.

It opens under a **sky**: an `Environment` entity with the `noon` preset's gradient (the
`Sun` is turned and lit by the same preset — docs/RENDERING.md → "Environment"), and a
static metal `Crate` (`assets/materials/metal.json`) whose faces reflect it. Its play test
"the sky is up and the metal crate reflects it" probes both (mean blue over the strip
above the horizon, the crate's luma) and skips on a machine with no GPU.

It is the shortest route to "does physics work, does the HUD draw, does sound come out".

The other templates have no `Environment` on purpose: `top_down_2d` looks straight down
(a sky is never on screen), `empty` is the one with nothing to delete first, and the
`platformer` is a base to build levels on. One command gives any
of them a sky: `zigame environment <dir> preset noon`.

## `platformer`

A finished small game: reach the summit, collect ten coins. It is the end-to-end test
project, tidied — the controller has been played, not just compiled.

**The scene** (`scenes/main.json`, 24 entities)

| Entity | What it is |
| --- | --- |
| `Camera` | perspective, behind and above; the `camera` package's `camera.lua` moves it |
| `Sun` | directional light, shadows on |
| `Ground` | a 30 m cube slab, tagged `platform` |
| `Player` | a blue cube, tagged `player`, with a `CharacterBody` and a `PlayerController` on the `platformer` preset — **no movement script at all** |
| `Platform 1…5`, `Summit` | box platforms climbing to the top, each tagged `platform` |
| `Coin` ×10 | gold tori running the `coins` package's `coin.lua`, tagged `coin`, each with `sound` set to `assets/coin.wav` |
| `Score` | a `Label` plus the `coins` package's `score.lua` |
| `Hint` | a `Label` the score script rewrites (win, fall) |
| `Start Flag` | a `Checkpoint` at the spawn, so dying puts you back there |
| `The Void` | a `Hitbox` + `Damage` well below the level: fall off and you respawn |

**The scripts**

**The player is a component, not a script**. `PlayerController` on a
`CharacterBody` reads the input map — so WASD, the arrow keys and a left stick all reach
it — and the physics engine resolves the platforms. Every number of the feel is a field
in the drawer with its own range and tooltip:

| Field | Default | What it changes |
| --- | --- | --- |
| `speed` | `6` | ground speed, m/s |
| `acceleration` | `48` | how fast it reaches that speed — lower is icier |
| `air_control` | `0.6` | the fraction of the acceleration you keep while airborne |
| `jump_height` | `1.7` | how high a full jump goes, in metres (converted against gravity, so raising `CharacterBody.gravity_scale` keeps the height and quickens the arc) |
| `coyote_time` | `0.12` | grace after walking off an edge |
| `jump_buffer` | `0.12` | grace for a press made just before landing |
| `variable_jump`, `jump_cut` | on, `0.4` | letting go early cuts the rise short, so a tap is a small hop |

It emits `jumped` and `moved`, and the `CharacterBody` emits `landed` and `fell`, so a
footstep sound or a dust puff is a reaction row rather than a line of Lua. Falling off the
world is data too: `The Void` is a `Hitbox` with a `Damage`, the player has a `Health` and
a `Respawn`, and `Start Flag` is the `Checkpoint` that says where back is.

The three behaviours come from two packages — `coin.lua` and `score.lua` from `coins`,
`camera.lua` from `camera` (`packages/<name>/scripts/`) — and each knob below is a field
of that entity's `Script`, a slider in the drawer:

- `coin.lua` — one coin: spins (`spin_speed`), bobs (`bob_height`, `bob_speed`), and
  collects itself when the entity named `Player` is within `pickup_range`. It plays the
  file its `sound` field names (the template sets `assets/coin.wav` on every coin; the
  package's own default is silent), emits `coin:collected` with its `value`, and destroys
  itself. Every coin runs its own copy, so a coin you duplicate works with no wiring.
- `score.lua` — lives on the `Score` label, counts the entities tagged `coin` at start,
  listens for `coin:collected`, and drives the `Hint` label with `win_text` and, for two
  seconds after `player:fell`, `fell_text`.
- `camera.lua` — follows `Player` from `offset` with an exponential spring; `stiffness_y`
  is deliberately softer than `stiffness` so a jump does not bounce the view. The camera's
  *angle* is whatever the scene gives it, so re-aim the shot by rotating the `Camera`
  entity, not by editing anything.

**Things to try**: add a platform (a cube with a box `Collider` and a static `RigidBody`
is solid immediately), move a coin, double `jump_height`, drop `air_control` to 0 for a
committed jump, set a coin's `sound` to your own file (or a whole row's `spin_speed` at
once, with the coins selected). Plug in a controller and it
plays with no change to anything: the map in `project.json` already binds the stick and
the face buttons.

## `top_down_2d`

A top-down starter, deliberately smaller than the platformer: a walking player, three
things to collect, three things to avoid and a way out. The **player is a component** and the pickups and counter are still scripts, which is the cheapest way to see
both halves of the model side by side.

**The scene** (`scenes/main.json`, 18 entities)

| Entity | What it is |
| --- | --- |
| `Camera` | **orthographic** (`mode: "orthographic"`, `ortho_size` 7 = half the view height in metres), 14 m up, pitched a quarter turn down |
| `Sun` | directional light |
| `Ground` | the 10 m `plane` primitive at scale 3, so 30 m across, with a static box `Collider` to stand on |
| `Wall` ×4 | invisible static boxes at ±7 m: what keeps the player in frame now that nothing clamps it |
| `Player` | a blue cube with a `CharacterBody` and a `PlayerController` on the `top_down` preset (`rotate_to_move` on, so it faces where it walks), tagged `player` — **no movement script at all** |
| `Pickup` ×3 | gold spheres running the `pickups` package's `pickup.lua`, tagged `pickup` |
| `Counter` | a `Label` reading `Pickups: {coins} / {total}` — a **binding** onto the game's variables — plus the `pickups` package's `counter.lua` |
| `Hint` | a `Label` the counter rewrites when you have them all |
| `Enemy` ×3 | red cubes with a `Mover` on **waypoints**, one per row, ping-ponging between two points at a different speed each with half a second of wait at the ends — tagged `enemy`, and **not a line of script** |
| `Finish` | a green cylinder with a `SceneLoader`: walk into it and the screen fades for six tenths of a second, then `scenes/win.json` opens |
| `Game` | the scene's `Variables`: `coins` (how many are taken) and `total` (how many there are), each with a description |

The enemies and the exit are the "avoid" half of a collect-and-avoid game, and
they are **data**: a `Mover` with two points and a `SceneLoader` with a filename.
Give an enemy a `Hitbox` and a `Damage` and the player needs a `Health`; give the
player a `Respawn` and a `Checkpoint` and dying stops being the end. None of that
is a script either (docs/PROJECT_FORMAT.md → the component table).

Because the camera looks straight down, **screen-up is −z**, which is why the `top_down`
preset negates the `Vertical` axis. That one line is the whole difference between this and
a side-view template — and it is inside the component, not in a file you have to keep in
step with the camera.

**The scripts** — the `pickups` package's (`packages/pickups/scripts/`), every knob a field:

- `pickup.lua` — bobs (`bob_height`, `bob_speed`) and turns (`spin_speed`); when `Player`
  is within `pickup_range` (measured flat, so the bob cannot decide it) it emits
  `pickup:taken` with its `value` and destroys itself.
- `counter.lua` — counts the entities tagged `pickup` at start, listens for
  `pickup:taken`, and writes the two **variables** (`zigame.vars.set`) plus `win_text`
  into `Hint`. It never writes the counter's text: the `Label` says
  `Pickups: {coins} / {total}` and follows the variables on its own
  (docs/PROJECT_FORMAT.md → "Variables").

**Things to try**: duplicate a pickup (tag it `pickup` and the counter finds it), drop the
player's `acceleration` to 8 for an ice-rink feel, raise the camera's `ortho_size` to see
more of the plane,
or drop a `.wav` into `assets/` and call `zigame.audio.play` where the pickup emits.
Give an `Enemy` a third waypoint, or set its `Mover.loop` to `loop` so it walks a
circuit instead of pacing; put a `Music` on `Game` with a `fade_in` and the level
has a soundtrack.

**Or throw the scripts away.** The same game is buildable with no Lua at all: give the
pickups a `Collectible` (`variable: "coins"`) instead of the `pickup.lua` behaviour, remove the
`Script` from `Counter` — the bound `Label` already shows the count — and add a `Trigger`
with a `load_scene` reaction for the finish. That is what `src/ops/gate10_tests.zig` does,
step by step.

### `Spinner` is now `Mover`

The sandbox's turning cube used to carry a `Spinner`. It carries a `Mover` in
`rotate` mode instead: the same axis and the same degrees per second, in the
component that also walks waypoints, bobs and turns to face things.

`Spinner` still loads, still ticks and still round-trips, so a project written
before this release keeps working — and an entity carrying **both** runs only the
`Mover`, so a half-finished migration never turns twice as fast as either number
says. `zigame check` names every remaining `Spinner` with the swap to make. It
goes for good one release after the drawer can make that swap for you.

## `platformer_game`

**A finished game's skeleton, not a room**. Three short
levels in an order with progress that survives quitting, a title, a level select, options,
credits, pause, game over, level complete and an end, and Quit — every menu button one reaction
row, every behaviour a component (no script, no package). Start here when the game will be played
through; `platformer` stays the one-room starter.

```bash
zigame new MyGame --template platformer_game
zigame test MyGame            # eight play tests walk the whole loop
zigame run MyGame
```

**The start scene** (`scenes/main.json`) holds what lasts the whole game:

| Entity | What it is |
| --- | --- |
| `Menu Camera`, `Sun`, `Environment` | the camera with nothing loaded, the light, a gradient sky |
| `Game` | `Variables` (`coins`, `lives`), `Screens` (nine), `Levels` (three, `score_variable: coins`, `finished_screen: the_end`, two rows that give every level a fresh start: no coins, three lives) and `SubScenes` (level 1, frozen behind the title) |

**The levels** (`scenes/level1.json` … `level3.json`), each a whole scene with its own `Player`
(the platformer's `PlayerController`; `Health` 1, a `death` row that costs a life, a `Respawn` that
brings it back twice and says `out_of_lives` the third time, which shows game over), its own
follow `Camera`, a `Start` checkpoint, coins (`Collectible` into `coins`, a `Mover` that spins them,
the coin sound), a fall into `The Void`, and the `Goal` flag whose `Trigger` row is
`complete_level`:

| Level | What it asks |
| --- | --- |
| 1. First Steps | run right: three coins on the way, a fourth on a step, the flag at 12 m |
| 2. The Gap | a jump between two islands, a coin over the gap, the flag on a ledge |
| 3. The Guard | a guard pacing across the path (`Mover` + `Hitbox` + `Damage`) |

**The screens** — every button one row:

| Screen | Buttons |
| --- | --- |
| `title` | Play (`start_level`: continues at the first level not completed), Levels, Options, Credits (`show_screen`), Quit (`quit_game`) |
| `hud` | `{level.number}. {level.name}` and `Coins {coins}   Lives {lives}   {level.time}` |
| `pause` | Resume, Restart (`start_level current`), Options, Quit to menu (`leave_level`) |
| `game_over` | Retry (`start_level current`), Menu (`leave_level`) |
| `level_complete` | the time and the best (`{level.time}`, `{level.best_time}`, `{level.best_score}`), Next level (`start_level next`), Retry, Menu |
| `the_end` | after the last level: Credits, Menu |
| `levels` | a `LevelSelect` (open, locked, best times) and Back |
| `options` | four `Setting`s (volume, music, sound effects, full screen), the controls, the engine's own pages Controls and Accessibility (docs/CONTROLS.md), Back |
| `credits` | a `Credits` from `credits.json`, "Made with zigame", Back |

`ui_back` closes the level select, the options and the credits. The progress (levels won, best
times and coins, the player's volumes and full screen) is `saves/progress.json`
(`zigame progress MyGame ls`, `reset`). Its eight play tests (`tests/play.lua`) walk the loop:
Play, a level won with its coins and time kept and the next one opened, Menu then Continue, the
pause menu's Quit to menu, three falls to game over and Retry, the level select, the music volume
kept, and a digest that repeats.

**Things to try**: add a level (`duplicate_scene scenes/level3.json scenes/level4.json`, then a
row in `Levels`) — the level select, Next and Continue know it at once; rename one in `Levels`;
set `unlock` to `all`; give a level its own `Music`.

---

## Screens

Every template but `platformer_game` ships the same four screen files (docs/UI.md; `platformer_game` has nine, above):

```
ui/title.json      a heading and Play / Quit (the two games: Continue and the saves too)
ui/hud.json        a bar and a line of text (top_down_2d: the bar alone, as its scene's Counter label already counts)
ui/pause.json      Paused, Resume / Controls / Accessibility / Quit, dimming the game behind it (the two games: Save)
ui/game_over.json  Game Over, Retry / Quit
```

**The two games save.** Their pause menu's Save writes the `quick` slot, and their title
carries a Continue (the newest save) and a list of the three newest to load or delete — a
`SaveSlots` widget each, invisible until the first save exists (docs/UI.md → "Saved games:
the slot picker"). What a save carries is what is marked `Persist`: the top-down game's
pickups with the `coins` count, the platformer's player.

**Every template and every example waits for a lost controller**: `"lost_controller": "pause"` in
its `project.json` puts the engine's own screen up when somebody's controller goes, with no file in
the project (docs/PROJECT_FORMAT.md → "A controller that is gone").

They are ordinary scene files, so `zigame scene <dir> ...`, the drawer and the agent all
edit them with nothing new.

**The two games list them; the two sandboxes do not.** `platformer` and `top_down_2d`
carry a `Screens` component on their `Game` entity, so `zigame run` starts at the title
and Esc opens the pause menu. `empty` and `sandbox3d` ship the same four files and list
none: they are places to try one thing, and a full-screen menu over the thing you are
trying is in the way. A person who wants them adds four rows to a `Screens` component, or
asks the agent to.

Each game's HUD bar is bound to something that template actually has — the platformer's
to `Player/Health.current` (it is one-hit, so the bar is 0 or 1), the top-down's to
`{coins}`. That is the general rule for a `Bar`: bind it to a number the scene really
carries, or it reads empty and `zigame check` says so.

## Examples — finished small games to open as a copy

Beside the five templates the binary carries **six example projects**: small, finished
games grown from a template with a little more content, for a person who would rather
open something that already plays and take it apart than start from a sunlit cube.

| Example | Grown from | What it adds |
| --- | --- | --- |
| `mushroom_forest` | `top_down_2d` | You are the fox (the orange `Player`): six solid trees (static colliders — the old oak left of the start is the one the tests walk into), **five mushrooms** (the `pickups` package's `pickup.lua`, red and smaller), **three wolves** that pace their rows and bite (`Hitbox` + `Damage`; the fox has a `Health` and a `Respawn`, and `Start` is its `Checkpoint`), the den (`SceneLoader` to `scenes/win.json`), a grass floor and its own title |
| `sky_climb` | `platformer` | **Fifteen coins** (five more on the far ground and the high platforms), **spikes** on the ground either side of the start that send you back to the last flag you touched, a **camp flag** (`Checkpoint`) on the third platform, and a **goal** on the summit that opens `scenes/win.json` |
| `afterimage` | `empty` | The fighting kit's slice (docs/FIGHTING.md): **Rei** (player one) and **Kai** (player two: the second seat on the join screen a person's Play begins on — a second controller, or the keyboard — or `p2_` actions on the same keyboard), each a `Fighter` whose moves are `assets/fighters/*.moves.json` — normals, a command normal, a sweep, an air attack, a throw, two specials and a super; a physics-free `FightStage` running best-of-three 99-second rounds; a `FightCamera`; a HUD of health and meter bars bound to `Fighter.health`/`meter`, the timer and the banner from `scripts/rounds.lua`. The fighters are the art pipeline's (docs/ASSETS.md → "The art pipeline"): `assets/fighters/rei.glb` and `kai.glb`, each one skinned, toon-painted mesh with 19 clips at 60 frames a second, rebuilt from `art/<name>.json` by `zigame blender . run art/fighter.py --file art/<name>.blend --params '{"character": "<name>"}'` (every check green); the fight poses them (docs/FIGHTING.md → "Animation"), and they wear a toon `Material`, an `Outline` and a `HitFlash` on a dusk shrine stage; online rollback is the `zigame net`. A second scene, `scenes/gate.json`, is **the evening before**: a film, a conversation with a question and a quest, then Rei walks into the ring (docs/STORY.md → "One to take apart") |
| `seedworld` | `empty` | Procedural worlds' slice (docs/PROCGEN.md → "Seedworld"): a 240 m **planet** from seed 2718 (`assets/seedworld.gen.json`: continents, ridged mountains, caves, five biomes, and pines, shrubs and rocks **scattered** by biome and slope), drawn as one surface from orbit to the ground (`seamless`), eight **ruins** placed by wave-function collapse (`assets/ruins.wfc.json`), an **atmosphere sky** with a six-minute day, a `FloatingOrigin`, and an **explorer** (`scripts/explorer.lua`) who drops from orbit beside the northernmost ruin with no loading screen, walks the round world (W/S, A/D), digs (E) and finds ruins by walking into them; a HUD of altitude, digs, ruins and the clock. Physics-free, so `zigame net host/join` plays it in lockstep or rollback |
| `swarmfall` | `empty` | The crowd's slice (docs/SCALE.md → "Swarmfall: the crowd in a game"), **co-op horde defence in lockstep**: a 240 m night valley, two walls with a 20 m gap, a glowing base (`Health` 1000, tagged `base`), two gates (`CrowdWaves`) sending **ten growing waves** — about 92,000 units in all, every one **the swarmling**, a six-legged drone with a glowing visor and seam that the art pipeline made from `art/swarmling.json` with `art/creature.py` (docs/ASSETS.md), walking out of step and idling in its own look (`Crowd.model` + `look: model`) — that flood the gap, climb the wall where they pile up and attack the base and every turret (the `Crowd`'s `attack_damage` / `attack_tags`); **one to four builders** (`scripts/builder.lua`, a `PlayerSlot` each; player two on one keyboard by the `p2_` keys) fly the valley, place turrets on a 4 m grid for 100 of the team's credits (`scripts/turret.lua`: `zigame.crowd.nearest` + `damage`, a beam) and fire into the swarm; `scripts/game.lua` keeps score, wins and loses; a title, a HUD and a game-over screen that neither pause nor capture input, so a lockstep match never freezes on one machine. `scenes/drill.json` is a one-wave game the play tests mostly play. `zigame net host/join` plays it together; the end-to-end test (`src/crowd/gate25c_tests.zig`) is two lockstep peers playing it at 150 ms / 5 % loss in sync |
| `knockabout` | `empty` | the slice (docs/NETWORKING.md → "State sync", docs/PHYSICS.md → "The physics kit"): a fenced construction site with **four wobbly workers** — `make_ragdoll` humanoids (1.6 m, 60 kg) with an `ActiveRagdoll`, a `Grab` on each forearm and `scripts/worker.lua`, which walks the doll by nudging every part toward the stick's velocity and closes both hands on the nearest crate while grab is held — **seven crates** with `ImpactSound` (`assets/thud.wav`), two steel beams, a **`Breakable` wall** (`assets/wall.glb`, eight Voronoi pieces) in the way, a tower **crane** whose `Rope` lowers the seventh crate and lets it go (`scripts/crane.lua`), and the **truck** whose flatbed `scripts/site.lua` counts into the HUD (`Cargo on the truck: 3 / 7`). Player one is WASD/a stick + Space, player two on the same keyboard the arrows + Enter; **a slot nobody presses is a bot** that hauls crates to the truck. Every moving thing is `Replicated`; the workers are on a `workers` collision layer that ignores itself. Online it is state sync: `zigame net host . --model state_sync --players 2` and `join`, checked by `zigame net simulate . --model state_sync --peers 3 --players 4 --host-idle` (the end-to-end test). Its scene is BUILT — `src/project/knockabout_scene_tests.zig` holds the file equal to the level it makes, `ZIGAME_KNOCKABOUT_WRITE=1` rewrites it |

**Each has a menu** on Esc and on a controller's Start (`swarmfall`, whose Start begins the defence, on
Back), with the two pages every game has ready: the player's own controls and accessibility
(docs/CONTROLS.md → "The controls page"). In a network match it is open on one machine, and the others
play on (docs/NETWORKING.md → "A menu in a match").

**Opened as a COPY, never in place.** Examples are embedded exactly like templates
(`templates.examples` in `src/project/templates.zig`, `@embedFile` over
`src/templates/<name>/`), so there is no original on disk to edit by accident: opening
one writes a fresh project — files, manifest with its own name, `.gitignore`, agent
files, `git init` and a first commit — into **the folder the person picks**. The welcome
sheet's **Examples** card (the right-hand column, under Recent projects and Open a
folder, so it is on screen in a first-launch window) has one card per example with
**Open a copy**, which creates it inside the Location field's folder: `Mushroom-Forest`
named "Mushroom Forest", or `Mushroom-Forest-2` named "Mushroom Forest 2", 3, … when
that folder is taken. Anything already at a path — a project, an empty folder, a file —
is skipped, never written into, so pressing it twice gives two pristine copies and never
touches the first (`Welcome.openExample`). From a terminal:

```bash
zigame new MyForest --example mushroom_forest
zigame test MyForest && zigame run MyForest
```

Every example ships `tests/*.lua` play tests (seven for the forest, six for the climb,
seven for Swarmfall, seven for the site, each walking the thing it adds: the oak holds, a
bite respawns, the spikes respawn, the goal names the win scene, a turret at the gap wins
the drill, a worker grabs and carries a crate, the wall falls, the bots load the truck, the
gate opens after the film and after a skip) and
its own three `prompts.json`, and `zigame check` is clean
on a fresh copy; CI's template loop creates, checks and tests both on all three runners.

## Example prompts

Every template ships **`prompts.json`**, three sentences that work on it, and the
editor's empty chat offers them as chips:

```json
{
  "prompts": [
    "Make the player jump higher",
    "Add three more coins above the highest platforms",
    "Add a moving platform between the second and third platforms"
  ]
}
```

| Template | Its three |
| --- | --- |
| `empty` | Make a red ball bounce on the ground · Add a gold cube that spins under a sunset sky · Build a walled arena with a blue player I can move with WASD |
| `sandbox3d` | Make the sphere bounce higher and play the coin sound when it lands · Paint the crate wood and make the cube spin twice as fast · Turn the sky to sunset and drop three more spheres on Play |
| `platformer` | Make the player jump higher · Add three more coins above the highest platforms · Add a moving platform between the second and third platforms |
| `top_down_2d` | Make the enemies walk faster · Add two more pickups in the far corners · Send the player back to the start when an enemy touches it |
| `platformer_game` | Add a fourth level with two moving platforms after The Guard · Make the title screen show the game's name in a bigger, bolder font · Give each level its own background music |

It is a **plain file in the project**, not a list in the binary: a project that has grown
past its template's three (or a teacher handing out a starter) edits it, and the chat
offers the new ones the next time the project opens or the chat is `/clear`ed. The engine
never writes it after `zigame new`. The reader (`src/project/prompts.zig`) is lenient —
at most six prompts of at most 160 bytes each, blank ones skipped, a file that is not
`{"prompts": [...]}` read as none — and `zigame check` names whatever it skipped as a
warning, never an error. A click on a chip **fills the composer and never sends**: a
prompt is a paid turn the moment it reaches the agent, so pressing Enter stays the
person's.

**A game that has become something else offers none of its template's three.** While
`prompts.json` is still a template's set, untouched, and the project no longer opens on the
template's `scenes/main.json` (its `default_scene` moved: a fighting game grown from
`platformer_game` opens on `scenes/fight.json`), the chat shows no chips and `zigame check`
warns `still the platformer_game template's suggestions, but this game opens on
scenes/fight.json …: write three about this game`, so the agent, who knows the game, writes
them (`templates.outgrownPrompts`). Prompts the project wrote itself are always offered.

## Adding a template

Four steps, and the tests are the gate on all of them.

1. **The folder.** `src/templates/<name>/` with at least `project.json` (its `"name"` must
   be the template id, `"default_scene"` must be `scenes/main.json`),
   `scenes/main.json` and `prompts.json` with three example prompts that make sense
   for THIS template. Assets go in `assets/`. No `.gitignore` — `Project.create` writes
   that one. **A behaviour goes in a package**, not in the template: a folder under
   `src/packages/builtin/<name>/` with its `package.json` and `scripts/*.lua` (every knob a
   `zigame.fields` field), listed in `src/packages/builtin.zig`, and named in the
   template's `packages` — `builtin_tests.zig` refuses a carried script that declares no
   fields, and the template tests refuse a scene naming a script no package it names has.

2. **The scene in canonical form.** The round-trip test loads the scene and re-serialises
   it, and the result must equal the file **byte for byte**, so every field of every
   component has to be spelled out in the registry's field order. Do not hand-write it and
   hope: author it roughly, then let the engine write it back —

   ```bash
   zigame new /tmp/canon --template empty --name canon
   cp my-scene.json /tmp/canon/scenes/main.json
   zigame scene /tmp/canon save          # rewrites it in canonical form
   cp /tmp/canon/scenes/main.json src/templates/<name>/scenes/main.json
   ```

   (That step also catches a float that does not survive `f32`: `0.70710678` comes back as
   `0.70710677`.)

3. **The entry in `src/project/templates.zig`.** One `Template` in `all`, with every file
   listed one by one:

   ```zig
   .{
       .name = "top_down_2d",
       .description = "A top-down starter: an orthographic camera, WASD movement on the plane, pickups and a counter",
       .controls = "WASD or arrows to move over the plane",
       .files = &.{
           .{ .path = "project.json", .contents = @embedFile("../templates/top_down_2d/project.json") },
           .{ .path = "scenes/main.json", .contents = @embedFile("../templates/top_down_2d/scenes/main.json") },
       },
   },
   ```

   `@embedFile` needs a comptime path, so there is no walking a folder — and the explicit
   list is the review gate on what ships inside the binary. Contents are bytes: an asset is
   embedded exactly like a scene. `description` is the card's one sentence; `controls` is
   the second, quieter line ("Controls: …"), left empty when the template binds nothing.

4. **The welcome sheet needs no change.** The gallery is built from `templates.all`, and
   `prettyTemplateName` turns the id into the heading (`top_down_2d` → "Top Down 2D",
   `sandbox3d` → "Sandbox 3D"). Give the id lower-case words separated by `_`.

⚠ **`zigame new --template <name>` is a separate list.** The CLI parses `--template` into
the `Template` enum in `src/cli/args.zig`, so a new template also needs its id there (and
in the `--help` line) before the flag will accept it. The welcome sheet, `Project.create`
and the MCP path all go by name and need nothing.

### The tests that hold it up

All in `src/project/project_tests.zig`, run by `tools/zig build test` (core, no GPU deps):

| Test | What it refuses |
| --- | --- |
| *every template has a manifest and a default scene that round-trips byte-for-byte* | a scene that is not in canonical saved form, a manifest whose name is not the template id |
| *a template's scene only points at scripts and clips the template ships* | a `Script.path` or an `AudioSource.clip` with no file behind it, and a scripted template with no `controls` line |
| *a fresh template project validates clean* | anything `zigame check` would report on a freshly created project |
| per-template tests (*platformer: …*, *top_down_2d: …*) | the specific promises of one template: entity counts, tags, the camera's projection, a platform without a collider |
| *there are at least two example projects…*, *every example opens as a copy that checks clean and passes its own play tests* (`src/ops/examples_tests.zig`) | an example list shorter than two, an example grown from a template that does not ship, a copy with a failing play test or any `check` diagnostic at all |
| the round-trip, "only points at what it ships" and "validates clean" tests above | run over `templates.all ++ templates.examples`: an example is held to every rule a template is |
| *every template and example ships three example prompts in its own prompts.json* (`prompts_tests.zig`) | a template with no `prompts.json`, with other than three, a blank or overlong one, two the same, or one that presumes what the template lacks ("the player" on `empty`) |

`src/editor/welcome_tests.zig` (in `test:all`) covers the card: a description on every
template, a controls line that fits the card's buffer, and a distinct heading each. For the
examples it drives **Open a copy** — as a method (the copy is the embedded example byte
for byte and validates clean; a second press makes `-2` from the pristine example, not
from the edited first copy; an existing folder is never written into; no Location, no
copy) and with a real click at 1.0 and 1.75 through the pane harness, where the whole
sheet also lints clean. `zigame new --example` is `cli/args_tests.zig`'s, including a test
that the CLI's `Example` list is exactly `templates.examples`.
