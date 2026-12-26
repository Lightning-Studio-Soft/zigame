# Procedural worlds

A **`Planet`**** or a **`TerrainVolume`** is a component; the shape of the world is a
**generator graph** in a plain JSON file the agent edits like any other; the world streams in
**chunks** around the camera on the CPU; every dig, fill and smooth is a line in an **edit log**
saved with the project; and **seed + graph + edits is the world** — the same numbers make the
same chunks, bit for bit, on every machine and any thread count. There are also the
**floating origin** (a planet breaks 32-bit floats), **structures by rule** (wave-function
collapse over a tile set as data), **scattering** (foliage and rocks as instances), the
**atmosphere sky** with day and night (docs/RENDERING.md → "The atmosphere sky"), **edits over
the network** (host-authoritative, a late joiner gets seed + log), the **browser digest** (one
pinned number natively and in wasm32) and the **Seedworld** example that plays all of it.

The code is `src/procgen/planet.zig` and the files it names (core tier, no C, no GPU, no I/O),
`src/ops/procgen_ops.zig` (the Session's side table and the three ops), the renderer's chunk
pass in `src/gpu/world_terrain.zig`, the `chunks` debug-draw layer, `project/procgen_check.zig`
(`zigame check`) and the gates, `src/procgen/gate27a_tests.zig` (part 1) and
`src/procgen/gate27_tests.zig` (part 2). Part 2's files: `floating_origin.zig`, `wfc.zig` +
`structures.zig`, `scatter.zig`, `edit_sync.zig`, `golden_tests.zig`, and
`environment/atmosphere.zig` for the sky. The parked tree's older generators (`procgen/sdf`,
`generators`, `chunk`, `gpu`) stay where they were.

## The components

Both carry numbers and paths only; the live chunks are the Session's side table
(`Session.procgen`, one `Instance` per entity), never in the component.

| `Planet` field | Default | What it is |
|---|---|---|
| `radius` | 200 | The nominal radius in metres, before the surface is displaced (1 … 100 000). |
| `seed` | 1 | Which planet: another seed, another world from the same graph. |
| `max_height` | 20 | Metres the graph's surface value 1 stands for — the highest peak above (and deepest valley below) the nominal radius. |
| `graph` | `""` | The generator graph, `assets/<name>.gen.json`; empty is the engine's earth-like default. |
| `edits` | `""` | The edit log, `assets/<name>.edits.json`; named by the first edit made while stopped. |
| `resolution` | 16 | Cells along a chunk's side (8 … 32). |
| `detail` | 5 | Octree levels below the root (0 … 8): each halves the finest chunk. |
| `lod_distance` | 1.5 | A chunk splits while the camera is closer than this many chunk sizes. |
| `seamless` | false | Chunks of different detail are drawn as one surface where they meet. One made new in the editor, by the agent or with a command has it on ("Where detail levels meet"). |
| `material` | `ground` | What a biome the graph names no material for is drawn with (any `MeshRenderer.material` name). |
| `cast_shadows`, `receive_shadows` | true | As for a mesh. |
| `collision` | true | The ground is solid in the physics world (3D), as fine as there is whatever is drawn ("Collision"). |
| `structures` | `""` | A tile set, `assets/<name>.wfc.json`, whose ruins the seed stands on the surface ("Structures by rule"); empty places none. |

`TerrainVolume` is the same minus `radius`, plus `size` (a box in metres, `[96, 32, 96]`;
the ground plane is at half its height, solid from the graph's surface down to the floor, air
outside the box), `max_height` 8, `detail` 4 and `cuts_terrain`, false: set into the landscape under
it ("A volume set into a height map"). An entity with both is a planet.

The entity's `Transform` places the world: chunks and edits live in its LOCAL space, so a moved
planet keeps its craters; a scaled one collides at scale 1 (one warning — use `radius` or
`size` instead).

## The generator graph

A `.gen.json` file is a list of named **nodes**; every node evaluates to ONE number at a point
of the surface domain. For a planet that domain is the direction from the centre, sampled at
the nominal radius (so a node's `frequency` is per metre of surface); for a volume it is the
point on the ground plane. Three names at the top pick the outputs, and `materials` names one
material per biome id:

```json
{
  "surface": "relief",
  "caves": "caves",
  "biome": "biome",
  "materials": ["#3f7a34", "#c9b784", "#7d8287", "#eef2f5", "#2f5d86"],
  "nodes": [
    {"name": "continents", "kind": "fbm", "frequency": 0.012, "octaves": 5, "persistence": 0.5},
    {"name": "mountains", "kind": "ridged", "frequency": 0.03, "octaves": 4, "seed_offset": 500},
    {"name": "land", "kind": "curve", "input": "continents", "points": [[-1, 0], [0, 0], [0.35, 1], [1, 1]]},
    {"name": "relief", "kind": "blend", "a": "continents", "b": "mountains", "mask": "land"},
    {"name": "temperature", "kind": "fbm", "frequency": 0.008, "octaves": 3, "seed_offset": 900},
    {"name": "moisture", "kind": "fbm", "frequency": 0.01, "octaves": 3, "seed_offset": 1300},
    {"name": "caves", "kind": "caves", "frequency": 0.05, "octaves": 3, "threshold": 0.84, "max_depth": 30, "surface_fade": 6, "seed_offset": 1000},
    {"name": "biome", "kind": "biome", "temperature": "temperature", "moisture": "moisture", "rules": [
      {"id": 4, "height_max": -0.15}, {"id": 3, "height_min": 0.7}, {"id": 2, "height_min": 0.45},
      {"id": 1, "temperature_min": 0.2, "moisture_max": 0.0}, {"id": 0}
    ]}
  ]
}
```

That is the engine's **default graph** (`procgen/graph.zig` → `default_json`): continents from
low-frequency fbm, ridged mountains blended in over the land, caves in the first 30 m, five
biomes (grass, sand, rock, snow, sea floor). The `surface` output is in units of `max_height`
(clamped to −1 … 1), so one graph serves a 60 m moon and a 2 000 m world.

| Kind | Parameters | Value |
|---|---|---|
| `constant` | `value` | The number. |
| `fbm`, `ridged`, `billow`, `cellular` | `frequency` (per metre), `octaves` 1–8, `lacunarity` 1–4, `persistence` 0–1, `amplitude`, `offset`, `seed_offset` | Fractal Perlin (−1 … 1), ridged (0 … 1, sharp crests), billow (rounded), cellular / Worley (distance to the nearest feature point). `seed_offset` is added to the world's seed so two noises differ. |
| `add`, `multiply`, `min`, `max` | `inputs` (2–8 names) | The obvious combination. |
| `blend` | `a`, `b`, `mask` | `a` where the mask is 0, `b` where it is 1 (clamped). |
| `scale` | `input`, `factor`, `offset` | `input × factor + offset`. |
| `clamp` | `input`, `min`, `max` | Clamped. |
| `abs` | `input` | Absolute value. |
| `curve` | `input`, `points` (2–16 `[x, y]`, x ascending) | Piecewise linear, flat past the ends: a land mask, a terrace, a sea floor. |
| `warp` | `input`, `frequency`, `amplitude`, `seed_offset` | Domain warp: reads `input` at the point moved by three fbm samples. |
| `thermal_erosion` | `input`, `talus`, `step`, `strength`, `iterations` 1–2 | Material moves down slopes steeper than `talus` (height per metre) to the four neighbours `step` metres away. |
| `hydraulic_erosion` | `input`, `talus`, `step`, `strength` | Where the slope is steep the height is pulled towards its neighbours' mean: carved valleys. |
| `caves` | `frequency`, `octaves`, `threshold` 0–1, `max_depth`, `surface_fade`, `seed_offset` | An output: air where ridged noise is above `threshold`, within `max_depth` of the surface, fading in over `surface_fade` metres (0 leaves entrances open). |
| `biome` | `temperature`, `moisture` (node names), `rules` | An output: the first rule whose `height_min/max` (normalised height), `temperature_min/max`, `moisture_min/max` all hold names the biome `id` (0 … 15, an index into `materials`). |

**Erosion is per point, on purpose.** A grid erosion over a whole world is not a function of one
chunk, so it could not stream and could not be checked chunk by chunk. The per-point passes
read like the real thing at terrain scale, and they cost what they cost: one thermal pass is
**five** evaluations of everything below it per sample (25 for two iterations), which is why
the default graph carries none — the 2 m dig the gate holds to 16 ms is measured on the
shipped chain. Add one where the look is worth it.

**What `check` says** (`project/procgen_check.zig`, run by `zigame check` and the `check` tool):
a graph file that is missing or unreadable, not JSON, an unknown node kind, a reference to a
node that is not there, a cycle (with the node it closes at), a parameter out of its range, a
parameter the kind does not take (a typo), a missing required input, an output (`caves`,
`biome`) used as an input, `surface` naming an output — each an error against the graph FILE's
path with the node's name; a component whose `max_height` reaches its `radius`; an edit log
that is named and not valid; a volume to be set into a height map that can't be, or not all of
it ("A volume set into a height map"). A planet with a broken graph still draws in the editor — with
the default graph and one warning in the log — so a person sees a world while the agent fixes
the file.

**Determinism.** Evaluation is f32 arithmetic, `@floor`, `@sqrt`, `@abs`, `@min`/`@max`
and integer hashing in a fixed order — one implementation compiled into every target, no
platform libm anywhere on the path. The same file, seed and point give the same bits natively,
on ARM and in the browser; `graph_tests.zig` pins bit-equality and `gate27a_tests.zig` the
chunk digest across thread counts.

## The planet and the volume

`procgen/field.zig` is what a world IS: one function from a point in the entity's local space
to a signed number — negative inside rock, positive in air, zero on the surface.

- A **planet**: `d = |p| − (radius + height(dir))`, the graph's surface sampled at the
  direction's point on the nominal sphere and scaled by `max_height`.
- A **volume**: `d = max(y − height(x, z), box(p))` — a height field over the ground plane,
  air outside the box.
- **Caves** carve where `d < 0`: with the cave noise `c` above `threshold` within `max_depth`
  of the surface, `d = max(d, (c − threshold) / (1 − threshold) × 6 m × fade)`, the fade
  rising from 0 at the surface to 1 over `surface_fade` metres and back to 0 at `max_depth`.
- The **shell** is where a surface can be: a planet's radii `radius − max_height − cave depth`
  … `radius + max_height`; a volume's heights, plus its walls and floor. A chunk whose box
  misses it is neither split nor sampled, and a lattice sample more than four cells outside it
  answers a bound instead of running the graph (such a sample can share no crossing edge).
- **Biomes**: the graph's classifier over the normalised height at the point, one id per
  mesh vertex, one material per id.

## Chunks and meshing

The world is an octree over a cube of `rootHalf` (a planet's outer shell × 1.0625; a volume's
longest side × 1.0625 / 2) around the entity, split `detail` times. A chunk is `ChunkKey{level,
x, y, z}`: level 0 the finest, the root at `detail`; a level-0 chunk of a 200 m planet with
`detail` 5 is 13.3 m across, its cells 0.83 m.

`procgen/chunk_mesher.zig` samples the density at the corners of `resolution` cells a side
**plus a one-cell apron** all round, then runs naive surface nets: one vertex per cell with a
sign change (at the mean of its edge crossings), one quad per lattice edge with a sign change
between the four cells around it, wound counter-clockwise as seen from the air
(docs/RENDERING.md → "The winding contract"); the normal is the density gradient over the
cell's corners; a triangle a fold leaves wound against its corners' normals is flipped to
agree, or the back-face cull opened a hole. Triangles are grouped into **parts** by material
(the commonest biome of the three corners), one draw each.

Two rules keep chunks seamless and identical:

- **Positions come from a global lattice index**, `base + (lattice_min + i) × cell`, never
  from the chunk's own corner: `−1 + 8.3` and `7 + 0.3` are different f32s, and two chunks
  that placed a shared vertex from their own origins disagreed in the last bits (the seam test
  caught it). The apron makes both neighbours emit the quads across their shared face from the
  same samples, so those quads coincide exactly.
- Between two **levels** the two are joined when the world is `seamless` (the next section).
  Without it the coarser chunk's apron lies over the finer ground in a band.

## Where detail levels meet

`"seamless": true` on a `Planet` or a `TerrainVolume` draws its chunks as one surface whatever their
detail. One made new has it on: added in the editor, spawned, placed or set by the agent or with a
`zigame scene` command, unless that says `"seamless": false`. A scene file that does not say has it
off, and so has one a script adds: it is other triangles, and a world made without it keeps the ones
it has. In a scene written by hand, write it.

**It is drawing, and no part of the game.** What is solid is one surface with it and without it
("Collision"), and the state digest leaves it out, so two machines of a match may each have it
their own way. That makes it a player's setting: a script that turns it off or on while the game
plays (`planet:set("Planet", { seamless = false })`) has the ground drawn anew, over as many frames
as when the scene opened, and what the game dug stays dug.

Two levels put the same ground at two heights, a little apart. Without `seamless` each chunk is
drawn with its apron whatever is beside it, so at a border there are two surfaces, each with its
own light, and where the border runs level through a gentle slope they can miss each other and
leave a hole for the eye. With it (`procgen/chunk_join.zig`):

- **One cover.** The chunks drawn are leaves of one octree: together they are the whole land, and
  no two share any of it. A leaf the camera wants takes its place when everything that must
  change with it is built and joined, and what was drawn there stays until then.
- **One line across a face.** On the face between two levels the finer chunk reads what is between
  the coarser one's corners, so both cross it along one line, and the last row of the finer one's
  cells takes up the difference.
- **One quad an edge.** The quad around an edge on a face is the finest chunk's there, between its
  own vertices and the coarser chunk's. So every edge of a triangle is another's too, a vertex has
  one normal wherever it is drawn, and no triangle lies over another.

A chunk is joined again when it changed, or a coarser one that its join reads, or whose the quads
on its sides are. That is on the job pool, and **a frame's time is for both**, building and joining
(`frame_budget_ms`): the view the camera asks for is joined over as many frames as it takes and then
drawn all at once, and until then the one before is, whole. So a camera that travels fast sees new
detail a little later, never a long frame. What is dug is joined there and then.

**What it costs** is work while the camera moves: the joins are about as much as the builds, so it is
about twice what the ground takes without it. A camera that stands still costs nothing. A browser
has one thread for all of it: a game made for the browser whose camera is fast can turn it off, in
its scene or from a script.

The join is over the smallest edges of the octree, as dual contouring's is (Ju, Losasso, Schaefer
and Warren, 2002). `chunk_join_tests.zig` finds no open edge over several levels of a volume and a
planet, on the way there and after digs across a border; `chunk_join_render_tests.zig` draws a land
of dark glass from above and finds one layer at every pixel. `digest()` is of the chunks before they
are joined.

## A volume set into a height map

A height map has one height a place: no cave, no overhang, nothing to dig. `"cuts_terrain": true` on
a `TerrainVolume` over a `Terrain` with a `heightmap` (docs/RENDERING.md → "Height maps") makes the
volume that landscape's ground there. The map is left open in its place, and the volume begins on
the line where the map ends:

```json
{"id": 3, "name": "Hill cave", "components": {
  "Transform": {"position": [120, 34, -60]},
  "TerrainVolume": {"size": [60, 40, 60], "cuts_terrain": true,
                    "material": "assets/textures/rock.material.json", "edits": "assets/hill-cave.edits.json"}}}
```

- **Where.** The square of the map around `size`'s x and z, grown to whole steps of 16 samples (32
  for one more than 512 samples wide, and so on), since only there every detail level of the map has
  an edge (`terrain/opening.zig`). `size`'s y is how far below and above the entity it can be dug and
  filled. The ground is the map's whatever height the entity stands at: the graph's `surface` and
  `max_height` are not read, its `caves` and `biome` are, and a volume with no `graph` is plain rock.
  A cell is a sample's step or a half, a quarter … a sixteenth of it, whichever is nearest to what
  `detail` and `resolution` ask for.
- **On one terrain.** The volume is set into the terrain under its middle and into no other. In a
  landscape of several `Terrain`s side by side a cave belongs to one of them: what reaches over its
  edge onto the next one is not there, and a tunnel ends in a wall at the border. `zigame check`
  names such a volume.
- **One surface.** Until somebody digs, the volume's ground is the map's, sample for sample
  (`procgen/terrain_window.zig`), and it ends on the line between the map's own samples whatever
  detail either is drawn in (`chunk_join.zig`; such a volume is always `seamless`). Past that line
  each goes on a fiftieth of a sample's step under the other, so that rounding opens no gap for an
  eye or a body. What is dug fades out over the last sample before the edge: a hole that reaches it
  has a wall there.
- **As fine as the map around it.** Its cells are no wider than the map's quads are at that distance
  (docs/RENDERING.md → "Height maps"): a sample's step out to 192 samples, twice that as far again,
  and so on. So a cliff keeps its edge from afar, and the mouth of a cave its shape. `lod_distance`
  says how near the cells finer than a sample begin. A square as wide as a landscape would be
  thousands of chunks that way, so this may take up half of the 4,096 a volume draws, and the ground
  right before the camera has the rest.
- **Solid the same way.** The map's height field has no ground in the opening, and the volume's
  finest chunks stand there under whatever moves ("Collision"). A body crosses the line without a
  bump (docs/PHYSICS.md → "Streamed terrain chunks"), and a ray on the line meets one of the two.
- **It looks like the land around it.** Ground nobody touched wears what the terrain wears, the same
  pictures in the same places. What was dug or carved is rock: the volume's `material`, or its
  biome's, a picture repeating every four metres along each axis. The turf ends a hand's breadth
  down the side of a hole, and the edge itself is lit from the map's slope and from the shape of what
  was dug, so that light and shade part along a line and not in steps from cell to cell. What
  `TerrainScatter` grew where the ground is gone or buried is gone too, and the rest stands where it
  stood.
- **How high it is there.** `zigame.terrain.height` and `normal`, and the ground a crowd walks on,
  are the topmost ground there is: the bottom of a pit, the top of a heap, the hill over a tunnel
  (`procgen/window_ground.zig`). It is worked out from the edits over that place alone
  (`edit_squares.zig`), so a cave of thousands costs no more to ask about than a pit. In the tunnel
  `zigame.planet.ground(x, y, z)` is the floor under a point. Beside its square the volume answers for
  nothing: `ground`, `normal`, `biome` and `up` there are `nil`, or another world's.

**What can't be set in stands as a volume of its own**, and the log and `zigame check` say why: no
terrain with a height map under its middle, turned otherwise than the terrain, scaled, a terrain
stretched more one way than the other, a map smaller than an opening (17 samples a side), another
volume in the same square (the lower entity has it), or 64 volumes in that terrain already.
`planet_stats` answers the `terrain` a volume is set into.

Put it in the scene: one that comes, moves or goes while the game plays has the whole map's collision
shape made again (docs/PHYSICS.md → "Height maps"), and the game stands still until it is. The log
says so once a game, with the time it took. Digging it does not. From where the map's quads are wider
than 16 samples, some 1.5 km off at a metre a sample, the opening is cut in whole quads and the two
overlap by part of one.

## Streaming

`ChunkWorld.update(camera)` (local space) walks the octree from the root: a node outside the
shell is dropped; a node the camera is within `lod_distance` chunk sizes of splits, one set into a
height map as far out as the map is drawn finer than it (`ChunkWorld.splitReach`); the rest
are the leaves this frame **wants** (sorted by key). Leaves not built are queued nearest first
and built within `frame_budget_ms` (6 ms in the Session; at least one a frame), so a walk from
orbit to the ground never stalls a frame on a whole shell of chunks. While a wanted leaf is not
built, the nearest built ancestor — or the built descendants it replaces — stands in, so a
split or a merge never opens a hole; what is neither wanted nor standing in is evicted. (A
`seamless` world draws one whole cover: "Where detail levels meet".)

Where the streaming runs: `Session.pump` (every host, every play state). **While playing** it
streams around the scene's active `Camera` — what the game shows — and stopped or paused
around the host's **focus**, the editor's fly camera each frame (`Session.setProcgenFocus`),
where the person is looking (`procgen_ops.streamingFocus`; the Seedworld live drive found the
editor playing on its fly camera while the game camera looked at ground left at the coarsest
level). While playing, the tick also builds the chunks within two chunk sizes of the
**active camera** on the frame they are wanted (`ChunkWorld.updateNear`) — never the host's
focus. A camera that stands still walks no octree. A screenshot, the CLI and a test build
everything wanted first (`Session.flushProcgen`, `ChunkWorld.flush`). All of this is the picture:
what is solid asks no camera ("Collision").

**Under hands and feet.** What is solid is the finest rock there is, a coarser chunk's picture of it
is centimetres away, and the camera that follows a climber is metres away. So where a limb of a
`LimbIk` (docs/RENDERING.md → "Limb IK") holds on, or is sent, that finest rock is what is drawn,
half a metre around it (times the character's scale), however far the camera is, and joined to the
coarser land around that as levels are anywhere (`ops/held_ground_ops.zig`,
`ChunkWorld.keepFine`). The holds are read off the components twice a tick: before the step, and
again when the scripts have said where the limbs go, so the rock under a hand sent far is drawn on
that tick as the hand finds it. Of more than 64 holds the 64 nearest to the camera count; stopped,
nobody holds on. A climb wants a `seamless` world: without it the coarser chunks' aprons are drawn
over the fine rock at its edges.

**Threads.** Chunks are built on the job pool (`util/jobs.zig`, docs/SCALE.md → "The job
system"), one partition a chunk: the Session makes one pool with its first planet or volume
(`procgen.threads`, the machine's threads up to eight) and every world borrows it
(`ChunkWorld.Options.pool`). A worker writes its own chunk's result; the caller stores them in
the order it asked for them, so 1, 3 and 8 threads give the same chunks byte for byte
(`chunk_world_tests.zig`, `voxel_ground_ops_tests.zig`). Several threads allocate at once: they
use `Session.host_allocator`, never the Session's own, which counts for one thread. The budget
is a deadline every thread looks at before it begins a chunk, and `update` always builds one.
What a column of samples shares — a volume's ground height is the same all the way up — is
computed once a column (`field.densityOver`), the same bits as asking point by point.

## Editing

An edit is an SDF operation over the base density, in the entity's local space:

| `op` | Density |
|---|---|
| `dig` | `max(d, −shape)` — the inside of the shape is air. |
| `fill` | `min(d, shape)` — the inside is rock. |
| `smooth` | The density pulled towards the mean of its six neighbours one cell away, fading out towards the shape's edge. |

with `shape` a `sphere` (`radius`) or a `box` (`half_extents`). The **edit log** is the
ordered list of them (`procgen/edits.zig`), and the JSON form round-trips byte for byte:

```json
{"version": 1, "edits": [
  {"op": "dig", "shape": "sphere", "at": [0, 62.4, 0], "radius": 2},
  {"op": "fill", "shape": "box", "at": [4, 62, 0], "half_extents": [1, 1, 1]}
]}
```

An edit rebuilds exactly the built chunks its shape can reach (the shape grown by three cells
of that chunk's level, against the chunk's box grown by its apron) — the same rule a fresh
build filters the log with, so a remesh and a fresh generation agree, and a fresh world
replaying the log lands on the same digest.

**Stopped**, `edit_planet` is a project edit: the log is written to the component's `edits`
file — named `assets/<entity name as a slug>.edits.json` on the first edit, with a number when
there is one of that name, and written into the component — the scene is saved, and the caller's
checkpoint carries both (the chat's `/edit_planet` makes one `edit:` checkpoint; the agent's
turn checkpoints). A file is one world's: a copy of a dug volume, or another instance of its
prefab, names the same one, and whichever is dug next gets its own, with all it had been dug
before. An edit that could not be saved answers `"saved": false` and the `problem`, and
`zigame planet` exits 1. **Playing**, the edit is the running game's: nothing is written and Stop
reloads the file. A log that changes on disk (another process, git) is replayed unless it already
holds what the file says.

**From a script** (docs/SCRIPTING.md → "Procedural worlds"): `zigame.planet.dig(x, y, z, r)`,
`fill`, `smooth` (a sphere at a world point, in whichever world holds it; answers how many of
the finest chunks it reaches, 0 when no world is there: not how many are drawn anew, which is up
to the machine's speed and to where its camera is) and `zigame.planet.density(x, y, z)` (negative in
rock, nil where no world is). Live only, like every script's change. Part 2 adds the reads
`zigame.planet.ground(x, y, z)` (the surface along the world's up there, edits included),
`zigame.planet.up(x, y, z)`, and `structures()` / `nearest_structure` ("Structures by rule").

## Determinism

**Seed + graph + edits is the world.** A chunk's mesh is a pure function of (spec, graph,
chunk key, the edits that reach it); the scheduler only decides WHEN a chunk is built.
⚠ Never put anything timing-dependent into a chunk (a frame count, the budget, the order
builds finished in): the digest, the browser check and every peer rely on it. `ChunkWorld.digest()` hashes the wanted
leaves' meshes (every vertex byte, biome, index and part) in key order, so after a `flush` it is
one number for one camera anywhere. `planet_stats` answers it, which is how the agent — and
part 2's browser check — compares two runs. A recording of 1.0 over a planet or a volume does not
play back; one made since does.

Measured by the gate (`src/procgen/gate27a_tests.zig`, a 60 m planet, 12-cell chunks, three
levels, the default graph, ReleaseFast on a test machine): two runs and thread counts
1 and 4 give one digest; a 2 m dig remeshes **8 chunks in 9.9 ms**; the edit log replayed in a
fresh world gives the same digest as the world it was made in; orbit (5 radii) to the surface
over 120 frames streams with a **worst update of 9.7 ms** (33 ms is the line) and ends on the
chunks a fresh world at that camera builds. Debug prints 268 ms and 37 ms for the same two,
and asserts neither.

## Collision

With `collision` on, the ground is solid in the 3D physics world, and **what carries a body never
depends on a camera**. Under every character and every dynamic body it is the finest there is,
wherever a camera is, goes or cuts to, and with none at all. What is drawn gets coarser with the
distance and what is solid does not, so far away the two differ a little, as they do on a height map.

**It stands only under what moves** (`ops/voxel_ground_ops.zig`). Before a step, the finest chunks
that something awake may come to in it stand up, one **static mesh body** each (a Jolt `MeshShape` at
the entity's world position and rotation): what a character's step can touch, and around a body all
that its speed and its spin take it to and a car's wheels reach, with a hand's breadth to spare. A fast
body has up to a metre to spare, for where it bounces and for what it knocks away, and what is tied to
one by a joint has as much. A kinematic one that is fast has its ground stand for the same reason. A
chunk nothing came near for 120 steps goes again, unless something sleeps on it and there is room. What
sleeps costs nothing.

- **One surface.** A solid chunk is made from the seed, the graph and the edits alone and joined to
  others as fine (`chunk_join.solidOf`), in a world that is not `seamless` too. So there is no border
  between two levels for a ball to fall or a ray to slip through.
- **Few triangles where it is flat** (`procgen/chunk_thin.zig`). The cells of a cave are 6 cm wide, so a
  level metre of its floor is five hundred triangles, and somebody on it would be held against two
  hundred of them in every step. Where the finest cells are 15 cm or less, what is solid is thinned:
  level ground comes to some seventy triangles a chunk, and rough ground keeps more of its own. A vertex
  of the finest ground is about 4 mm off it at the most, or a sixteenth of a cell where that is less, and
  a chunk still ends where the next one begins, vertex for vertex.
- **One game for everybody.** No camera, frame or clock is asked, and the bodies are made in the order
  of what moves and then of the chunks' keys, because Jolt settles a tie between two contacts by the
  bodies' numbers. Two players who look through different cameras, a server, a replay and a host that
  draws nothing play the same game bit for bit, on any number of threads.
- **Held, never dropped.** At most 2,048 chunks stand at once, of the 4,096 bodies a physics world has
  room for: a hundred people and a hundred crates awake in one cave, where a chunk is a metre wide, fit.
  What moves comes first: once there is no other room, what sleeps gives its ground up, the longest
  unneeded first, and lies as it lay. It has it again in the step after it wakes. So any number of
  things can lie about. What moves to ground that there is no room or no memory for stays where it is
  until there is, and then goes on at the speed it had. Characters come first then, and each
  gets all it needs or nothing: whoever has its ground comes to rest and leaves it to the next. What is
  at rest and only awake because it touches something that is not is served last, and lies as it lay. A
  body with more than 32,768 chunks around it stays where it is for good. The log says either once. And
  nothing is pressed or struck into the ground: not a crate that somebody steps on, on a steep slope,
  not one that is hit in its sleep, and not somebody whose floor is blown away.
- **A question makes nothing.** A ray, a cast or an overlap is put to the shapes of the chunks on its
  way, the nearest first, whether they stand or not, and gets the answer a body there would give
  (docs/PHYSICS.md → "Streamed terrain chunks"). It goes down the octree and past the air, so a long
  one costs little more than a short one. So a shot at a hill a kilometre off meets its finest
  ground on the first tick, and whoever asks, a script, a click in the editor or a sound, leaves the
  game as it was. A hit names the planet's entity. An overlap goes through the 1,024 chunks nearest to
  its middle that may hold ground: where they are a metre wide and the land is hilly that is some six
  metres every way. The air inside of what was dug is none of them.
- **Dug ground** is there for the next question and the next step, and what sleeps on it wakes. A chunk
  that comes out with the same triangles keeps its body.
- A moved entity takes its ground along. A moved origin, a Stop and a loaded save empty the physics
  world; the shapes are kept, and stand again without being made again.
- **Behind a screen that pauses the world** nothing moves either, and every question is answered from
  the first tick on, a title shown on start included: its script (`runs_while_paused`) can keep a
  camera above the hills. The same goes for a `Terrain`, of noise or of a height map.
- **While stopped** nothing moves and every question is answered. Only the chunk below the camera
  stands, and the first tick of Play begins with a physics world that never saw it.

The shapes are made on the job pool within the step or the question that needs them, and take about as
long as their chunks take to mesh. Somebody who walks needs a few now and then; a hundred things let
go all over a land at once need all their ground on one tick.

Standard `Terrain` heightfields are likewise mirrored into the 3D physics
world as static mesh colliders (rebuilt whenever noise parameters or transforms change; one with a
`heightmap` as height fields, docs/PHYSICS.md → "Height maps"), and
scripts can query them via `zigame.terrain.height(x, z [, entity])` and `zigame.terrain.normal(x, z [, entity])`.
Scripts can also carve/fill axis-aligned boxes (`zigame.planet.dig_box` / `fill_box`), query biome
indices (`zigame.planet.biome`), and query density-gradient normals (`zigame.planet.normal`); live
edit logs on `Persist` planets and volumes are preserved across `save_game` / `load_game`. Stop
and every scene load make the physics world new; the bodies are added again on the next frame.
The 2D engine has no mesh bodies: one warning, no collision (docs/PHYSICS.md → "Streamed terrain chunks").

## Drawing

The renderer draws each instance's visible chunks through the ordinary forward pipeline — one
draw per part with the biome's material (or the component's `material`), the entity's world
matrix, shadows as the component says — uploading a chunk's parts when their version changes
and dropping buffers for chunks no longer visible (docs/RENDERING.md → "Terrain and water"
names the pattern). What it draws is `WorldRenderer.chunk_source`, which each host (the
editor's preview, `zigame run`, the browser game, the headless renderer) points at the
Session's registry; null draws none, so a host that never heard of planets renders as before.
A headless renderer also sets `chunk_stream_on_render`, so a screenshot streams and builds
everything its own camera wants before drawing; the editor streams per frame and leaves it
off. The **`chunks` debug-draw layer** (the ninth in the menu's order, before `hitboxes`,
`motors`, `ropes` and `flow_field`) draws every visible chunk's box coloured
by level (white at the finest, blue at the coarsest) and every pending one dashed
(`zigame screenshot --debug chunks`).

## The doors

| Capability | Op | MCP tool | CLI | Chat |
|---|---|---|---|---|
| What a world has streamed | `planetStats` | `planet_stats` | `zigame planet <dir> stats [--json]` | `/planet_stats [--entity N]` |
| Generate a region again | `regenerateRegion` | `regenerate_region` | `zigame planet <dir> regenerate <id> [--at x,y,z] [--radius R]` | `/regenerate_region <entity> [--at x,y,z] [--radius R]` |
| One dig, fill or smooth | `editPlanet` | `edit_planet` | `zigame planet <dir> dig\|fill\|smooth <id> --at x,y,z [--radius R]` | `/edit_planet <entity> <dig\|fill\|smooth> --at x,y,z [--radius R]` |

The CLI builds everything the scene's camera wants before it reads or edits (a CLI process has
no camera moving through the scene). `regenerate_region` answers `dropped`, `rebuilt` and `ms`;
`edit_planet` the chunks remeshed, the ms, the log's length, whether it was saved and where.
The components themselves are edited like any other: `set_component` on `Planet` with a new
`seed`, `graph` or `radius` rebuilds the world on the next frame; a graph file changed on disk
does too (the watcher reports `assets/`).

⚠ When a script changes them while the game plays, the picture and the ground's collision are the
new world's as well, with whatever stands on it left where it was. In a game from 1.0.0 what is right
before the camera then keeps the look and the collision of the world before, as it did, until the
camera has left it (but not a chunk that was empty before, or that somebody dug, and not in a
rollback match, whose machines look at different places), as long as you don't turn
`ground_made_anew` on (docs/PROJECT_FORMAT.md → "Behaviour").

## The floating origin

A planet breaks 32-bit floats. At 6,000 km from zero one `f32` step is half a metre: a camera
there jitters by that much as it moves, and a walker cannot take a 1 cm step at all
(`6 000 000 + 0.01` is `6 000 000`). A **`FloatingOrigin`** component (one per scene; the lowest
id wins) keeps the playing world near zero instead:

| Field | Default | What it is |
|---|---|---|
| `enabled` | true | Off keeps the origin where it is. |
| `focus` | none | The entity the world is kept centred on; none is the active camera. |
| `threshold` | 1024 | Metres from zero, on any axis, the focus may reach before the origin moves. |
| `cell` | 512 | The origin moves in whole cells of this many metres (a power of two keeps a whole number of metres exact across a shift and back). |
| `origin_x/y/z` | 0 | Where the origin is, in cells: a world position is `origin × cell + Transform.position`, in `f64` (`floating_origin.worldOf`). |
| `shifts` | 0 | How many times it has moved. |

Every tick while playing, after every system has moved things (`Session.tickSystems`, after
the particles), `floating_origin.recentre` looks at the focus; past the threshold the origin
moves by the whole cells nearest the focus, and **every root entity's `Transform` and every
world-space particle shifts back** by the same amount, each coordinate re-expressed in `f64`
and rounded once. Children ride their parents; a planet's chunks and edits live in its local
space, so its entity moving back moves its whole world and rebuilds nothing. The physics
bodies follow (`procgen_ops.recentreOrigin`): a dynamic body's position is the engine's own,
so the physics world is made again from the shifted `Transform`s — every dynamic body keeps
its speed and its spin — and the ground stands again under whatever moves, where the planet now is.
Garments, a cue's effects and the sounds that are playing follow too, and bounced light goes along
with all it knows (docs/RENDERING.md → "How the probes learn"): nobody sees or hears a shift.

**The digest and the network.** The origin is integers in a component, so it is part of the
state digest, restored by Stop and saved in a replay. It is not hidden from the digest; it is
**deterministic across peers**: the shift is decided from the simulation's own entities (the
focus is an entity the simulation moves) at one fixed point of the tick, so every machine
re-centres on the same tick by the same cells, and `floating_origin_tests.zig` walks two
worlds the same way to the same origin and the same bits. What it cannot do is follow two
players at once: a networked game keeps ONE origin, the focus's, and a player 6,000 km from
it is imprecise — per-player origins are the server-authoritative model's. In **state sync** the
machines do not run the same simulation, so each would move its own: turn `enabled` off there.

**Measured** (the gate, `floating_origin.jitterProbe`): a planet and a camera 6,000 km out,
the camera walking 200 steps of 1 mm, each vertex put through the renderer's own `f32` path
(the entity's world matrix, `lookAtRh`): at worst **0.11 mm** from where it truly is with the
floating origin, **250 mm** without (the camera cannot move at all in `f32`, and everything
it sees lags by the steps it lost, on top of half-metre rounding). Three kilometres out and back re-centres to the same cells and the
planet's `Transform` bit for bit.

What is laid out in the world and not on a mesh goes on where it was: a `Material`'s maps with
`mapping: world` and the patches of a `SurfaceWear` start from the first origin, however far off that
is (docs/RENDERING.md → "Close and far", "Wear"), and keep a 32-bit float's millimetres there.

Not shifted: the editor's fly camera (watch a far world through the game camera while
playing), and nothing while stopped — the editor shows the scene as authored.

⚠ So a world position kept across frames — in a script's state or a system's — is stale after
a shift unless it is read with the origin (`origin_x/y/z × cell` + the position, as
`floating_origin.worldOf` does). Keep positions relative to an entity, or read the origin.
A film's file is read with it (`floating_origin.driftOf`; docs/STORY.md → "Places"): its
camera, its keys and its actors are where the scene's own numbers are now.

**A scene loaded on top** while the game plays (`load_scene` with `additive`, a `swap`) stands
where its file says, as if it had been there from the start: its root entities come in moved by as
much as the origin has moved, and a `FloatingOrigin` of its own goes on from where the world's is.

**A save** says what its positions are counted from (`origin` in the file), and a load into a
running game moves the origin there before anything comes back: what was saved stands where it
stood, on the same bits. A save from before 1.1.0 doesn't say, and its positions come back as they
are.

⚠ A game from 1.0.0 goes on as it did until you turn these on (docs/PROJECT_FORMAT.md →
"Behaviour"). Without `scenes_follow_origin` a scene comes in at the numbers its file has, as far
from where it belongs as the origin has moved, and the game moves its root entities back by
`origin_x/y/z × cell` itself. Without `saves_follow_origin` what was saved comes back as far off as
the origin has moved between the save and the load, and the game keeps `origin_x/y/z` in variables
and moves it by the difference. Take that code out of the game when you turn them on. Without
`spin_follows_origin` a body stops spinning each time the origin moves, and keeps only its speed.

**The sky** keeps its height over flat land when the origin goes up or down with a camera that
flies. In a game from 1.0.0 an atmosphere without a `Planet` starts at y = 0 wherever the origin
is, until you turn `sky_follows_origin` on.

## Structures by rule

A **tile set** (`assets/<name>.wfc.json`, named by `Planet.structures` or
`TerrainVolume.structures`) is solved by **wave-function collapse** (`procgen/wfc.zig`) into
ruins the seed stands on the surface (`procgen/structures.zig`):

```json
{"version": 1, "size": [7, 7], "tile_size": 2.5, "border": "open",
 "placement": {"count": 8, "biomes": [0, 1], "slope_max": 0.3, "seed_offset": 404},
 "tiles": [
   {"name": "grass", "weight": 6, "sockets": ["open", "open", "open", "open"]},
   {"name": "wall", "weight": 3, "rotations": true, "sockets": ["open", "wall", "open", "wall"],
    "pieces": [{"mesh": "cube", "material": "#8a8174", "offset": [0, 1, 0], "scale": [2.5, 2.4, 0.6]}]}
 ]}
```

- **Tiles**: a `weight`, four `sockets` (north, east, south, west — two tiles meet only where
  their sockets match), `rotations` (its distinct quarter turns become variants of their own,
  sharing its weight), and up to six `pieces`: a primitive (`cube`, `sphere`, `plane`,
  `cylinder`, `cone`, `torus`) with a `material`, an `offset` and `scale` in the tile's frame
  (x east, y up, z south) and `turns` (quarter turns). `border` is the socket every edge of
  the grid must show; `size` the grid (up to 24 × 24); `tile_size` metres a side.
- **The solver** is integers only — 64-bit sets of the variants a cell may still be, integer
  weights, a SplitMix64 stream from the seed — so the same file and seed fill the same grid on
  every target. The undecided cell with the fewest options is collapsed by weight (a tie broken
  by the stream), and arc consistency narrows its neighbours. **A contradiction is reported,
  never a hang**: every attempt collapses one cell per step and propagation only removes
  options, so an attempt ends; a cell left with nothing restarts on the next stretch of the
  stream, and after twelve attempts the solve answers `error.Contradiction` with the cell.
- **Placement** (`placement`): candidate sites drawn from the world's seed plus `seed_offset`
  — uniform directions on a planet by rejection from the cube (no trigonometry, no libm),
  uniform points on a volume's ground — kept when the biome is one `biomes` names, the ground
  across the footprint rises no more than `slope_max` per metre, and the site is clear of the
  others; up to `count` of them, from at most 24 draws each. Each site solves its own grid and
  lays it on the ground: rows and columns along the site's tangents, each tile on the unedited
  surface below its centre with its own up (a ruin follows the curve of a small planet), its
  pieces in its frame, turned with it. A site whose grid contradicts is counted
  (`contradictions`) and left empty.
- **Drawn** by the renderer's chunk pass as instances of the primitives, batched with their
  equals; **counted** by `planet_stats` (`structures`, `structure_pieces`); **found** by
  scripts through `zigame.planet.structures()` and `nearest_structure` (docs/SCRIPTING.md →
  "Procedural worlds"). Structures stand on the seed's surface: a dig beside one does not move
  it, and they have no collision yet (physics-free, like Seedworld).
- **`check`** reads the file against the component: a typo, a side missing, a mesh it cannot
  draw, a border no tile shows, nothing to place — each an error against the tile set's path
  with the tile's name; a trial solve that contradicts on every attempt is an error with its
  cell; a tile no neighbour fits on some side is a warning (it can only stand at the edge).

## Scattering

The graph's **`scatter`** rules grow foliage and rocks as instances of a primitive on the
chunks' surface, by biome and slope:

```json
"scatter": [
  {"name": "pine", "mesh": "cone", "material": "#2d5a27", "biomes": [0], "density": 0.018,
   "slope_max": 0.18, "scale": [1.6, 4.5, 1.6], "scale_jitter": 0.35, "sink": 0.3, "seed_offset": 3001},
  {"name": "rock", "mesh": "sphere", "material": "#7d8287", "biomes": [1, 2, 3], "density": 0.01,
   "slope_max": 0.6, "scale": [1.7, 0.9, 1.3], "max_level": 1}
]
```

| Rule key | Default | What it is |
|---|---|---|
| `mesh`, `material` | — | The primitive and what it is drawn with (any `MeshRenderer.material` name). |
| `biomes` | every biome | The biome ids it grows on. |
| `density` | 0.01 | Instances per square metre of surface (0 … 4). |
| `slope_max` | 0.5 | The steepest ground: one minus the surface normal against the world's up. |
| `scale`, `scale_jitter` | 1, 0.25 | Its size (a number or `[x, y, z]`) and how much each varies either way. |
| `sink` | 0 | Metres it sits into the ground, so a trunk does not float on a slope. |
| `seed_offset` | 0 | Another stream for another rule. |
| `max_level` | 0 | The coarsest chunk level it grows on: 0 only near the camera, 1 a ring further out. |

Per chunk and rule (`procgen/scatter.zig`), every triangle of the chunk's mesh expects
`density × area` instances — the whole part always, the fraction by a draw — each at a drawn
point of the triangle, upright along the world's up there (a planet's radius), turned by a
drawn heading (a rejection-sampled unit vector, no trigonometry). The draws are SplitMix64
from the world's seed, the rule and the triangle's **place** (its centroid's bits, never its
index), and a chunk's mesh is itself a pure function, so a chunk's scatter is too: the same on
every thread count and every target, in the chunk's digest (only when a chunk has any, so a
graph with no rules digests exactly as part 1 did). **A dig regrows only what grew where it
reached**: what stood in the crater is gone, and every tree beyond it stays where it stood,
because a triangle the dig did not reach keeps its corners bit for bit (the Seedworld live
drive caught index-keyed draws re-rolling a whole chunk's pines after one dig). The mesher emits a quad only in its own cells, so nothing is
scattered twice along a seam. Drawn through the renderer's batched instances; counted by
`planet_stats` (`scatter_instances`, over the visible chunks); a rule's typo, unknown mesh or
out-of-range number is a `check` error naming the rule, like a node's.

## Edits over the network

The world is its seed plus an ordered edit log, so a networked world only has to agree on the
LOG (`procgen/edit_sync.zig`, over the net session layer, docs/NETWORKING.md):

- **A client's dig is a request** to the host on the reliable channel; nothing changes on the
  client yet, so its script is answered 0, and the hole comes a round trip later.
- **The host orders it**: checks it with `edit_planet`'s rule, appends it (its position is the
  sequence number), applies it, and sends `(sequence, edit)` to every joined peer — the one who
  asked included. A peer whose reliable window (64) is full, or that is still catching up, gets
  it from the log instead (the late joiner's path below), so a burst leaves no one a gap.
- **Everyone applies in order**: sequence `n` when the log holds exactly `n` edits; an early
  one is held for its gap, a repeat dropped. An edit that is not the one a client has in its place
  is of a log that began anew: it and all after it go. The chunk digests agree because the logs do.
- **Each world of a scene has its own log**, and every message names its world: the number its
  entity has on the host, and the ground's shape (what it is made from; how finely a machine
  builds and shows it, `resolution`, `detail`, `lod_distance` and `seamless`, is not part of that).
  So worlds may go, come and be made again while the match runs, and nothing meant for one that is
  gone lands in the next with its number. Ground that each side makes for itself, as a player's
  script does, may have another number on each: the only one of its shape on both sides is the same
  one. Ground that the host does not have is not dug. ⚠ Where it stands is not part of its shape: when
  scripts make several plots alike, give each a `seed` of its own, or make them on the host with
  `Replicated`. Otherwise a hole dug in one can appear in another.
- **A log begins anew** when its world comes while the match runs (a new one, or one that was too
  far from the player for a while), when the level is started again, and when a save is loaded. On a
  client that world asks the host for its whole log once; on the host it goes to everyone. A client
  keeps its own holes only as far as they are the host's.
- **A late joiner gets the seed + the log**: on `peer_joined` the host sends the log in pieces of
  32 edits as fast as the channel's window allows, but for a quarter of it, which is left to
  everything else (that somebody joined, that a thing is gone).

One pump reads the session and flushes what handling it sent at once, so an edit crosses a hop
in the wire's latency and no frame more. **Measured** by the gate on the simulated wire at
100 ms: a client's dig reaches the other client in **200 ms** (two trips through the host);
every peer's chunk digest agrees; a late joiner catches up to a six-edit log and lands on the
host's digest. Everything on the wire is checked before it is believed (lengths exactly,
numbers finite, sizes in range).

**In a live match** (`zigame net host/join`) the whole simulation is exchanged as inputs
(lockstep or rollback), so a script's `zigame.planet.dig` happens on every peer on the same
tick: no edit message at all. Rollback takes a dig back with the frame it happened on — every
save holds each world and how long its edit log was, and a restore forgets the edits since,
rebuilding the chunks they reached (`procgen_ops.editMarks` / `rewindEdits`, in
`net/state_snapshot.zig`). A world that the guess destroyed, gave another seed or left for another
level is back as it was, with every dig from before.
A save also has which chunks stand, and which digs nothing that sleeps was told of yet
(`procgen_ops.groundMarks` / `rewindGround`): which sleeping thing gives its ground up to what moves
is the same on every machine.
`edit_sync.zig` is the path for what the input model cannot carry: a person's or the agent's
edit on one machine, a late joiner, and the server-authoritative model.

## The browser digest

`src/procgen/golden_tests.zig` builds Seedworld's planet — its spec, its graph and its ruins,
embedded from the example — at a fixed camera over the north pole and hashes it
(`ChunkWorld.worldDigest`: the wanted chunks' meshes and scatter, then the structures) to
**one pinned number**. `zig build test` holds the native build to it and `zig build web-test`
compiles the same file for wasm32-wasi and runs it under Node (build.zig → `web_test_filters`),
so "the same seed makes the same planet natively and in the browser" is a test, not a hope.
The example's gate checks its scene still names that spec. ⚠ Change the graph, the ruins or
anything a chunk hashes (the mesher, scatter, the structures) and the number changes: re-pin
it from the failure's printout, run `zig build web-test` too, and say why in the commit.

## Seedworld

`zigame new <dir> --example seedworld` (the welcome sheet's Examples card): a 240 m planet
from seed 2718 with continents, ridged mountains, caves and five biomes
(`assets/seedworld.gen.json`), drawn as one surface from orbit to the ground (`seamless`),
pines, shrubs and rocks scattered by biome and slope, eight
ruins solved from `assets/ruins.wfc.json`, an atmosphere sky with a six-minute day, a
`FloatingOrigin`, and an explorer (`scripts/explorer.lua`) that holds in orbit for two seconds,
then drops beside the northernmost ruin (the top of the world, where the scene's 7 o'clock sun
is) — no loading screen: the chunks stream as it falls — then walks the round world (W
and S walk, A and D turn; up is away from the centre wherever it stands, found with
`zigame.planet.ground` and `up`), digs with E, and finds a ruin by walking into it. The HUD
(`ui/hud.json`) binds the altitude, the digs, the ruins found and the clock. Physics-free on
purpose (no `RigidBody` anywhere, the planet's `collision` off), so `zigame net host/join`
plays it in lockstep or rollback and `net_simulate` holds it in sync; its six play tests
(`tests/play.lua`) land, walk, find a ruin, dig, watch the day pass and check the origin moved.

**The gate** (`src/procgen/gate27_tests.zig`, written before the live drive) opens a fresh copy
and plays its landing, 600 frames of `pump` + one fixed tick, headless, and asserts that none takes
33 ms in a release build. Measured with `seamless` off, in ReleaseFast on a test machine: the worst
frame **7.47 ms** and the mean 1.33 ms (Debug prints about 21 ms and asserts nothing), with two
re-centres on the way down, 808 visible chunks (311 at the finest), 326 scatter instances and 8
ruins of 296 pieces at the end.

## What is left

Chunk-relative vertices for planets past 100 km (today a chunk's vertices
are in the planet's local space: static to a few millimetres at 100 km, never jittering, since
the floating origin keeps what moves near zero); structures as prefabs or glTF pieces, and
their collision; scatter that keeps clear of a ruin's footprint (today a pine may grow
through its paving); the editor framing a planet on open (its fly camera starts at the
origin, inside any planet bigger than a few metres — Play from here, Ctrl+F5, shows the
game's camera) and moving its fly camera with the floating origin; scatter as GPU instances
with its own LOD; volumetric clouds and weather;
per-player origins and snapshot interpolation (the server-authoritative model); the graph
editor beyond the inspector's text field; erosion with analytic derivatives; chunk memory in
the perf overlay's budget; splatting by slope inside a part instead of one material per biome.
