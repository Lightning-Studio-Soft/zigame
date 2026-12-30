# Cloth simulation

**Real-time XPBD cloth simulation** (`src/cloth/`, pure Zig core tier, deterministic and `wasm32-wasi` clean) for any clothing or fabric — tights, leggings, pants, skirts, dresses, sleeves, capes, flags, curtains, and arbitrary glTF/GLB garments — engineered to hold **60+ FPS** with **zero mesh interpenetration** against moving bodies, self-folds, and layered outfits.

## How it works

The solver runs **substepped Extended Position Based Dynamics (XPBD)** (default 8 substeps per frame = 480 Hz at 60 FPS) inside `Session.cloths` (`src/cloth/system.zig`), ticking right after `animation` so every skinned skeleton, `BoneAttachment`, script edit, and rigid body is at the current frame's final pose.

Zero interpenetration is enforced by five cooperating passes:

1. **Swept substep interpolation**: every collider (`ClothCollider`, `CharacterBody`, static `Collider`, and `Cloth.body` triangle mesh) interpolates smoothly from its previous frame pose to its current frame pose across every substep (`alpha = (s + 1) / substeps`), eliminating fast-motion tunnelling during kicks, squats, and knee bends.
2. **Anatomical tapered capsules + triangle-mesh BVH with angle-weighted pseudonormals**: `ClothCollider` supports exact $C^1$-smooth tapered capsules (`radius_a → radius_b`) for thighs, calves, hips, and arms, plus direct collision against any static or live-skinned triangle mesh (`MeshCollider`) using UV-seam-welded angle-weighted vertex/edge/face pseudonormals so concave folds (behind a bent knee, hip crease, armpit) always have unambiguous inside/outside sign.
3. **Inelastic Coulomb friction, coherence & Rayleigh edge damping**: colliding vertices receive zero-bounce inelastic contact velocity clamping relative to moving body surface velocity plus static/dynamic Coulomb friction, followed by a structural strain-coherence pass and momentum-conserving internal Rayleigh edge velocity damping so folds curl smoothly without high-frequency sawtooth ringing.
4. **Edge-midpoint & triangle-centroid chordal guard + final hard body projection**: structural edge midpoints and stretched triangle face centroids are lifted out of curved limbs so triangle interiors cannot clip knee/hip caps, followed by a zero-compliance end-of-frame vertex projection pass guaranteeing `max_body_penetration == 0`.
5. **Rest-space-filtered self-collision & bidirectional multi-garment layering**: a deterministic 3D counting-sort spatial hash resolves 2-ring-filtered vertex-vertex, vertex-triangle, and edge-edge self-contacts, and coordinates multi-layer garments (`layer: 0..7`) in substep lockstep with symmetric `outer_vert vs inner_tri` + `inner_vert vs outer_tri` hard layer projection so outer garments stay strictly outside inner garments.

Live window hosts (`zigame run` and the editor preview) interpolate cloth vertices between `prev_render_vertices` and `render_vertices` at `WorldRenderer.presentation.alpha`, keeping cloth locked in sub-frame phase with `smooth_motion` limbs and skeletons at any display refresh rate (60–240 Hz).

## Components

### `Cloth`

Add `Cloth` to any entity to simulate a garment. Live particle positions and render buffers live in `Session.cloths`; `WorldRenderer` uploads deformed vertices in place via `wgpuQueueWriteBuffer` (those of a cloth neither the camera nor a shadow in the picture sees stay where they are; the simulation runs on) and flips shading normals on back faces (`@builtin(front_facing)` in `src/shaders/pbr.wgsl`) when `double_sided = true`.

- **Presets (`preset`)**:
  - `sheet` — flat panel (`width`, `height`, `cols`, `rows`) for banners, curtains, capes, tablecloths.
  - `tube` — tapered cylinder (`top_radius`, `bottom_radius`, `height`) for sleeves and single leggings.
  - `skirt` — flared waist-to-hem garment with subtle drape pleats (`top_radius`, `bottom_radius`, `height`).
  - `pants` — continuous, manifold bifurcated two-leg garment (waistband, pelvis, crotch gusset, tapered thighs/knees/calves/ankles) with uniform limb triangulation and outward CCW winding.
  - `mesh` — arbitrary glTF/GLB garment from `Cloth.mesh` (`assets/garment.glb` or `assets/outfit.glb#Skirt`). Duplicate UV-seam vertices are welded automatically so seams never rip while original UVs stay intact. When the glTF carries `COLOR_0`, red channel `0` pins the vertex, `1..254` tethers it within `max_tether * (R / 255)` of its animated skinned/rest position, and `255` leaves it free. Set `skeleton` to follow a skinned character's `Animator`.
- **Body mesh collision (`body`)**: optional entity with a `MeshRenderer` (primitive or skinned glTF) collided directly via `MeshCollider` BVH.
- **Layering (`layer: 0..7`)**: lower layers sit closer to the skin (`0` tights/base layer, `1` skirt/shirt, `2` coat/cape).

### `ClothCollider`

Add `ClothCollider` to limb, torso, or prop entities (or attach directly to a skinned bone via `target` + `bone`):

- `tapered_capsule` — smooth round-cone capsule from `offset_a` (`radius_a`) to `offset_b` (`radius_b`).
- `capsule`, `sphere`, `box`, `plane` — standard analytical body/environment shapes.
- `mesh` — direct triangle-mesh BVH collision against `target` (or this entity)'s `MeshRenderer`.

## Fabric tuning guide

| Fabric | `density` (kg/m²) | `stretch_compliance` | `shear_compliance` | `bend_compliance` | `shrink` | `friction` |
| --- | --- | --- | --- | --- | --- | --- |
| Silk / chiffon | `0.10` | `2e-6` | `8e-5` | `4e-3` | `1.00` | `0.25` |
| Cotton / pleated skirt | `0.18` | `4e-6` | `4e-5` | `1e-3` | `1.00` | `0.40` |
| Spandex / tights | `0.22` | `1.5e-5` | `5e-5` | `5e-4` | `0.97` | `0.55` |
| Heavy denim / leather | `0.42` | `1e-6` | `1e-5` | `2e-5` | `1.00` | `0.60` |

## What makes it settle

What a cloth does so that it hangs still on a figure that stands, and as before after a turn. A game that keeps to 1.0 has it once `cloth_settles` is on (docs/PROJECT_FORMAT.md → "Behaviour").

- **Every edge pulls in every small step**, the diagonal ones too, in an order that runs neither round the waist nor down the skirt. Diagonals that pulled in every second step only, and row by row, kept a standing skirt moving at 0.7 m/s.
- **A cloth feels a turn of one and a half times around in a second at most, and is carried along with the rest of a faster one.** What counts is the turn of its pins (a waist that bends as it turns counts as the stiff one that fits it best); a cloth with one pin or none feels everything. Its speed turns with it, but the way it goes as a whole only as far as the pins go round: on a figure that turns while it runs straight on, a skirt goes on the way the figure runs. Pins beside the axis of the turn, as those of a cape, swing round it faster than the figure runs, so they don't say which way that is: there the figure counts as one that runs where it faces, and its cape comes along (at 8 m/s and more it can still end up over the shoulder). Felt whole, a fast turn takes the waist of a skirt most of a mesh edge further in one of 8 `substeps`, and nothing hands that on to the hem in time: edges are drawn out to three times their length, and folds go through each other and stay there. So a figure may spin, tumble, or flip half around in a single tick; its skirt flies out and lags behind as in a spin of one and a half turns a second, so in a long, faster one the hem hangs lower than it did in 1.0.
- **Layers rub on each other** with the mean of their `friction`, as each does on a body. Without it a skirt that a turn had set going slid round the petticoat under it and back, at a quarter of a metre a second, for ever.
- **A push between layers stops what comes nearer and gives no speed back**, and a pinned corner takes its share of it. A share of that speed kept two layers swinging for ever, and beside a waist the whole push fell to the corner that moves, which threw it metres away.
- **Layers push only where they face alike**, within 45 degrees, or, for a point that is through the inner one, where that still faces as in its reference pose, within 73. The outer one is kept on one side of the inner one, and where that is folded over it is the wrong side: pushed there, a skirt rolled itself up at the hip and never came down. Which way either mesh faces as a whole makes no difference: where the reference poses face against each other (or, if those lie across each other, most of what touches), all of it counts turned around, and the outside of a cloth that is pinned all around, as at a waist, is the side away from the middle of its pins, also for an outer one with a narrower waist. Two sheets, as a curtain and its lining, have no outside: there the pins of both tell, and where they lie across each other the outer one is kept where the inner one faces. A cape over a second sheet that hangs lower on the back, as a tabard does, needs a hand there: its pins are far above that sheet and say nothing, so it lands inside where the lower sheet faces the body. Turn the lower sheet half around, so that it faces away from the body.

## Layers

Two cloths over each other are kept apart by the mean of their `thickness`, and the one with the higher `layer` ends outside.

- **The mesh is coarse beside the thickness.** On a figure that walks and turns once around in 0.8 s, two skirts hold while the mean of their `thickness` is under four fifths of the shorter edges of the mesh, less 6 mm. The shorter ones are mostly those that run down: that is 14 mm with the 24 `rows` a `Cloth` has from the start, 9 mm with 32, 4 mm with 48, and with 64 no thickness does. `zigame check` names a cloth whose mesh is finer than that, with the thickness, and the `cols` or `rows`, that would do. In a game that keeps to 1.0 it is 11 mm less instead of 6.
- **They stay on through any turn** under that limit: once around in 0.8, 0.5 or 0.25 s, half around in 0.1 s or in one tick, spinning, tumbling, walking and running. **A thread can stay caught**, an edge drawn out to one and a half times its length or two: hardly ever after a turn in place, after one in ten where a cape hangs over a skirt (as often such a cape keeps a patch of itself inside a wide one), and after half of them where a figure that runs in two skirts at 2.5 to 4 m/s turns half around in 0.05 to 0.08 s. In 1.0 a cape or two skirts tore in each of these.
- **No push moves a point faster than 60 m/s** (12.5 cm in one of 8 `substeps`), in every game, so nothing is thrown off a figure. It is the push that is measured, not the point: a figure that races or jumps never meets it.

## Limits

What the cloth does with numbers it cannot simulate (a stranger's glTF or scene, a script):

- **Positions that are not finite.** A glTF garment with a position that is not finite (NaN, infinity, or a node scale that overflows) is refused with `InvalidMesh`; welding works at any distance a float holds. A `Cloth.body` whose world vertices are not finite collides with nothing that frame.
- **A garment that cannot be built** (`InvalidMesh`, `TooManyParticles`, no triangle) falls back to a `sheet`, as a missing asset does, with a warning in the log; the other cloths keep ticking.
- **Size.** A glTF garment may weld to at most 65,536 particles and hand the welder at most 524,288 raw vertices or triangles; past either it is refused with `TooManyParticles`. The presets stop near 17,000.
- **Reset.** `reset`, `zigame.cloth.reset` and Stop release every manual `pin` and restore the garment's own pins (its `pin_mode` or `COLOR_0`), including one `unpin` let go of.
- **Saves** hold no cloth: a game that is loaded, or a player who joins late, starts with every garment on its reference pose and calm.
- **Rollback** plays a scene with a `Cloth`: each machine moves its own garment, once a tick, and a script that asks where it is gets nil (docs/NETWORKING.md → "The save"). In lockstep and in a game alone a script reads it as ever.
- **Pause.** A paused cloth that has stepped stays where it is, `cloth_stats` included; only a stopped preview, never stepped, follows its entity.
- **Digest.** The cloth digest covers every cloth, in entity order.
- **Settings.** Every frame steps with settings held to ranges wider than the inspector's: a value that is not finite takes its default; wind, turbulence and gravity stop at 100 m/s; drag at 10. `impulse` holds the speed it gives to `max_speed` (18 m/s); `pin` and `grab` refuse a position farther than 1e9 m. A frame that still leaves a particle not finite puts the garment back on its reference pose at rest.
- **The weather.** Where the scene has a `Weather`, its wind at the cloth's entity is added to `wind`, gusts and all. `weather_wind` is the share of it: 0 for a cape or a curtain indoors.
- **Broadphase.** Each self-collision gather keeps at most 16 pairs per particle and examines at most 256 candidates per particle; a layer gather has the same budget. A cloth scaled to zero or collapsed into one spot stays bounded, and one far from the origin keeps its own hash cells.
- **Floating origin.** A shift moves the cached body mesh colliders with the cloths, and a rollback that takes the shift back moves both back.

## Scripting, CLI, MCP, and debug draw

- **Lua (`zigame.cloth.*`)**: `stats(entity)`, `set_wind(entity, vec [, turbulence])`, `impulse(entity, center, radius, vec)`, `grab(entity, pos, radius, target [, strength])`, `pin(entity, idx, pos)`, `unpin(entity, idx)`, `reset(entity)`, `particle(entity, idx)`. They refuse a vector or number that is not finite ("needs finite numbers"), clamp turbulence to 0..50, answer false or nil for an index past the garment, and the six that change a garment refuse in a read-only line.
- **Console (read-only)**: `cloth.stats(Entity)` and `cloth.particle(Entity, idx)`.
- **CLI / MCP / Chat**: `zigame cloth <dir> stats [--json]`, MCP tool `cloth_stats`, slash command `/cloth_stats`.
- **Debug draw (`cloth` layer)**: `zigame screenshot <dir> --debug cloth` draws garment structural wireframes (violet), pinned anchors (gold), and `ClothCollider` tapered capsules/spheres/boxes (cyan).
