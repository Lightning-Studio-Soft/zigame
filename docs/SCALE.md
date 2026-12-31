# Scale: the crowd and the deterministic job system

> Code:
> `src/crowd/` (the simulation and the World side table), `src/util/jobs.zig` (the job
> system), `src/components/crowd.zig` (the `Crowd` component) and `crowd_waves.zig` (the
> `CrowdWaves` spawn point), `src/ops/crowd_ops.zig` (the four ops and the frame hook). The
> tests are `src/crowd/gate25a_tests.zig` (the simulation) and
> `src/crowd/gate25c_tests.zig` (the Swarmfall example in lockstep co-op), run by
> `zig build test`.
>
> Drawing a million: GPU-driven indirect draws with compute
> culling, visual-only followers, impostors and vertex animation textures
> (`src/gpu/crowd_draw.zig`, `src/assets/vat.zig`, the `shaders/crowd_*.wgsl`), "Drawing"
> below. Its gate is `src/gpu/gate25b_tests.zig` (headless, a GPU: `zig build test:all`).

Swarmfall wants a million creatures that behave like a liquid: flooding low ground,
splitting around towers, piling up and climbing over each other to scale a wall — and four
players simulating the same swarm from the same inputs. A million entities in the ECS would
be a million components to walk, hash and serialize a frame, so the crowd is **not
entities**: it is rows in arrays, one row per unit, outside the World, steered by a flow
field, kept apart by a spatial hash, and stepped on worker threads in a way that gives the
same rows on one thread and on eight.

## Many entities in the World

The crowd is rows because a million entities are too many for the World. A hundred thousand
are not, since these changes:

- **A component store finds an entity through paged arrays** (`src/ecs/sparse_index.zig`:
  pages of 1,024 slots, made when an id in them is first stored), not a hash map. A native
  system's `get` keeps the two stores it found last (`native.StoreCache`).
- **The sprite pass** sorts 12-byte keys with a radix sort, reads each quad off its world
  matrix and walks the `Sprite` store's arrays (docs/RENDERING.md → "Sprites and tilemaps").
- **The NaN guard** sweeps each store once every 30 steps, not every entity times every kind
  of component (docs/TESTING.md → "Guards").
- **A frame whose steps cost more than they simulate drops the rest** and keeps drawing
  (docs/RENDERING.md → "A game slower than real time").

`zigame bench --render 1280x720` (ReleaseFast, headless, best of three, a Ryzen AI Max+ 395
under a load of 13-22), ms a frame, before → after:

| Sprites moved every step | Step | Render |
| --- | --- | --- |
| 100,000 by a native system | 14.96 → 2.87 | 67.88 → 9.43 |
| 10,000 by a native system | 0.48 → 0.24 | 4.49 → 0.69 |
| 10,000 by Lua | 8.85 → 7.28 | 6.04 → 1.75 |
| 100,000 by Lua | 70.97 → 59.99 | 56.53 → 8.39 |

In the game window (`zigame run`, vsync, a headless compositor) 100,000 native-moved sprites
went from a picture every 115-121 ms to every 17 ms, and 10,000 Lua-moved ones hold 60 fps.
What costs most next at 100,000, by profile: reading the sorted sprites back in order (a third
of the sprite pass), the motion record (`src/scene/smooth_motion.zig`,
5-9 %), the world matrices' update (5-10 %), and the native
`get` itself (7 %). Lua's limit is the interpreter (docs/SCRIPTING.md → "What a
script costs").

## The job system (`src/util/jobs.zig`)

A fixed pool of worker threads that runs one job at a time, **split into partitions by
index, never by who is free**. The contract, which is what keeps a multithreaded system on
the simulation path of a lockstep game:

- `pool.run(total, partitions, ctx, func)` calls `func(ctx, p, start, end)` once for every
  partition `p` of `[0, total)`. The ranges are a function of `total` and `partitions` alone
  (`jobs.range`, `jobs.partitionOf`), so they are identical with 1 thread or 8.
- A partition writes **its own output** — its slice of a result array, its own slot of a
  per-partition reduction — and reads only inputs nobody writes during the job. Which thread
  ran it, and when, cannot change what it wrote.
- A reduction is folded **by the caller, in index order**, after `run` returns.
  `jobs_tests.zig` holds a sum of 50,000 floats bit-identical across 1, 3 and 8 threads.
  Never fold on the workers with an atomic: the order would be the scheduler's.
- `run` blocks until every partition is done and the calling thread works too, so a pool of
  one thread is the plain loop. A single-threaded build (the browser game) takes exactly that
  path with no thread, no lock and no `Io` call: `std.Thread.spawn` is never even named there
  (naming it is a compile error on that target, which is how the first Session with a crowd
  broke `zig build web`). `zig build web-test` runs `jobs_tests.zig` as wasm32-wasi under
  Node, so the single-threaded reduction is held to the same bits as 1, 3 and 8 threads.

`Pool.init(allocator, io, threads)` counts the caller among `threads`; `jobs.defaultThreadCount`
is the logical processors capped at eight (`max_threads`) — past that the crowd is memory-bound
and a game's own threads want the rest. Workers park on a condition between jobs, so an idle
pool costs nothing between frames. Locking goes through `std.Io.Mutex` / `std.Io.Condition`
with the `Io` the pool was built with (`std.Thread.Mutex` is gone on the pinned compiler).

⚠ **A worker joins a job under the mutex, and only while the job still has partitions
outstanding.** The first crowd run found the race: a worker that woke late copied a finished
job's context (a dead stack frame by then) and stole a partition index the next publish had
just reset — an out-of-bounds read in the spatial hash. With the check inside the lock a caller
cannot return (it waits for `active == 0`) while any worker holds its job, and cannot publish
the next one before it returns. `jobs_tests.zig` runs 400 short jobs on fresh frames to hold it.

Other systems that split work by index take a pool with the same rule: a planet's or a volume's
chunks, and the shapes they stand as, are built on one the Session keeps for them
(docs/PROCGEN.md → "Streaming").

## The crowd (`src/crowd/`)

| file | what |
| --- | --- |
| `units.zig` | the rows: positions, velocities, a facing vector, health, walk phase, climb, stable ids |
| `flow_field.zig` | cost, the distance to the targets (fast marching) and a continuous direction per cell; rebuilt only on change |
| `footprint.zig` | a collider's shape on the ground: the cells an obstacle blocks, a target's area, an attackable's reach |
| `spatial_hash.zig` | the per-step counting sort of rows into cells |
| `simulation.zig` | one crowd: `Region`, `Settings`, the four-phase `tick`, digest, serialize/restore |
| `queries.zig` | units in a sphere, cone, box or along a ray; damage, kill |
| `system.zig` | the Session's side table over the World: instances per `Crowd` entity, obstacles from colliders and terrain, target areas by tag, attackables, the waves, the hidden `Handle` |
| `trial.zig` | every crowd as it was before a chunk of the agent's Lua, which may fail |
| `demo.zig` | the 100,000-unit demo scene |

### Units are rows

`Units` is structure-of-arrays: one `[]f32` per quantity (`x y z`, `vx vy vz`, `hx hz`,
`health`, `phase`, `climb`), `[]u32` ids and `[]u8` states, allocated once at the crowd's
`capacity` and never grown. Three rules make the rows something a lockstep game can trust:

- **The row order is a function of the history.** A spawn appends; the reap removes the dead
  in index order and keeps the rest in theirs; every eighth step the rows are put in the
  spatial hash's cell order (`reorder`, the counting sort's own permutation, computed on one
  thread) so that neighbours in space are neighbours in memory. Two runs with the same
  spawns, deaths and steps hold the same unit at the same index, so a digest over the rows in
  order is a digest of the state, and the reorder schedule (`tick_index`) is state itself.
- **Ids are stable and O(1).** An id is a slot (20 bits, so a million) with a generation in
  the high 12 bits; `slot_row` says which row holds a slot right now and a reap or a reorder
  keeps it current. A script's handle to a unit outlives every reap and reorder, and a handle
  to a dead unit answers `nil` even after its slot is reused (until the generation wraps,
  4,095 reuses later).
- **No angle.** A unit's facing is a unit vector, so no `atan2` — a transcendental the
  targets need not agree on — is on the path. The spawn disc is rejection-sampled rather than
  polar; every distance is a `@sqrt`: IEEE basic operations only, for the same bits everywhere.

Positions are double-buffered: a step reads every neighbour's current position and writes
its own next one, so a partition never sees another partition's writes.

### The `Crowd` component

The component (`src/components/crowd.zig`; the generated field table is in
[PROJECT_FORMAT](PROJECT_FORMAT.md)) is the settings only — the units are never in the scene
file, the schema or `set_component`. Its region is a square of `region_size` metres centred on
the entity, on the ground plane, cut into `cell_size` cells for the flow field. Two kinds of
field:

- **structural** — `capacity`, `spawn_at_start`, `spawn_radius`, `region_size`, `cell_size`,
  `radius`, `seed`, and where the entity stands: a change remakes the crowd with its starting
  units (the drawer's slider does this live while stopped);
- **live** — `speed`, `separation`, `climb_*`, `max_slope`, `health`, `tick_rate`,
  `target_tag`, `avoid_layers`, `attack_damage`, `attack_range`, `attack_tags`, the look:
  applied to the running rows on the next step;
- **draw-only** — `followers`, `impostor_distance`, `model`, `walk_clip`, `idle_clip`,
  `look`, `lod_model`, `lod_distance`, `attack_clip`, `climb_clip`: the picture, never the
  rows ("Drawing"; the state digest skips them).

`spawn_at_start` units are spawned in a disc of `spawn_radius` around the entity when the
crowd is made — at load, so the stopped preview shows them before Play, each on the ground its
first step puts it on (`Simulation.drawnUnits`; until that step the rows have the entity's height,
as in the recordings made with 1.0). Everything else is spawned and killed through the doors below.

### Flow fields

The field is one byte of cost per cell (`1` flat, more for a slope, `blocked_cost` for an
obstacle or a slope past `max_slope`), the distance from every cell to the nearest target, and
a direction per cell.

**The distance is the eikonal equation** `|grad T| = cost`, solved by **fast marching** from
every target cell: each step accepts the nearest cell still on the heap and updates its open
neighbours from what is accepted, by the smaller of two upwind stencils — the axes (second
order where two accepted cells line up, first order otherwise) and the diagonals (a step √2
long). The level sets are circles round a point and straight lines along a wall's face, so a
cell's direction — the gradient of the distance, `-grad T` normalised, by central differences
(one-sided beside a wall or the region's edge) — points where the target is: three cells out
from a point target it is within 4.5° of the straight line, ten cells out within 3.2°
(`flow_field_tests.zig`). Part 1's eight-neighbour integer Dijkstra sent every cell along one
of eight lanes — 44° off three cells out — and its shortest ways ran diagonally to the
target's row and then along it, which is what pinched the demo's 100,000 units into a 110 m
band. The heap orders equal distances by cell index and every operation is an IEEE basic one
(`@sqrt` included), so the field is a function of its inputs alone on every machine. A
target cell, a blocked cell and an unreachable cell send nowhere; a unit there walks straight
at the nearest target point instead, which is what carries a unit that has climbed onto a
wall across it.

**A target is an area.** Every entity tagged `target_tag` adds the cells under its collider's
footprint (`footprint.zig`: a box under its rotation, a disc for a sphere or a capsule), or the
one cell it stands in when it has no collider. Every target cell is a source at distance 0,
blocked or not, so a base with a collider — which blocks its own cells — is arrived at from
every side of its footprint, the cell beside its west face led straight east into it, instead
of the swarm piling onto the one cell its origin stood in.

What the side table lays into it, rescanned only when the World's write revision moved and
re-laid only when its signature changed — and integrated right there in `sync`, not on the
first step, so the stopped preview and the `flow_field` layer show where the units will go
before Play:

- **ground** from every `Planet`/`TerrainVolume` (via `GroundHook`, starting above the shell so
  units walk on the topmost edited surface and re-laying automatically when voxel edits change the
  surface) and every `Terrain`: the same fractal noise the renderer meshes (`procgen/noise.zig`,
  half the `height` each way), or its height map (through the same `GroundHook`), sampled at every
  cell centre inside the terrain's square; flat at
  the crowd entity's height elsewhere. The slope to the steepest 4-neighbour is the base cost;
  a host ground (`GroundHook`) is asked at most 16,384 times per rebuild
  (`Crowds.max_ground_samples`): a larger field is sampled on a 128 × 128 lattice and the cells
  between are blended from the four lattice points around them;
- **obstacles** from every static `Collider` — a box (rotated and scaled as the physics
  backends read it), a sphere or a capsule on a static `RigidBody`, or with no body at all;
  never a `plane` (that is the floor), a `mesh`/`convex`, a trigger, or a `CharacterBody`'s.
  A cell is blocked when the shape's top is above the cell's ground by more than a step
  (`step_height`, 0.3 m) and its bottom below a unit's reach (`unit_reach`, 2 m); the cell
  remembers the obstacle's top. `avoid_layers` (a comma list of collision layers) keeps the
  crowd to some of them; empty means every layer. **A collider placed while playing** — a
  turret a builder put down — is an obstacle from the next step: the write moved the
  revision, the obstacle signature changed, the field is marched again round it (and again
  when it falls) — `crowd_ops_tests.zig` holds it;
- **targets** from every entity tagged `target_tag`, as areas (above).

`FlowField.rebuilds` counts the marches; `crowd_stats` answers it, so "the field rebuilt
every frame" is a number, not a guess.

### Local motion

Every step the rows are sorted into a **spatial hash** of `max(2 × radius, 0.5)` m cells over
the region: the cell of each row in parallel (each row writes its own slot), then a counting
sort — histogram, prefix sum, scatter — on the calling thread in index order, so a cell's rows
are listed ascending whatever ran the first phase. About 1.9 ms for 250,000 rows.

Then, per unit, in parallel partitions of 2,048 rows (`Step.unit`):

1. **Where to**: the field's direction for its cell, or straight at the nearest target where
   the field has none.
2. **Separation**: every other unit within two radii, found in the 3 × 3 cells around it,
   pushes it away weighted by how much they overlap — each pair both ways, so a still pile's
   centre does not move — and the sum is clamped to `max_push` (2, in units of the crowd's
   speed), a bound with no direction. A unit whose own cell holds more than
   `max_rows_per_cell` (4) stands in a pile and SAMPLES the nine cells instead: every n-th
   row of each (n = its cell's rows over 4, rounded up) from a start scrambled per unit and
   step, each standing for n rows — so a pile costs what the crowding says, not what the
   headcount says. ⚠ Never bound a pile by counting only the first N
   neighbours: counted in the hash's scan order (north-west first), the push of every dense
   crowd pointed south-east — the live demo's swarm spread from the gap to the region's
   south-east corner with a ruler-straight north edge, and a still pile of 2,000 slid 4.4 m in
   3 s (`simulation_tests.zig` holds it under 0.25 m; it moves 0.004 m).
3. **Density**: the rows in those nine cells over their area, in units per square metre.
   Where it passes `climb_density` the unit climbs at `climb_speed`, up to `climb_height`;
   where it does not, it comes back down as fast.
4. **Slope**: an uphill cell ahead slows it (`slope_slowdown`), down to a quarter speed.
5. **The move**: `position + velocity × dt`, clamped into the region — but never into a
   blocked cell the unit is not high enough for (`y + 0.05 ≥ the cell's top`): the move
   slides along the wall instead, x first, then z. Its height is its cell's ground plus its
   climb, or the obstacle's top when it stands on one. A dense swarm therefore flows over a
   wall a thin one stops at, which is the gate's fourth scenario.
6. **Facing and phase** from the distance actually moved (`stride` 1.2 m per cycle), for the
   drawing and a future animation.

The four phases are timed (`Stats`: `field`, `hash`, `steer`, `reap`, `total`), which is what
`crowd_stats` and the CLI print per step.

### Waves

A `CrowdWaves` component on any entity makes it a **spawn point**: the first wave comes
`next_in` seconds after Play, then one every `interval`, the first `count` units strong and
each later one `growth` more, spread over `radius` metres round the entity, until `waves`
have come (0 never stops). `wave` counts the waves sent and `next_in` counts down, so a HUD's
"Wave 3 — next in 12 s" and a win condition read the component; `enabled` off holds the
schedule (a game switches its gates on when the players press start, and back to the first
wave by writing `{ wave = 0, next_in = 6 }`). `crowd` names the crowd the waves join; unset is
the scene's first.

The schedule runs on **the crowd's own clock**, right before each step, in entity order — the
spawn is part of the step and consumes the crowd's spawn stream in the same order on every
machine, so a lockstep game's waves need no message. A world a menu has frozen sends none.

### Attacks

With `attack_damage` above 0 (`attack_damage`, `attack_range` and `attack_tags` were appended to
`Crowd` after part 1's fields) the units **attack what they reach**: every entity with a
`Health` that is not dead and whose `Tag` is one of `attack_tags` (a comma list; empty is the
`target_tag`) is an attackable, with its collider's footprint (or a half-metre disc). At the
start of each step, through the spatial hash just built, the step counts the live units within
`attack_range` metres of each attackable's edge and reports `units × attack_damage × dt`
(`Simulation.attacks`, in entity order). The Session takes it off the target's health by the
rule a `Hitbox` or a `Projectile` deals damage by — refused inside the invulnerability window,
so give a base `invulnerable: 0` for a crowd's steady damage — and queues a `hit` about the
target from the crowd's entity, and a `death` when it falls, for the next frame's drain: a
reaction row, a `zigame.on("hit")` listener and the event trace see the swarm's damage like
any other. A turret with `destroy_on_death` falls, its collider goes with it, and the field
opens again.

⚠ `crowd_ops.applyAttacks` queues the `hit` and the `death` with `bus.emitNextFrame`, never
`emit`: the crowd steps after the behaviours drained this frame's queue, and the next frame's
`beginFrame` clears that queue, so an `emit` here would never be read.

### The tick, in the frame

The ops and the Session's two per-frame calls are `src/ops/crowd_ops.zig` over `src/crowd/`.
`Session.crowds` is a `Crowds` — a side table keyed by entity, the engine's way of holding
runtime state too big for a component (the procedural worlds' registry, `Session.procgen`, and
the physics world's bodies are kept the same way). `Crowds.sync(world)` (the Session calls it
through `crowd_ops.sync`) makes an instance for every
entity with a `Crowd` (and puts a hidden, unregistered `crowd.Handle` on the entity, the way a
particle emitter's pool rides the World), remakes it when a structural field changed, drops
it when the component or the entity goes, and re-lays ground, obstacles and targets when the
world moved. It runs when a world is adopted (a load, Stop's restore, a snapshot), every
stopped frame, and at the start of every playing frame. It also puts the handle right: an
entity made anew on the same id has none, and a rollback brings back the one of that frame,
whose crowd may be gone.

While playing, `Crowds.tick` steps each crowd at its own `tick_rate` through an accumulator
over the Session's fixed step (at most four steps a frame, the accumulator snapped to zero so
1/60 twice is 1/30 once forever). It runs **after the scripts** — a spawn or a kill a script
asked for this frame is in this frame's rows — and **after physics**, so the walls are this
step's; it is its own `crowd` lap in `bench`, `get_timings`, `get_perf` and the Chrome
trace. Stop and every scene load reset the table with the physics, and the world they bring
back remakes the crowds with their starting units from the same seed — so the digest after
Stop is the digest before Play.

Every death a step or a `crowd_damage` makes is a **`crowd_death` row** in the event trace on
the crowd's entity, with the unit's id and where it fell — at most `max_death_rows` (16) per
crowd per step, the last row carrying how many `more` died that step — which is how a test
proves a turret killed what it aimed at without a picture. Each drained death is also emitted on
the event bus and delivered to Lua `zigame.on("crowd_death", fn)` listeners (`{crowd, unit, x, y, z, more}`).
Crowd rows are also persisted in `save_game` / `load_game` saves alongside `Persist` entities.
A saved crowds blob is a stranger's bytes: it is checked whole before any crowd changes (slots
and generations in range, every row finite, positions and climb within 1e9 m, walk phase 0 to 1),
and a load gives each crowd back under the id the load gave its entity.

### Gameplay queries

What a turret, an explosion and a wave counter ask, as free functions over a `Simulation`
(`queries.zig`) shared by the ops and the Lua table (every query scans the rows in index
order — exact, allocation-free, a fraction of a millisecond at a quarter of a million rows):

| Lua (`zigame.crowd.*`, [SCRIPTING](SCRIPTING.md)) | Answers |
| --- | --- |
| `count(crowd)` | live units |
| `spawn(crowd, count [, {x, y, z} [, radius]])` | units in a disc (at the crowd entity when no point); how many fit |
| `in_radius(crowd, {x, y, z}, radius [, max])` | an array of `{id, x, y, z, health}` rows |
| `in_cone(crowd, apex, {x, z}, radius, angle_degrees [, max])` | the rows in a cone on the ground |
| `count_in(crowd, corner, corner)` | live units in a box on the ground |
| `raycast(crowd, origin, direction, max_distance [, hit_radius])` | the first unit along a ray, or `nil` |
| `damage(crowd, {x, y, z}, radius [, amount])` | hurt every unit in the 3D sphere (`amount` 0 or omitted kills); how many were hit |
| `damage_unit(crowd, id [, amount])` | hurt or kill one unit by stable id; `false` when gone |
| `kill(crowd, id)` | one unit by id; `false` when it is already gone |
| `clear(crowd)` | remove all live units immediately without emitting deaths; returns count removed |
| `set_target(crowd, pos_or_nil)` | override (or clear with `nil`) the flow-field target directly from Lua |
| `flow_at(crowd, pos)` | sample flow-field steering direction `{x, z}` at a world point, or `nil` outside |
| `unit(crowd, id)` | one row, or `nil` |
| `nearest(crowd, {x, y, z}, radius)` | the nearest live unit in reach (the lower row on a tie), or `nil`: what a turret aims at |
| `stats(crowd)` | `{alive, capacity, spawned, died}` over the crowd's life: a score's and a wave counter's numbers |

`crowd` is the entity carrying the `Crowd` (a handle or an id); a session with no crowds, or
an entity without one, answers nothing (0, `{}`, `nil`) rather than failing the script. The
console's read-only environment (a watch, the agent's `eval`) has a `crowd` table with the
questions only — `crowd.count(Swarm)` — and no path to a write.

### The doors

Every capability is one op with three doors:

| Op | MCP tool | CLI | Chat |
| --- | --- | --- | --- |
| `crowdStats` — every crowd's units alive of its capacity, spawned and died, steps, the field's cells and rebuilds, mean ms per step per phase, the pool's threads | `crowd_stats` | `zigame crowd <dir> stats [--json]` | `/crowd_stats` |
| `crowdSpawn` — units in a disc, up to the capacity | `crowd_spawn` | — | `/crowd_spawn <entity> [count] [--at x,y,z]` |
| `crowdDamage` — hurt or kill in a sphere; the deaths are trace rows at once | `crowd_damage` | — | `/crowd_damage <entity> <radius> --at x,y,z` |
| `crowdQuery` — the units in a sphere, the first `max` with their rows | `crowd_query` | — | `/crowd_query <entity> <radius> --at x,y,z` |

Spawning, damage and queries are live session state, like the selection and `inject_input`:
no file changes and no checkpoint is made, so they have no CLI door (a CLI process has no
running crowd to reach) — `crowd_spawn` and `crowd_damage` are mutating tools a read-only turn
refuses, `crowd_stats` and `crowd_query` are not. The component itself is edited like any
other: the drawer's sliders, `set_component`, `zigame scene set`.

**Before a crowd's first step** `crowd_query`, `crowd_damage` and the Lua rows answer with the
entity's height (0 where that is lower), not with the ground a unit is drawn on, and a sphere
counts height too: one around a unit seen on a hill finds nothing until the crowd has stepped.

Seeing it: the **`flow_field` debug-draw layer** ([EDITOR] → "Debug draw") draws
each crowd's region as a dashed rectangle and its field cell by cell on the cell's own top — a
direction as a short teal line, a blocked cell as a red cross, a target cell as a white ring —
sampled every n-th cell so a 512 m field stays inside the pen's budget. `zigame screenshot
<dir> --debug flow_field`, `set_debug_draw {"show":["flow_field"]}`, the bug chip's row. The
debug builder reads the field through the hidden `crowd.Handle` on the entity, as the renderer
reads the rows: neither reaches into the Session.

### Determinism, the digest and the lockstep save

The crowd is on the simulation path of a lockstep game, so:

- `Session.stateDigest` folds every crowd's rows into the world digest — order-independent
  over crowds, exact over every row in order, floats canonicalised as the world digest does.
  **A scene with no crowd digests exactly as it always did**, so every recorded `.replay`
  still matches. The gate holds the digest equal after 600 steps on 1, 4 and 8 threads.
  ⚠ The rows are ticked on `util/jobs.zig` by its contract: a partition writes only its own
  output and the caller folds in index order — break it and the digest differs by thread
  count (`gate25a_tests.zig` is what catches it).
- **Across targets**: `crowd/golden_tests.zig` pins a Swarmfall-shaped run — a wall
  and a gap, a base area, two waves, the attacks; 600 steps on one thread, folded with the
  marched field — to one number, and `zig build web-test` runs it as wasm32-wasi under Node:
  `0x82038c396afc93e5` on x86_64 Debug and ReleaseFast and on wasm32 alike. ⚠ A change to the
  field, the steering, the spawn stream or the attacks moves it: re-pin it from the failure's
  printout in the same commit and run `web-test`.
- A read-only console line never makes a crowd: the console's own check ("a read-only line
  changed the world") caught the first version doing so, and now crowds are made with the
  world and never from a watch.
- **The lockstep save** the networking stream calls: `Crowds.serialize(allocator)` writes
  every crowd's rows, free slots, generations, spawn stream, counters and clock as bytes
  (`ZGCS`, little-endian; `Simulation.serialize` is one crowd's, `ZGCR`), and
  `Crowds.restore(bytes)` puts them back onto the crowds `sync` made for the same world — the
  field is rebuilt from the world, never saved. `simulation_tests` and `system_tests` hold a
  restored crowd to the same digest and the same future as the original, mid-way between
  two reorders, and `crowd_ops_tests.zig` carries a playing siege (a wave out, the next to
  come, the base under attack) from one Session to a second through a world snapshot plus
  `Crowds.serialize`: the same digest at once and 400 steps later. Lockstep itself needs no
  save — every peer steps the same crowd from the same frames — so this is the save a late
  joiner or a desync report would use.
- **A trial** (`Crowds.beginTrial`, then `undoTrial` or `keepTrial`) is for a chunk of the
  agent's Lua, which is taken back when it fails (docs/SCRIPTING.md → "The agent's Lua"). While
  it lasts no crowd is destroyed, only set aside, and what comes back is the table itself, in
  its order: also a crowd that had gone from the world, moved or been given another size with no
  step since, as happens while a menu pauses the game. The next step deals with those.

### Drawing

A crowd is **drawn from the GPU** (`gpu/crowd_draw.zig`). Authority stays on the CPU:
nothing on the GPU writes a row, so the simulation, its digest and a replay never depend on
it. Every frame, per `Crowd` entity, `WorldRenderer.collectCrowds` → `CrowdDraw.prepare` (the
upload and the draws), then `CrowdDraw.dispatch` once for every crowd (the cull, "Occlusion"):

1. **The rows go up**, the simulation's own arrays (`x y z hx hz phase vx vz id` and the alive
   bytes) into one storage buffer, one `wgpuQueueWriteBuffer` per array — a memcpy each, no
   loop over the units. The CPU never walks the rows to draw them (part 1's walk of 250,000
   rows into 176-byte instances was 8.2 ms of CPU a frame; this is 1 ms for everything).
2. **The cull pass** (`shaders/crowd_cull.wgsl`) runs one invocation per drawn instance —
   a unit, or one of its followers — places it ONCE into a 32-byte record every draw stage
   reads, and appends its number to each list it belongs in: the camera's mesh list (a sphere
   against the frustum the frame draws with), its mid-distance list past `lod_distance` ("A
   mid-distance mesh") or its card list past `impostor_distance`; each
   sun cascade's mesh or card casters (against the cascade's own light frustum, **and only
   when its shadow can land on a receiver that samples that cascade** — below); the
   point/spot casters (against each light's reach) and the nearby page of a soft sun.
   Each append counts itself into that list's indirect-args slot with an atomic. The atomics
   decide the order. An opaque, depth-tested draw gives the same picture in any order.

   **The nearby page** (docs/RENDERING.md → "A shadow under a roof") can reach past the
   first cascade. Its four tiles share their axes, so the cull pass projects a unit's sphere
   once, tests the four offsets together and lists the unit once if it meets any tile.
   With up to three cascades the page borrows the fourth cascade's list space. With four
   it takes a separate storage binding. The mesh list takes four bytes per possible
   instance, followers included. Cards and mid-distance meshes each take another list when used.
   Each list rounds up to a multiple of 64 instances. The main binding stays within 128 MiB.

   **A unit casts only into the cascades it can shadow** (`crowd_draw.cascadeSlabs`,
   `reaches_cascade` in `shaders/crowd_common.wgsl`). The cascades' light volumes overlap,
   so the volume test alone put every unit in two or three lists. But `pbr.wgsl` reads
   cascade k only for a receiver whose view depth is in k's slice — from where the cascade
   before it starts fading into it (the blend band) to k's split; one cascade is read at
   every depth — and a shadow lands on a receiver along the light from the caster, below its
   top: every receiver of the frame is above the **receiver floor**, the lowest point of every
   drawn mesh's box (`WorldRenderer.noteReceiver`) and of every crowd's ground (a unit
   stands on its cell's ground plus its climb; units receive their neighbours' shadows). So
   the receivers a caster can shadow lie in its sphere swept along the light down to that
   floor, widened by how far around a receiver its lookup reads (5 texels of the cascade:
   the normal offset, the tent and the bilinear footprint; 95 with contact-hardening
   shadows), and their view depths are one interval: the caster stays in cascade k when that
   interval meets k's slab. A card's quad reaches √2 times the sphere off the light's line,
   so a card is tested with that radius. A draw with no box (a skinned pose, a mesh
   particle) leaves the frame with no floor, and the sweep is then unbounded along the
   light: the test still holds, it just keeps more. Nothing is guessed: a frame with the
   test (`WorldRenderer.crowd_cascade_slices`, on) is the frame without it
   (`crowd/render_tests.zig`: 3,600 units across both splits and both blend bands of a
   three-cascade sun, the sun behind the camera and ahead of it; 3,650 list entries for
   3,600 instances instead of 7,084, and 3,478 instead of 7,474). ⚠ `pushDraw` lowers the
   floor for every mesh it draws; a new path that draws a shadow receiver outside `pushDraw`
   must call `noteReceiver` too, or the casters that shadow it leave the cascade.
3. **The draws** are ordinary `forward.DrawCommand`s with an `IndirectDraw`: the main pass
   draws the mesh list with `drawIndexedIndirect` through a PBR pipeline spliced like a custom
   material's (`crowd_vs.wgsl` + `pbr.wgsl`), the card list with `drawIndirect`; every shadow
   pass draws its own list (a closed primitive's back faces culled — the same map for half the
   triangles).
   ⚠ A GPU-driven draw (`forward.DrawCommand.indirect` set) has no instances in the instance
   buffer, so any pass that walks the draws and reads `instance_offset` must skip it.
4. **The motion**, only on a frame that draws motion vectors (motion blur, TAA; docs/RENDERING.md →
   "Motion vectors"): after the cull, `shaders/crowd_motion.wgsl` goes over the instances once
   more, hands each the place it was drawn at on the last frame and keeps this one, 48 bytes an
   instance on the GPU. A place belongs to a unit's stable id, so a unit whose row moved up when
   another died keeps its own, and one that is new or was not drawn last frame starts where it
   stands. The motion pass then draws the camera's lists from both places, and an animated unit
   in the pose its clip had on the last frame.

The GPU builds the matrix part 1's walk built, so **the GPU-driven frame is part 1's picture,
shadows included**, and a culled frame equals an unculled one
(`crowd/render_tests.zig`; part 1's walk stays behind `WorldRenderer.crowd_gpu_driven =
false` as the reference). Under a three-cascade sun a couple of bytes in 300,000 differ
from the walk, the same with the cascade test on or off: part 1 casts every face of a unit
and the GPU path the faces toward the light, and a texel centre exactly on a unit's
silhouette in the light's view can go to either side of that edge. A pixel test that
compares two crowd frames stands sphere units on a grid, apart (`gridUnits`): two units
that intersect have pixels where their depths are the same float, and which wins such a
tie is the draw order — the cull pass's atomics, different from run to run (now and then a
pixel one level off; cubes' tops all lie in one plane and tie everywhere they overlap). The counts come back one frame late through a readback ring
(`FrameStats.crowd`; `get_perf`'s `crowd_meshes`, `crowd_lod_meshes`, `crowd_cards`,
`crowd_culled`, `crowd_occluded`);
`CrowdDraw.readCountsNow` waits for them in a test. The browser draws the same way (the WebGPU
bridge gained `drawIndirect`/`drawIndexedIndirect`) and reads no counts back.

**Followers** (`Crowd.followers`, 0 … 15): each simulated unit draws that many more instances,
placed by the cull pass from a hash of the unit's **stable id** — a loose file behind it, a
little to one side, out of step, a primitive's bobbing a tenth of its height on its ground
height (a vertex-animated unit's does not bob: its walk is its motion, and the bob lifted a
walking creature's feet off the ground) — so a follower keeps its place through every reap and
reorder. 250,000 simulated units with three
followers are the million. They never touch the rows: **a draw-only field
(`FieldDescriptor.presentation`) is skipped by the state digest**, so followers on and off keep
one digest (`harness/digest_tests.zig`, the gate), and a crowd scene digests exactly as it did
before the part 2 fields existed (pinned at 272887b). `followers`, `impostor_distance`,
`model`, `walk_clip`, `idle_clip`, `look`, `lod_model`, `lod_distance`, `attack_clip` and
`climb_clip` are all draw-only.

**Impostors** (`Crowd.impostor_distance`, 0 never): past it a unit and its followers are
cards. The atlas — 8 cells around the unit × 4 from the side to straight above, 64 texels a
cell, the unit's own normals and coverage — is baked once from the mesh (or the vertex
animation's first walk frame) by `shaders/crowd_bake.wgsl`; a card faces the camera exactly
and blends the four cells around the view, and is lit by the same `shade` as the mesh. Where the
four disagree on the normal their mean is short, and the light on the card is as much less, but
for the sky's part (`impostor_normal`): at full length it made a figure's cards a tenth lighter
than its models. So the far band of a crowd keeps its colour within three levels (the impostor
test: 71.1/61.6/45.8 against the meshes' 73.1/64.5/48.5; ninety foxes: 137.8 against 139.0). The
card is cut to the unit's box seen that way (the cell frames the whole sphere) and tests coverage
before it lights. It is lit where the unit's front is, on the ellipsoid that fills its box
(`card_place`): the card itself stands in the unit's middle, where the shadows of its neighbours
are that never reach its front.

**A card's shadow** is the unit's outline, in the sun's cascades and in every point light's cube
faces and spot's map alike: a quad turned to the light — the direction depth grows in a
cascade's orthographic projection, or the eye of a point face's or a spot's perspective one,
found where its clip x, y and w all vanish — as wide and tall as the unit's box seen from
there, grown by how much further from a point light it stands than the unit, and cut to the
cell of the atlas nearest the way the light comes (`vs_card_shadow_cut`). It steps back from
the light just past every corner of the unit's own card, so a card never shadows itself. What
of it would then be under the ground, most of a long creature's, lies a little above the feet
instead, moved along the light, so its shape stays (`above_ground`). What a unit shows below that
height is lit as if it were just above it (`CARD_SHADOW_LIFT`), or its feet would stand in its own
shadow. A crowd whose mid level is past twice its distance throws the same, and has an atlas for
it.

**What it can't do:** the shadow is one of eight views around the unit. When the light comes about
20 degrees off a long animal's length, the nearest is the view from straight behind, so a fox
throws a thin streak where its model throws a broad body. A low sun shows it most.

**Past 50,000 drawn units** (`cut_shadow_cap`, followers counted) a crowd's cards throw a
rectangle as large as that outline (`vs_card_shadow`): depth only, no fragment stage, so early
depth testing stays on. Cut, a dense swarm's shadow map is all overdraw. The rectangle has the
outline's own area, its middle, and its long side where the figure's is; `shaders/crowd_outline.wgsl`
measures the three once for each cell of the atlas, right after the bake. So the ground under a
swarm gets about as much shadow as its figures throw, and at that number nobody sees its shape. With
a low sun it begins a little away from the feet, as thin legs count for little in its middle.
A crowd changes over a quarter past the limit and back at the limit, so one whose size goes up
and down around it keeps its shadows.

What it costs on an Apple M5 at 1920 × 1080, in the sun's maps:

| Drawn units | Whole box, as in 1.0 | As it is now | Cut at every size |
|---|---|---|---|
| 20,000 people, cards past 57 m | 9.7 ms | 10.0 ms | |
| 49,000 people | 9.2 ms | 9.9 ms | |
| 49,000 people, four to a square metre | 36.3 ms | 37.4 ms | |
| 200,000 creatures, cards past 120 m | 1.1 ms | 1.4 ms | 3.2 ms |
| 1,000,000 creatures | 4.8 ms | 6.2 ms | 16.4 ms |

The last column is from another run, where the whole box took 1.2 and 5.5 ms. The whole frame is no
dearer: 22.4 ms with the whole box and 20.8 ms now for 200,000 creatures, 76 and 73 ms for a million.
For the people most of it is the near figures' own meshes. Until 1.1 every crowd threw the whole
box, several times the figure's own shadow: the ground under a crowd turned dark along a line that
went with the camera, where the cards begin, and a quarter of the cards stood in the boxes of
their neighbours.

Measured (`crowd/render_tests.zig`): ninety foxes seen from 45° above shade 2.8 % of the ground
as models, 3.2 % as cards and 3.0 % with a mid level past twice its distance; as a crowd past
the limit throws them 3.7 % and 3.5 % (whole boxes: 9.1 % and 8.5 %). Twelve cubes seen from
12 m shade, as meshes and as cards: under a low sun 458 and 499 pixels, under a high one 136 and
173, under a point light 520 and 499, under a spot 540 and 528. A card's cull radius is wider than
its unit's sphere — √2 for the sun's cascades, 4 for a point light's reach — because the quad's
corners and a point light's growth reach past it.

**Vertex animation** (`Crowd.model`, `walk_clip`, `idle_clip`): a skinned glTF's two clips
baked once (`assets/vat.zig`, through the engine's own `animation/motion.zig` — a baked frame
IS the skinned pose, the Fox's 41,472 vertex-frames to 0.000000 against the animator's CPU
skinning) into two vec4 a vertex a frame, merged into one mesh, held in a storage buffer (a
model's vertices pass a texture row's 8,192). Each instance blends two frames: the walk at its
own walk phase while it moves (row speed above 0.1 m/s), the idle on the frame's clock offset
by its phase while it stands; the model is scaled to `unit_height`, feet on the row, facing its
`hx/hz` (glTF +Z), and its shadow plays the same frames. One unit against the same model as an
entity through the skinned pipeline at the same time of the clip: 0 pixels differ. The bake is
not written anywhere: it is a pure function of the file and the two clip names, a few
milliseconds, kept on the GPU per file generation (a reloaded file bakes again). Afterimage's
fighters bake their two crowd clips in 26 frames, 4.2 MB; Swarmfall's swarmling (541 vertices,
734 triangles) its walk and idle in 84 frames, 1.5 MB. A **closed** bake (`vat.isClosed`: the
split vertices welded, every directed edge meeting its reverse once) casts its shadow with back
faces culled, as a closed primitive does; any other keeps both.

**Out of step.** Every unit of a wave spawns on walk phase 0 and the phase advances with the
distance walked, so a front of units side by side marched in step. A vertex-animated unit adds
an offset of its own, from its stable id and `seed` (`crowd_draw.leaderPhaseOffset`, the
shader's hash mirrored in Zig; ⚠ a test that sets a row's phase and expects a frame must
subtract it) — constant per unit, so the walk still advances a cycle every
1.2 m and a planted foot stays planted, and the idle is out of step the same way. A thousand
units: every tenth of the cycle holds 60 to 140.

**The model's look** (`Crowd.look`: `material` as before, or `model`): every vertex wears its
primitive's file material as an entity draws it — base colour factor, metal, roughness and glow
(`emissiveFactor` × `KHR_materials_emissive_strength`). The bake keeps it per vertex
(`vat.Vat.looks`, two vec4 a vertex: albedo + metal, glow + roughness), uploaded after the
frames in the same storage buffer; `vs_crowd_vat` reads it into the varyings `shade` takes, so
one draw still draws the whole swarm and the material boundaries (split vertices in the file)
stay sharp. The impostor bake writes two more targets with the look, premultiplied by coverage
(they clear to zero, and a card divides its four cells' blend by the blended coverage, so no
silhouette takes the clear colour); the glow is baked compressed, g / (1 + g), and expanded after
the blend — blended as radiance, a quarter of a glowing seam lit a pixel as brightly as the seam
(2.7 times the meshes' glowing pixels; compressed, 1.6). A card reads its look from the cell
nearest the view (two samples, divided by that cell's coverage) and blends all four only where
that cell does not cover the point: blended always, it was eight samples a fragment (5.5 ms for a
million cards) and a dark flank and the orange back met in one pixel (+5 red on 42 in the far
band; now within 2.2). A base-colour TEXTURE is left out (its factor stays; one log line). One
swarmling in its look against the same model as an entity through the skinned pipeline: 0 pixels
differ of 19,200, 137 glowing pixels each.

**`bake_vat`** is the bake's three doors — `zigame vat <dir> <model> [--clips A,B] [--fps N]
[--json]`, the MCP tool `bake_vat`, `/bake_vat` in the chat — over one op
(`ops/vat_ops.zig`): the model read with its import sidecar the way the renderer's cache reads
it, baked exactly as a crowd with that `model` will be, and reported (vertices, triangles,
each clip's first frame, frames and length, the frames' bytes, the box, the bake's
milliseconds). It writes nothing; it is how the agent learns a model's clip names and its
weight before it hands a crowd the model, and a refusal names the missing file or clip.

### Occlusion

A unit hidden behind the level's walls is left out of the camera's lists: **Hi-Z occlusion**
(`WorldRenderer.crowd_hiz`, on), against the pyramid of the frame's own depth that everything is
tested against: docs/RENDERING.md → "What hides what" says how the occluders are chosen, drawn and
made into it. The crowds' cull passes run in `CrowdDraw.dispatch`, once every crowd is prepared,
the frame's opaque draws are uploaded and the pyramid is recorded, before any pass draws a crowd
(`world_hiding.layOutOnGpu`). ⚠ `CrowdDraw.prepare` only uploads: a new caller of
`prepare` must call `dispatch` too, or its lists stay empty and nothing is drawn.

- **A frame with a crowd in it always looks**, however few triangles there are otherwise: what a
  crowd draws counts as what could be hidden. A one-sided plane turned away hides nothing, as the
  main pass draws nothing of it.
- **The test**, in the cull pass, for every instance the camera's frustum keeps (a unit and
  each of its followers by its own sphere): `hidden` of `shaders/depth_hidden.wgsl`, with the
  sphere's box. It reads up to 8 × 8 texels: read 2 × 2, a coarser texel reached over the top of the
  wall in front of a unit to the farther depths beyond.

It is conservative and has no history, so nothing pops in: a hidden unit's every pixel would
have failed the main pass's depth test against an occluder, so the frame is the frame without
the test (`crowd/render_tests.zig`: 900 units in front of and behind a 16 m
wall, 426 of the 768 in the frustum hidden, 0 bytes differ; the same wall as a one-sided
plane turned away hides none; with two followers each, 1,192 hidden). **Units
never occlude each other** — only the occluders' depth is in the pyramid, and a dense swarm's
own depth would need the swarm drawn first. The shadow lists are untouched: a hidden unit
still casts. Hidden instances are counted (`Counts.occluded`, `get_perf`'s `crowd_occluded`,
part of `crowd_culled`). The browser draws the same way — storage buffers, a depth texture read
in a compute pass and dynamic uniform offsets are all core WebGPU, no new bridge call.

### Attack and climb

A crowd plays more than its walk and its idle (`Crowd.attack_clip`, `climb_clip`, both
draw-only). The cull pass decides, once a frame and for every instance it lists as a mesh,
what its animation shows, and writes it into the placed record every pass reads — so a unit's
shadow strikes when it does:

- **the attack** while the instance stands within `attack_range` of something its crowd
  attacks — the rule the simulation counts damage by ("Attacks"): `Footprint.distanceTo`'s
  arithmetic, mirrored in `crowd_cull.wgsl` (`attack_distance`) and in Zig
  (`crowd_draw.encodedDistance`, which a test holds to the footprint point for point), over
  the 32 attackables nearest the camera (`crowd_draw.encodeAttackables`; a turret beyond them
  is too small to see strike), and only while `attack_damage` is above 0;
- **the climb** while it stands more than a quarter of its height up the pile — the `climb`
  row, uploaded with the others (a follower climbs with its leader);
- else its walk or idle, as before.

Both play on the frame's clock offset by the unit's own phase, so a front of attackers strikes
out of step. A follower is tested where it stands: the front rank at the base strikes, the
units pressing behind it idle. Nothing here writes a row — ⚠ never add a simulated per-row
state for the draw's sake: the simulation, its digest, the lockstep save and gate 25c must never
see it, and ten seconds of Swarmfall's drill digest
`72172fa1c3191bf5` with every clip named or none. The bake takes the two clips beside the walk
and the idle (`assets/vat.zig`: every clip keeps the box of its own frames), scales the unit
by the walk and idle's box (`vat.Vat.boxOf`, `VatGpu.bounds`) — the attack rears to 0.756 m
where the walk reaches 0.681, and a bake of all four would otherwise draw every unit 10 %
smaller — and culls it by every pose's (`VatGpu.reach`).
One swarmling in reach of a base against the same model as an entity at frame 13 of its attack:
1 pixel differs of 19,200 (2,828 from its idle); one a metre up the pile at frame 7 of its
climb: 0 (`crowd/render_tests.zig`).

### A mid-distance mesh

Past `lod_distance` a unit is drawn as `lod_model` — a lower-poly glTF with the model's rig and
clips (Swarmfall's is the art pipeline's `lods.mid`, docs/ASSETS.md): baked with the same clips, it plays the model's frame numbers and is drawn at
the model's scale, so nothing moves at the switch but triangles. A level whose clips are not
the model's frame for frame is refused with one log line (`VatGpu.sameFrames`). The cull pass
keeps a third set of lists — the camera's, each sun cascade's and the point/spot lights' —
between the meshes and the cards, laid out only for a crowd that has one. Its main binding
has eighteen sections, so such a crowd draws at most 1.86 million instances (`max_drawn_lod`).

**Its shadow.** A mid-level unit casts its own mesh's shadow while it is within twice
`lod_distance` (`lod_mesh_shadow_reach`), where a shadow is still a creature on screen; past
that, its card's, exactly as a card does. Inside the million the meshes' shadows were most
of the frame: 35.9 ms with them, 14.6 ms with the sun's shadows off, on the same view.

**The switch, measured** (`crowd/render_tests.zig`): a rank of eleven swarmlings, every way
turned and walking, drawn at 1920 × 1080 as the model and then as the mid level at 12, 18, 24
and 32 m. At 18 m the mid level covers 2.0 % fewer pixels, the mean difference over every pixel
either covers is 8.4 levels and 8.0 % of them move more than 32 — where one 60 Hz frame of the
creature's own walk changes 25.3 levels and 29.4 % of them. The test holds the switch under half
a walking frame at every distance from 18 m and the coverage within 7 %; the far band of a
1,200-unit crowd past 22 m keeps each channel's mean within a level of the model's (cards are
held to 4). Culling still changes no pixel with three levels in the frame.

## Swarmfall: the crowd in a game

`zigame new <dir> --example swarmfall` (docs/TEMPLATES.md → "Examples") is the slice the crowd
was made for: a valley, two walls with a gap, a base, two gates sending ten growing waves
(about 92,000 units in all), one to four players flying builders that place turrets with the
team's credits and fire into the swarm, in **lockstep** co-op. Everything the swarm does is
the engine's — the `Crowd`'s field and attacks, the `CrowdWaves` gates; the scripts keep
score, fly the builders and fire the turrets (`zigame.crowd.nearest` + `zigame.crowd.damage`).
The screens the game shows neither pause nor capture input, so a lockstep match never stands still; the
menu on Esc is open on one machine, and the others play on (docs/NETWORKING.md → "A menu in a match").

The crowd ticks at 30 Hz (its `tick_rate`), and since 2026-10-02 so does the lockstep that
carries it (`project.json` → `"net": { "tick_rate": 30 }`, docs/NETWORKING.md → "The lockstep
tick rate"): one input frame a player and a crowd step per lockstep tick, the game still
stepping every 60 Hz frame between them on the same frames. The units are drawn GPU-driven
with three visual-only followers each and cards past 140 m, and since 2026-10-03 every one is
**the swarmling** — a six-legged drone the art pipeline made from a description
(docs/ASSETS.md): `model`, `walk_clip`, `idle_clip` and
`look: model`, all draw-only, so ten seconds of the drill digest the same with the creature as
with cubes, gate 25c keeps its digest and its 2,748 kills, and the seven play tests pass. Since
2026-10-09 a swarmling in reach of the base or a turret strikes at it, one high on the pile
scrambles ("Attack and climb"), and past 24 m it is the mid level ("A mid-distance mesh").

⚠ A Script added from Lua (`entity:add("Script", { path = ... })`, as a builder places a
turret) takes its file's declared field defaults only ; before, every field
started at 0.

**Measured, not guessed: Lua turrets at scale.** A turret's shot is two row scans
(`nearest`, then `damage`), a fraction of a millisecond at 100,000 rows; turrets fire four
times a second, so 30 turrets are about two shots a frame. The numbers are in the table below;
that is why the turrets are Lua and not a component.

## What is left

Left of the drawing: units occluding each other (the
pyramid holds the level's opaque geometry only — "Occlusion"); a cascade's receiver floor
that a skinned draw or a mesh particle does not take away (a draw with no box leaves the
frame with no floor, and the cascade test then keeps every caster whose sweep along the light
meets the slab); and the editor's camera toggle remembering `game` across a restart. Of the
model's look: a base-colour texture is left out of the look (its factor stays); and a card
blends its atlas's cells, so where a dark flank and an orange back meet in one pixel the far band
reads a little oranger than the meshes (+2 red on 42 in `crowd/render_tests.zig`, with the
nearest cell's look; cubes, one colour all round, keep within 1). Of attack and climb: a unit
shows the attack around the 32 attackables nearest the camera, and a follower decides for
itself where it stands (the front rank strikes, the press behind it idles); the climb is a pose
on the pile, not a path — a climbed unit walks straight at its target (the field per height
band below). Of the mid-distance mesh: the switch is a hard one, measured under half a frame of
the walk (no cross-fade); the mid level drops the mandibles; and in a crowd past 50,000 units its
shadow past twice its distance is a rectangle where the mesh's was a creature; and a free camera close to a
whole wave-10 mound (every unit within 24–140 m, all mid meshes) runs at 42 fps, not 60 — cards
nearer, or a lower level past the mid one, would be next. In the simulation: a parallel
counting sort (the hash's serial half is a third of the step), a field per height band (a
climbed unit walks straight at its target today), formations and a per-unit target, dynamic
bodies as moving obstacles (only static colliders block — a turret is static, so it does), a
moving `Crowd` entity without a
rebuild (its position is structural), and drawing the reorder's worst step back under the
mean. For the game: the lockstep input stream cost ~17 KB/s a peer at 60 Hz until 2026-10-02
(the last twelve frames in every message); acknowledged, run-length coded frames at a 30 Hz
lockstep tick bring four players to about 3.5 KB/s a peer, under the pitch's 5 KB/s, with the
host — which relays every client's frames in the star — at about 8.5 KB/s
(docs/NETWORKING.md → "Bandwidth" names what is left). A unit has one way to hurt (a steady
`attack_damage`); bursting, ranged and chain-reaction units are a game's next ask.

The eight-direction funnel part 1 recorded here is fixed: the field is marched (fast
marching, "Flow fields" above) and a target is an area.
