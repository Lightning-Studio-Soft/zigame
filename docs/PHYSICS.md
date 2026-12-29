# zigame — Physics

The simulation layer . Add a `RigidBody` and a
`Collider` to an entity that has a `Transform`, press Play, and it falls, bounces,
slides and reports what it hits. Add a `CharacterBody` instead and it walks,
climbs steps and jumps.

Two engines are built into every binary, and a project picks one:

| | Engine | Chosen by |
| --- | --- | --- |
| **3D** | **Jolt Physics 5.3.1** through the vendored `zphysics` binding (`vendor/zphysics`) | the default, or `"physics": "3d"` |
| **2D** | **Box2D v3.2**, upstream unmodified (pinned by URL) | `"physics": "2d"` in `project.json` — see [The 2D switch](#the-2d-switch) |

Both are compiled from source for whatever target Zig is building, exactly like Lua,
so they need no prebuilt library and the fast `zig build test` covers physics.

- `src/physics/world.zig` — `PhysicsWorld`, the seam: one type over either engine,
  and the `project.json` switch that picks it.
- `src/physics/jolt_world.zig` — `JoltWorld`, the only file that knows Jolt exists.
- `src/physics/box2d_world.zig` — `Box2dWorld`, the only file that knows Box2D exists.
- `src/physics/types.zig` — what both produce: `CollisionEvent`, `RaycastHit`, the
  overlap set.
- `src/components/rigid_body.zig`, `collider.zig`, `character_body.zig`, `joint.zig` —
  the components.
- `src/physics/jolt_joints.zig`, `box2d_joints.zig` — `Joint` in each engine;
  `water.zig` — the `Buoyancy` pools and the 2D submerged-area arithmetic;
  `jolt_vehicles.zig`, `box2d_vehicles.zig` — `Vehicle` in each engine;
  `ragdoll.zig` — a humanoid ragdoll written as ordinary entities with joints;
  `body_fit.zig`, `skeleton_body.zig`, `body_plan.zig`, `body_cache.zig` — [a body from a
  skeleton](#a-body-from-a-skeleton): fitted, read, ready to simulate;
  `jolt_skeletons.zig` + `jolt_part_queries.zig` + `getting_up.zig` + `ragdoll_control.zig` —
  [a character that falls](#a-character-that-falls), the rays that meet its parts, its way
  up, and what a script asks of it; `ragdoll_rocking.zig` + `jolt_rocking.zig`,
  `jolt_loose.zig`, `jolt_standing.zig` — what a push rocks, a limb that hangs, and
  [standing by its own strength](#standing-by-its-own-strength);
  `kit.zig` — [the physics kit](#the-physics-kit) (`state.zig`, `active_ragdoll.zig` +
  `jolt_ragdolls.zig` + `ragdoll_pose.zig`, `destruction.zig`, `ropes.zig`,
  `impact_audio.zig`);
  `jolt_glue.zig` — zigame's own C surface over Jolt (joints, vehicles, buoyancy).
- `vendor/zphysics/PORTING.md` — the ten edits that make Jolt build on our Zig pin,
  and why the binding's 103 layout asserts are disabled.

## Units and conventions

Metres, kilograms, seconds, **Y up** — the same axes as `Transform` and the renderer.
Gravity is `(0, −9.81, 0)` m/s². Rotations are quaternions `(x, y, z, w)`.

**Collider dimensions are not scaled by `Transform.scale`.** A collider is authored at
its true size in metres, so scaling a mesh to make it look right can never silently
change the physics. Scale the collider too if you meant both.

## Components

### `RigidBody`

Makes the entity part of the simulation. Needs a `Collider` and a `Transform` on the
same entity; with any of the three missing, nothing happens.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `motion` | `static` \| `kinematic` \| `dynamic` | `dynamic` | how the body is driven (below) |
| `mass` | float, kg | `1` | ignored for static and kinematic bodies |
| `restitution` | 0…1 | `0.3` | bounciness: 0 keeps no energy, 1 keeps all of it |
| `friction` | 0…1 | `0.5` | 0 is ice, 1 is rubber |
| `linear_damping` | float | `0.05` | air drag on movement, per second |
| `angular_damping` | float | `0.05` | air drag on spin, per second |
| `gravity_scale` | float | `1` | 0 floats, 2 falls twice as hard, negative falls up |
| `lock_rotation` | bool | `false` | the body moves but never tips over (characters, coins) |
| `is_trigger` | bool | `false` | overlap without pushing; collision events still fire |

**Motion types.** `static` never moves and is the cheapest — floors, walls, terrain.
`kinematic` is driven by its `Transform`: whatever you write there (a script, an
animation) moves the body, it pushes dynamic bodies, and nothing pushes it back —
moving platforms, doors. `dynamic` is driven by the solver: gravity, contacts and
impulses decide where it goes, and its `Transform` is *output*.

Two `static` bodies are never tested against each other. Everything else is decided
by the project's own [collision layers](#collision-layers).

**Moving platforms.** A `kinematic` body driven from the ECS — a `Mover` carrying
a lift, a script sliding a door — is *moved* rather than teleported when the step
is small enough to be motion (up to a metre in one frame; 60 m/s is not a lift
someone can stand on), in both engines. That gives the body the velocity that
takes it there, which is what a character standing on it is carried at and what
friction carries a crate riding it with — a teleport has no velocity at all, so
anything on top would be left behind. A bigger jump is still a teleport, so "put
the platform over there" keeps meaning what it says. What a character does on one
is [Moving platforms](#moving-platforms).

### `Collider`

The shape. Centred on the entity's position plus `offset`, rotated by the entity's
rotation.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `shape` | `box` \| `sphere` \| `capsule` \| `plane` \| `mesh` \| `convex` | `box` | which fields below are read |
| `size` | vec3, m | `[0.5, 0.5, 0.5]` | **box only**: half-extents, so the default is a 1 m cube. What stands still or is moved by the game can be as thin as you like, down to 2 mm: a door, a shelf, a sign. Make a box that physics moves about 4 cm thick or more: bodies rest up to 2 cm deep in each other, so a thinner one can sink into the floor out of sight. Small fast things need `ccd` to be stopped by a thin box. (A 3D game of 1.0 keeps thin boxes without a body until `thin_boxes_are_solid` is on, docs/PROJECT_FORMAT.md → "Behaviour") |
| `radius` | float, m | `0.5` | **sphere and capsule** |
| `height` | float, m | `2` | **capsule only**: total height, tip to tip |
| `offset` | vec3, m | `[0, 0, 0]` | shape centre relative to the entity's position |
| `mesh` | string | `""` | **mesh and convex**: the glTF file to take the shape from (`assets/rock.glb`, or `assets/level.glb#Floor`). Empty takes this entity's own model, its `MeshRenderer.mesh` (a primitive or no renderer leaves a box of `size`, with a warning and a `check` warning) |
| `layer` | string | `""` (= `default`) | which [collision layer](#collision-layers) it is on |
| `enabled` | bool | `true` | off takes the body out of the simulation entirely — an open door, a platform that is not there yet |
| `scaled` | bool | `false` | multiply the shape by `Transform.scale` (see below) |
| `one_way` | bool | `false` | solid from one side only: a [one-way platform](#one-way-platforms) |
| `one_way_normal` | vec3 | `[0, 1, 0]` | which side that is, in the entity's own space |

**`mesh` and `convex`.** A `mesh` collider is every triangle of the file,
exactly as modelled — terrain and architecture, **on a body physics does not move**
(static, or a kinematic platform). A dynamic one does rest on a box, a plane, a convex
hull and the other simple shapes, but it **falls through another mesh** — an imported
level's floor — because a triangle soup has no inside to push another out of, and it
turns as a 1 m ball of its mass would. The console says so once. A
`convex` collider is the hull around the same points: a shrink-wrapped version a
*dynamic* body can be, which is what a rock or a crate wants. The file is parsed
once per world and shared by every collider naming it, and Jolt's built convex hull
or triangle BVH (`BuiltShapes` in `physics/jolt_world.zig`) is kept across instances,
scaled shapes and scene resets (invalidated when the asset changes on disk), positions
baked into the
file's own world space (so a mesh the artist parented under an offset node still
lines up with what is drawn — through `gltf.placePoint`, the renderer's own row-
vector convention; until 2026-09-24 the bake read the matrix transposed, which
dropped every node's translation). A file that cannot be read is one warning and
the collider's `size` as a box: a level with one bad asset is still playable and
still solid. So is a `mesh` — or a `Tilemap.map` — that leaves the project
(`../x.glb`, an absolute path): refused as `PathEscapesProject` and never read
(`asset_path.joinUnder`; before 2026-09-26 the physics joined it to the project
with no check and read the file next to it — docs/ASSETS.md → "External files").

**The model's import sidecar shapes the collider too** (docs/ASSETS.md →
"Import settings"): `scale`, `up_axis` and `merge` go through the same
`gltf.Model.applyImport` the renderer's cache calls, so a model its sidecar made
ten times smaller collides ten times smaller, and `Collider.scaled` then
multiplies by `Transform.scale` on top exactly as it does for any shape. A
sidecar edit reaches the world through `PhysicsWorld.invalidateAsset` (called by
`Session.onAssetChanged`): the geometry is dropped and the next body built from
it — the next Play — uses the new shape; a body already simulating keeps its
shape until Stop rebuilds it. When it cannot tell which shapes the file built (a
path that does not normalize, or no memory for the list) it drops every built
shape rather than keep a stale one (`BuiltShapes.clear`; `review_phys_p9`).

**`scaled`.** Off by default, and on purpose: physics is authored at its true
size so a visual tweak can never silently change it. Turn it on and the shape
follows `Transform.scale` — Jolt wraps it in a `ScaledShape`, Box2D builds the
shape at its scaled size — which is what you want when the two are meant to move
together (a crate you made twice as big really is twice as big).

`plane` is the floor shape: an effectively infinite ground (500 m in x and z) whose
**top face sits exactly at the entity's Y**, so a ground plane at y = 0 gives a floor
at y = 0 with nothing to line up by hand. It ignores `size`, `radius` and `height`,
and belongs on a `static` body.

A capsule's `height` is tip to tip: `height = 2` with `radius = 0.5` is a 1 m
cylinder with two hemispherical caps.

### `CharacterBody`

A player or an NPC is **driven**, not simulated, and that is a different thing from a
`RigidBody`. A dynamic capsule with `lock_rotation` is a serviceable platformer
character right up to the moment something explodes next to it or it meets a
staircase: it is still a body the solver owns. `CharacterBody` is the other kind —
an upright capsule that gravity pulls down and contacts stop, that climbs a kerb,
that pushes crates but is never pushed, and that knows whether it is standing on
something.

It replaces `RigidBody` + `Collider`: put it on an entity that has a `Transform` and
nothing else is needed. If an entity carries both, the character wins and the
`RigidBody` is ignored.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `radius` | float, m | `0.4` | how wide the capsule is |
| `height` | float, m | `1.8` | total capsule height, tip to tip |
| `max_slope_deg` | degrees | `45` | steepest slope it can stand and walk on; anything steeper is a wall it slides down |
| `step_height` | float, m | `0.3` | tallest step it climbs without jumping |
| `gravity_scale` | float | `1` | 0 floats, 2 falls twice as hard |
| `mass` | float, kg | `70` | only decides how hard it presses on the dynamic bodies it stands on and pushes |
| `lock_2d` | bool | `false` | side-view mode: z motion is zeroed every step |
| `collide_characters` | bool | `true` | stopped by other characters; off walks through them |
| `layer` | string | `""` (= `default`) | which [collision layer](#collision-layers) it is on |
| `crouch_height` | float, m | `1.0` | total capsule height while [crouched](#crouching), kept between two radii and `height` |
| `crouch` | bool | `false` | ask it to crouch; off, it stands up as soon as nothing is overhead |

**The capsule is centred on the entity's position**, exactly like a `Collider`
capsule. A default 1.8 m character standing on ground at y = 0 rests with its
`Transform.position.y` at **0.9**, and that is the number the tests assert.

**The rotation is never touched.** A character is always upright, so physics writes
only its position back; `Transform.rotation` is yours to use for facing.

**How it works, and why you can trust `is_grounded`.** In 3D this is Jolt's
`CharacterVirtual`: its own solver, stepped before the rigid-body solver, which slides
the capsule along the world, walks it up steps (`ExtendedUpdate` with
`step_height`) and reports a ground state. `is_grounded` is that report — the solver
already knows which contact is holding the capsule up and whether its slope is
walkable — not a downward raycast the game has to write and get wrong.

Alongside each character the engine keeps a **probe**: a kinematic sensor body with
the same capsule that follows it every step. The probe is what the rest of the world
sees, so a trigger reports the character, a `raycast` hits it, and `collision` events
name its entity. It is a sensor because Jolt never lets a sensor sleep, so a
character standing still on a coin keeps overlapping it, and because a sensor pushes
nothing — the pushing is the character solver's job, with `mass`. Probes live in
their own collision layer that no character can see, including its own.

`PhysicsWorld.raycastWorld` is `raycast` with the characters' own filter: it hits the
world and never a character or a probe. It is the engine's ray for a cast that starts
inside a character's capsule — foot IK's ground ray (docs/RENDERING.md → "Animation" →
"Foot IK") — both backends answer it (Box2D's is the character probes' query filter), and
it is not a Lua call: `zigame.physics.raycast` still asks what is there, characters
included.

Consequences worth knowing:

- **Contact with static geometry is not an event.** A character landing on the floor
  or brushing a wall produces no `collision` — use `is_grounded`, or the `landed`
  and `fell` events below. Triggers and dynamic bodies do produce one.
- **Characters DO collide with each other** and
  `collide_characters` turns it off per character (a ghost, or a crowd that must
  never jam). Neither engine's character controller can do this itself — the body
  that gives a character presence in the world is a *sensor*, and both solvers
  skip sensors — so it is a separation pass of our own, run after every character
  has stepped: two overlapping capsules are pushed apart along the flat line
  between them, half the overlap each, in entity order so two runs of the same
  game separate them identically. Both characters have to want it. In 2D two that a
  `NavAgent` steers go through each other, as there is no way round
  ([NAVIGATION.md](NAVIGATION.md) → "A 2D project").
- A character has no `RigidBody`, so `self:get("RigidBody")` on it is nil.

**What am I standing on.** After every step, a character's own component carries
the answer as runtime state (never serialised): `grounded`, `ground_entity` (the
entity under its feet, or none in the air), `ground_normal` (the surface it is
resting on — what a game asks when it wants to know whether a slope is one it
slides down) and `ground_turn` (how far a turntable under it turned it this step;
[Moving platforms](#moving-platforms)). Three doors onto the same fact:

```lua
local ground = zigame.physics.ground(self)     -- {grounded, entity, normal, velocity}
if ground and ground.entity then zigame.log("standing on", ground.entity) end
```

`velocity` is how fast the floor moves where the character stands — what physics
already carries it at; read it, never add it.

and the `landed` / `fell` events, so a reaction row can play a thump with no
script at all:

| on | event | do | target |
| --- | --- | --- | --- |
| `custom` | `landed` | `play_sound` | `assets/thump.wav` |

The events come from the behaviour phase rather than from physics, which reports
state and does not own an event bus; `CharacterBody` runs first in that phase, so
a landing is heard in the frame it happened.

The ground itself is the body the solver rests the character on
(`JPC_ZG_Character_GetGround`). When the solver names none, it is found with a short
cast straight down from the feet, through a filter that rejects every character
(including the one casting it). Both run only while the solver says the character is
grounded, so a character in the air pays nothing.

#### Crouching

Set `crouch` (the field, `zigame.physics.crouch(entity, true)`,
or a `PlayerController` whose project has a [`crouch` action](#driving-a-character)) and on
the next step the top of the capsule comes down to `crouch_height`. The feet stay planted
and **the entity's position does not move**: a default character is still at y = 0.9 on
flat ground, its capsule now reaching from 0 to 1.0 m instead of 1.8, so nothing that works
out the feet from the position has to know. A model is the game's to pose: draw the crouch
with an animation, not by moving the entity.

Standing up is asked for the same way and may have to wait. Every step, a character that
wants to stand and is down tries the standing capsule where it is; with something solid in
it (a crawlway's ceiling, a crate resting on its head) it stays down and tries again on the
next step, so it stands up by itself as it walks out or as the thing moves away. What does
not count: a trigger, another character, a layer it does not collide with, and a one-way
platform it could jump up through. `zigame.physics.is_crouched(entity)` says whether it is
down **now**, which is not the same as `crouch`; on the component that is the runtime
`crouch_drop` (metres the top is down, 0 standing), which
`CharacterBody.capsuleHeight()`/`capsuleOffset()` turn into the capsule to draw or test.

`step_height`, `max_slope_deg`, the ride on a moving platform, and a jump's arc are those of
the standing character, in both engines (`crouch_tests.zig`). Saving and restoring the
simulation carries the capsule it had, lag compensation tests a shot against the capsule of
that tick, and a state-sync client's own player crouches from its own input at once.

#### Staying on a line: `lock_2d`

It zeroes the z of every requested move and snaps the capsule back onto
its starting plane after each step, so a wall in a side-view level can never nudge
the player into the background. It is for a 2.5D game running the 3D engine; a
project that is 2D all the way through should use [the 2D switch](#the-2d-switch).

### `Joint`

Holds this entity's body to another body, or to the world. Put it on an entity that
has a `RigidBody` + `Collider`, name the `target` (another entity with a body, or
none for the world) and pick a `kind`:

| `kind` | keeps | frees | e.g. |
| --- | --- | --- | --- |
| `fixed` | position and rotation | nothing | two bodies welded into one |
| `point` | the anchor point | every rotation | a ball joint, a pendulum |
| `hinge` | the anchor and the axis | rotation about `axis` | a door, a wheel |
| `slider` | rotation, and every direction but one | motion along `axis` | a drawer, a piston |
| `distance` | the distance between two points | everything else | a rope, a rod, a spring |
| `cone` | the anchor, inside a cone | swing up to `cone_angle`, twist within the limits | a shoulder, a hip |

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `kind` | the table above | `hinge` | what the joint keeps |
| `target` | entity | none | the other body; none is the world, which never moves |
| `anchor` | vec3, m | `[0, 0, 0]` | where the joint sits, in this entity's own space (turned with it, not scaled) |
| `axis` | vec3 | `[0, 1, 0]` | the hinge axis, the slide direction or the cone's centre line, in this entity's own space |
| `limited` | bool | `false` | whether `limit_min` / `limit_max` apply (hinge, slider, cone twist) |
| `limit_min`, `limit_max` | float | `-45`, `45` | degrees (hinge, cone twist) or metres (slider), counted from the rest pose |
| `cone_angle` | degrees | `45` | cone only: how far the body may swing off `axis` |
| `target_anchor` | vec3, m | `[0, 0, 0]` | distance only: the other end, in the target's own space — or a **world** position when there is no target |
| `min_distance`, `max_distance` | m | `0`, `0` | distance only; both 0 is a rod exactly as long as the ends are apart at the start |
| `spring_frequency` | Hz | `0` | softness of the limits and of a distance joint: 0 rigid, 2 a lazy spring |
| `spring_damping` | 0…1 | `0.5` | how quickly that spring settles |
| `motor` | `off` `velocity` `position` | `off` | hinge and slider: turn at `motor_target` per second, or to `motor_target` and hold |
| `motor_target` | float | `0` | degrees (or metres) per second, or the angle (or position) to hold |
| `motor_max_force` | N·m or N | `0` | the motor's strength; 0 is as strong as it needs to be |
| `friction` | N·m or N | `0` | friction in a free hinge, slider or cone: a door that stays where it is pushed |
| `break_force` | N | `0` | the force that snaps it (and emits `broke`); 0 never breaks |
| `collide_connected` | bool | `false` | whether the two bodies still collide with each other |
| `enabled` | bool | `true` | off takes the joint out of the simulation without forgetting it |

**The rest pose is where the two stand when Play starts.** `anchor` and `axis` are
turned into world space from the two entities' transforms when the joint is built —
on the same first `sync` that builds the bodies — so a hinge's angle is 0 and a
slider's position is 0 in the scene as it was saved, and the limits and a motor's
target count from there. A hinge's angle is **this entity's** rotation about `axis`
relative to its target (right-handed: a bar along +X hinged about +Z swinging down is
going negative), and a slider's position is this entity's travel along `axis`.

After every step the component carries two runtime numbers (never saved): `value` —
the hinge's angle in degrees, the slider's position or the distance joint's length in
metres — and `broken`. A joint whose holding force passes `break_force` snaps: the
constraint is removed, `broken` goes true, the `broke` event fires once about the
entity (so a reaction row can play the crack), and it stays broken until Stop.

**Retuning versus rebuilding**, as for bodies: `motor`, `motor_target`, `enabled` and
`break_force` change in place (a script can drive a door motor every frame); anything
else rebuilds the joint, from where the two bodies are **now** — so editing a limit
mid-play re-bases it. A joint whose target has no body yet (no `RigidBody`, or its
`Collider` switched off) waits for one; one between two bodies that never move does
nothing and says so once.

One joint per entity. A chain is one joint per link naming the link before it; a
rope bridge's planks each join their neighbour and the far post joins the last plank.

**`collide_connected`.** Off (the default) is what a chain or a ragdoll wants: links
that overlap where they meet. Box2D has the switch; in 3D it is a lookup in the
contact-validation callback (a count per jointed entity pair), because a Jolt
constraint does not stop its bodies colliding by itself.

**In 2D** the same component maps onto Box2D's joints in the XY plane: `fixed` → weld,
`point` → revolute, `hinge` → revolute about z (`axis` has nothing to choose in a
plane), `slider` → prismatic along `axis` projected onto XY, `distance` → distance (a
spring of zero stiffness between the limits is a slack rope), `cone` → revolute
limited to ±`cone_angle`. Box2D's limits are rigid, so `spring_frequency` softens only
a distance joint; a position motor is Box2D's spring towards `motor_target`, and
`friction` is its motor held at zero speed with that much torque. A joint to the world
holds a static, shapeless body at the origin, one per world.

**Tests**: `src/physics/joints_tests.zig` runs every kind in **both** engines and
answers in positions, angles and lengths after N steps — a pendulum that keeps its
2 m to within 2 cm while it swings (and the same ball without the joint falls 15 m),
a hinge limit that stops a falling bar at −30° (free, it passes −60°), a slider that
holds a box at y = 5 while an impulse moves it along x into its 1 m limit, a slack
3 m rope that catches a ball at y = 7, a weld whose offset survives a fall, a velocity
motor at 90°/s, a motor retuned mid-play without rebuilding, a break force that
snaps under 98 N and holds under 5000, `collide_connected` both ways, letting go of a
sleeping pendulum, and a cone pendulum that steps to the same floats twice.

### `Buoyancy`

A body of water. Put it on an entity with a `Transform`: the water is the
axis-aligned box `size` half-extents around the entity's position plus `offset`, and
its **surface is the top face**. Every dynamic body whose bounds reach into the box
floats, feels drag and drifts with the current — every step, by the engine, with no
script and no trigger.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `size` | vec3, m | `[5, 1, 5]` | half-extents of the water (a 10 × 2 × 10 m pool) |
| `offset` | vec3, m | `[0, 0, 0]` | the water's centre relative to the entity |
| `buoyancy` | 0…20 | `1.5` | the water's density over the **body's**: 1 stays where it is put, 2 floats half out of the water, 0.5 sinks at half its weight |
| `linear_drag` | float | `0.5` | how hard moving through the water slows a body (quadratic, as Jolt's) |
| `angular_drag` | float | `0.05` | how hard the water slows a body's spin |
| `flow` | vec3, m/s | `[0, 0, 0]` | the current a floating body drifts with |
| `enabled` | bool | `true` | off drains the pool without deleting it |
| `follow_water` | bool | `false` | the water is the `Water` on this entity, not the box (below) |

**On the waves one sees.** With `follow_water` the pool is the `Water` on the same entity: as wide as its
`size`, as deep as its `depth`, with its large waves, its `tide` and its `current` (and `flow` on top). `size`
and `offset` are not read. A body lies on the waves under all of it: the plane that fits them best over its
bounds, so a crate leans with every wave and a ship rides over the small ones and goes with the large. That
water moves up and down under it, so it is carried up as well as pushed. The small waves of `chop` and a project's own
`fn water_height` are the picture's alone (docs/RENDERING.md → "How high it is"). In 2D the water is as high
as the waves are under the body, and level. The waves and the tide are the same to the last bit on every
platform (`cross_platform_tests.zig` pins them): their sines are zmath's, and never a C library's.

**`buoyancy` is a ratio, not a density**, because that is the number a person can
reason about: a 1 kg crate and a 1000 kg barge with the same `buoyancy` float the same
way. A body with `buoyancy` b in equilibrium has 1/b of its volume under water, so a
ball at 2 rests with its centre on the surface — the number the tests assert.

**How it works.** `sync` reads every enabled pool into a flat list (`physics/water.zig`);
`step` pushes before the solver runs, from the first pool (in entity order) whose box
a body's bounds touch. In **3D** the submerged volume and its centre come from Jolt's
`Body::GetSubmergedVolume` — the SHAPE, so a tipped plank rights itself — and the
impulse is Jolt's `ApplyBuoyancyImpulse` term for term with one change: Jolt 5.3.1
clamps the drag against the body's own velocity, which is zero for a body at rest, so
a crate floating still in a current was never carried off (`moved=0` in the first
run of the drift test). zigame clamps against the velocity relative to the water,
which is what "never overshoot" means. In **2D** Box2D has no buoyancy call, so the
submerged part of each body's polygon (clipped at the surface) or circle (the
segment formula) and the same impulse are computed in plain arithmetic; a capsule
floats as the box around it, and only x and y decide whether a body is in a pool.

The pool is a box with no rotation, like every behaviour volume (`components/volume.zig`),
and its surface is flat, unless it follows a `Water`: that one may be turned and lean. A `CharacterBody` does not float (it is driven, not
simulated), a trigger does not, and a body below the pool's bottom face is outside it.
The drag is Jolt's quadratic drag, so a floating body bobs down slowly rather than
stopping dead: in the tests a ball's bob falls tenfold in ten seconds.

**Tests**: `src/physics/buoyancy_tests.zig`, both engines — a ball at buoyancy 2
plunges in and bobs about the surface (tenfold smaller after ten seconds), the same
ball with no pool falls 10 m, buoyancy 0.5 sinks slower than free fall to the floor, a
ball at rest in a 1 m/s current is carried more than 2 m in five seconds, a body
outside the footprint is not buoyed, a plank tipped 30° comes back to within 8°, a ball
stays on the waves and the tide of the `Water` its pool follows, a raft leans with them, and
two runs step to the same floats; `water.zig` has the area formulas' own tests,
`water/surface.zig` those of the waves.

### `Vehicle`

A car, a motorcycle or a tracked vehicle on a dynamic body. Put it on an entity that has
a dynamic `RigidBody` (a car's mass: 1000–1500 kg) and a `Collider` (the chassis — a box
a little shorter than the car). The wheels are rays with suspension, tyres, an engine, an
automatic gearbox and differentials. It faces **−Z** like everything else in the engine.
`layout` says what it is:

| `layout` | Wheels with no `wheels` rows | How it steers |
| --- | --- | --- |
| `car` | four: `±half_track` across, `front_axle` and `rear_axle` along (front negative) | the front wheels turn |
| `motorcycle` | two on the centre line, at `front_axle` and `rear_axle` | the front wheel turns and it leans into the turn, up to `max_lean_deg`; it holds itself up |
| `tracked` | eight: four a side at `±half_track`, spread evenly from `front_axle` to `rear_axle` | the inner track slows; with no throttle at a standstill the two turn against each other and it **turns on the spot** |

**Your own wheels.** Two or more rows in `wheels` (up to 8) are the wheels instead, in any
layout: a six-wheeled truck, a three-wheeler, a trike with one wheel behind.

| Row field | Default | Meaning |
| --- | --- | --- |
| `position` | `0,0,0` m | the top of its suspension from the entity: x across, y up, z along (front negative) |
| `radius` | `0` | metres; 0 is `wheel_radius` |
| `steer` | `0` | its share of `max_steer_deg`: 1 a front wheel, 0 fixed, −1 the other way (a rear wheel that tightens the turn) |
| `driven` | `false` | the engine turns it; the torque is split evenly over the driven axles |
| `handbrake` | `false` | the handbrake holds it |
| `entity` | none | draws it, like `wheel_front_left` |

Two wheels at the same z, one each side of the centre line, are an axle: they share a
differential and an anti-roll bar, so driving one drives both. A wheel on the centre line
(or with no partner) is an axle by itself. With rows, `half_track`, the axles,
`wheel_height`, `drive` and the four `wheel_*` entities are not read. On `tracked` a
wheel's x picks its track and all of them are driven and braked; `steer`, `driven` and
`handbrake` are not read. Fewer than two rows, or tracks with every wheel on one side, is
the layout's own wheels and one warning in the console.

```json
"Vehicle": { "wheels": [
  { "position": [0, -0.05, -1.5], "steer": 1 },
  { "position": [-0.8, -0.05, 1.3], "driven": true, "handbrake": true },
  { "position": [0.8, -0.05, 1.3], "driven": true, "handbrake": true } ] }
```

| Field | Default | Meaning |
| --- | --- | --- |
| `wheel_radius`, `wheel_width` | `0.4`, `0.3` m | the wheels |
| `half_track` | `0.9` m | each wheel's distance from the centre line |
| `front_axle`, `rear_axle` | `-1.3`, `1.3` m | where the axles are along the car |
| `wheel_height` | `0` m | the top of the suspension, relative to the entity |
| `suspension_min`, `suspension_max` | `0.3`, `0.5` m | its travel, fully compressed to hanging (attachment to wheel centre) |
| `suspension_frequency`, `suspension_damping` | `1.5` Hz, `0.5` | the spring: 1.5 a road car, 3 a racer |
| `max_steer_deg` | `30` | how far the front wheels turn |
| `engine_torque`, `max_rpm` | `500` N·m, `6000` | the engine |
| `drive` | `rear` | `front`, `rear` or `all` |
| `brake_torque`, `handbrake_torque` | `1500`, `4000` N·m | per wheel at a full pedal; the handbrake holds the rear wheels |
| `anti_roll` | `1000` N/m | anti-roll-bar stiffness per axle (0: none) |
| `max_tilt_deg` | `60` | the most it may pitch or roll: it cannot flip past it (180 turns the limit off) |
| `throttle`, `steering`, `brake`, `handbrake` | `0` | **the driver**: −1…1, −1 (left)…1 (right), 0…1, 0…1 |
| `throttle_action`, `steer_action`, `brake_action`, `handbrake_action` | `Vertical`, `Horizontal`, `""`, `jump` | the input-map actions that write the driver's numbers every frame; an empty name leaves that number to the game |
| `wheel_front_left` … `wheel_rear_right` | none | entities that DRAW the wheels: physics writes each one's transform every step, spinning and steering, with the model's **+Y as the axle** (a `cylinder` mesh is a wheel as it stands) |
| `enabled` | `true` | off parks it: no engine, no wheels, just the body |
| `layout` | `car` | `car`, `motorcycle` or `tracked` |
| `max_lean_deg` | `45` | the most a motorcycle leans |
| `wheels` | none | where the wheels are, 2 to 8 rows (above) |

After every step the component carries four gauges (never saved): `speed` (m/s along
the car's forward, negative backwards), `rpm`, `gear` (negative is reverse) and
`wheels_down`.

**Driving it.** With the default action names a car drives with no script at all:
`Vertical` is the throttle, `Horizontal` the wheel, `jump` the handbrake — the
behaviour phase writes them next to the `PlayerController`, and the next frame's
`sync` hands them to the car. To drive it from a script, clear an action's name and
set the number: `self:set("Vehicle", { throttle_action = "", throttle = 1 })`. One rule
of the road from Jolt's own sample is kept: asked to go the other way while still
rolling, the car **brakes** until it has stopped and then accepts the new direction,
so a held "back" is a brake at speed and reverse at a standstill.

**Motorcycle.** The defaults are a car's, so give it a bike's: about 240 kg, a narrow box
(`0.2, 0.3, 0.4`), `wheel_radius` 0.31, `wheel_width` 0.05, the axles at ±0.75,
`wheel_height` −0.1, `engine_torque` 150, `max_rpm` 10000 and `brake_torque` about 300 (a
car's 1500 locks the wheels of something that light). A spring on its roll holds it at
the lean its speed and steering ask for, sized from the body's own inertia; it only works
with both wheels on the ground, and the steering is held back to what that lean can take,
so a bike at speed turns wide. The lean takes a moment to come: that bike, thrown into a
turn at 8 m/s, is 24° over after a second, and it stays on its wheels through full-lock
swerves flat out (30 m/s). It has six gears. `handbrake` is the rear wheel.

**Tracked.** Something heavy: 4000 kg, `half_track` 1.1, axles at ±1.6, `max_rpm` 4000,
`brake_torque` 3000. The handbrake is the brake, since a track has one. On the spot it
turns at up to 1 rad/s (full steering brings that one 50° round in 1.5 s); on the move,
full steering slows the inner track to 0.6 of the outer's speed. The tracks are the wheels: no
belt is simulated or drawn, so a gap narrower than the wheel spacing is felt.

**In 3D** it is Jolt's `VehicleConstraint` with a `WheeledVehicleController` (a
`MotorcycleController` or a `TrackedVehicleController` for those layouts), through
zigame's C glue (`jolt_vehicles.zig`): the wheel rays follow the chassis's collision
layer (a car on `player` sees what a player body sees), never hit the car itself or a
sensor, and ignore walls steeper than 80°. A car with no rows steers with its front
wheels and holds its rear ones with the handbrake, `drive = all` splits the torque evenly
over two differentials, and the anti-roll bars join each axle's pair. `Vehicle.plan` is
the one list of wheels and axles both engines and the debug draw read. Changing the wheel layout, the engine or the
limits rebuilds the car where it stands; the driver's numbers change every frame.

**In 2D** the same component is the side view (`box2d_vehicles.zig`): the car faces
**+X**, with a wheel body for each axle (a row's at x = −its z, the larger radius of the
two) — the front at x = −`front_axle`, the rear at x = −`rear_axle` with no rows — on
Box2D wheel joints sliding along the chassis's up axis over the suspension's travel,
sprung towards its middle. Every layout keeps this side view: a motorcycle is its two
wheels and does not lean, a tracked vehicle is its four a side as four wheels, all driven,
and does not turn on the spot. There is no gearbox: the driven
wheels' motor has the torque of Jolt's first gear (`engine_torque` × 2.66 × 3.42) up
to the wheel speed of its top gear (`max_rpm` ÷ 3.42); `half_track` and `steering`
have nothing to do in a plane. The wheel bodies are the engine's, not entities, and
carry the car's entity, so a contact or a ray that finds a wheel names the car.

**Tests**: `src/physics/vehicle_tests.zig` — in 3D a car settles on four wheels with
its chassis held up by the suspension (the same box with no `Vehicle` lies at 0.3 m),
throttle drives it more than 10 m along −Z in four seconds with the gearbox up,
steering right yaws it towards +X, the brake stops it, "back" at speed brakes and at a
standstill reverses into a negative gear, a wheel entity stands at (−0.9, 0.4, −1.3)
under the front-left corner, and a drive steps to the same floats twice; in 2D the car
stands on two wheels, drives past x = 10, brakes, reverses, carries a wheel entity and
is deterministic. `src/physics/vehicle_layout_tests.zig` has the layouts: the plain car
pinned to the floats it drove to before there were any, in both engines; six rows that
carry, drive and steer; a three-wheeler; a counter-steered rear axle turning tighter; a
motorcycle up after ten seconds where the same two wheels on a `car` lie down, leaning
into a turn and back, no further than `max_lean_deg`, and still up after swerving flat
out and after braking; tracks
turning on the spot both ways where a car does nothing, then driving, steering, stopping
and backing up; every layout in 2D; and a saved simulation that remembers which way each
driver was going. `src/components/vehicle_tests.zig` covers the driver's `tick` and the
wheel plan.

### Ragdolls

This is the doll made of boxes; a skinned character falls by the component of ["A character
that falls"](#a-character-that-falls).

The doll is not a component: it is eleven ordinary entities under one root —
pelvis, chest, head, two upper arms, two forearms, two thighs, two shins — each a
dynamic `RigidBody` with a box, sphere or capsule `Collider`, a `MeshRenderer` that
shows it and a `Joint` to the part it hangs from. `src/physics/ragdoll.zig` →
`spawnHumanoid(world, .{ .at, .height, .mass, .name, .parent })` writes them, so a
ragdoll saves, loads, shows in the drawer and simulates in either engine with nothing
ragdoll-specific anywhere else.

| joint | kind | limits |
| --- | --- | --- |
| spine (chest → pelvis) | `cone` | swing 25°, twist ±20° |
| neck (head → chest) | `cone` | swing 30°, twist ±40° |
| shoulders (upper arm → chest) | `cone` about the hanging arm | swing 80°, twist ±45° |
| elbows (forearm → upper arm) | `hinge` about +X | 0…140° (the hand folds forward, −Z) |
| hips (thigh → pelvis) | `cone` about the hanging leg | swing 60°, twist ±20° |
| knees (shin → thigh) | `hinge` about +X | −140…0° (the foot folds back, +Z) |

Standing pose facing −Z with its feet at `at`; `height` (1.8 m) scales every part and
anchor, `mass` (70 kg) is shared out pelvis 15.5 %, chest 26.5 %, head 9 %, each upper
arm 3.3 %, forearm 2.2 %, thigh 12 %, shin 7 %. Every joint keeps
`collide_connected` off (neighbours overlap where they meet) and carries a little
friction so a fallen body settles instead of twitching; parts that are not neighbours
still collide (an arm lands on the chest). The meshes are the unit primitives scaled
to the colliders; physics never reads that scale.

**Doors**: `make_ragdoll` (op + MCP tool: `position`, `height` 0.3–10 m, `mass`,
`name`, `parent`; answers the root), `/make_ragdoll [--at x,y,z] [--parent <entity>]
[--name N]` in the editor's chat, and `zigame scene <dir> ragdoll [--at x,y,z]
[--parent <id>] [--name N]` (writes it and saves the scene). Like `spawn`, it makes no
checkpoint of its own. An `empty` project's own play test ("an empty scene does not
change on its own") then fails, rightly: a ragdoll falls.

**Tests**: `src/physics/ragdoll_tests.zig`, both engines — the humanoid is eleven
bodies and ten joints weighing 70 kg and scales with its height; pushed over, it
crumples until its head is below 0.6 m, nothing passes through the floor, and it
comes to rest with every joint holding (the widest gap between a joint's point on a
part and the same point carried by its parent stays under 6 cm through the fall and
under 2 cm at rest); an elbow or a knee is at most 11.6° (3D) / 6.4° (2D) past its
limit at the moment of impact and under 2° at rest; the same fall lands the same way
twice. `src/ops/audiophys_tests.zig` drives the op (eleven bodies, ten joints, the
refusals, a metre's drop on Play), `src/mcp/physics_tools_tests.zig` the tool.

### How the joints reach Jolt

The vendored JoltC wrapper exposes one constraint (fixed). Jolt 5.3.1 — already
compiled into `joltc` — has them all, so zigame carries a thin C file of its own,
`vendor/zphysics/libs/JoltC/JoltPhysicsC_Zigame.cpp` (`vendor/zphysics/PORTING.md` →
"zigame's C glue"), declared by hand in `src/physics/jolt_glue.zig`. Every struct
crossing it is a flat run of `f32`/`u32` (no `alignas`, nothing pointer-sized), and
`jolt_glue.assertLayout` compares the C compiler's sizes with Zig's at every world
creation, next to the two older layout checks. The joint's target is Jolt's body 1
and the entity body 2, which is what makes Jolt's "body 2 relative to body 1" angle
the entity's own. ⚠ A constraint holds raw body pointers, so every path that destroys
a body drops the joints touching it first (`jolt_joints.dropTouching`, `dropAll` in
`reset`) — and wakes both bodies, or a pendulum that fell asleep on its rope stays in
the air when you cut it (a test found exactly that).

## A body from a skeleton

A skinned character is one mesh, and its bones are not bodies. `zigame body <dir> make
assets/hero.glb` (`make_body`, `/make_body`) works out the body it would have and writes
it beside the model, `assets/hero.glb.body.json`: a capsule, a box or a ball for each
stretch of it, a joint between each and the next, a weight. It works on any skeleton: a
person, a fox, a six-legged creature, something with a tail or wings, whatever the bones
are called and whichever way the model faces.

```json
{
  "parts": [
    {"bone":"Hips","shape":"box","from":[0, 0.93, 0],"to":[0, 1.12, 0],"width":0.28,"depth":0.18,"mass":7.57},
    {"bone":"LeftThigh","from":[0.1, 0.92, 0],"to":[0.1, 0.53, 0],"radius":0.06,"mass":5.35,"axis":[-1, 0, 0],"bend":[-25, 100],"side":[-35, 35],"twist":[-25, 25]}
  ],
  "ignore": [
    {"part":"LeftThigh","other":"RightThigh"}
  ]
}
```

The file is meant to be corrected by hand:

| Key | What it says |
| --- | --- |
| `bone` | the part moves this bone and every bone under it that has no part of its own. Take a row out and its bones go with the part above |
| `shape` | `capsule` (`from`, `to`, `radius`; the default), `box` (`from`, `to`, `width` along the axis, `depth`), `sphere` (`from`, `radius`) |
| `from`, `to` | places on the model as it stands at rest, in metres, its import settings applied: what a picture of it shows. None is farther than 100 km out. A character drawn bigger has a bigger body |
| `mass` | kilograms, at the size the file is meant for: drawn at 1, or at 0.01 when the file is in centimetres (a body over 30 units long). Drawn twice as big it weighs eight times as much |
| `axis`, `bend` | what the joint folds about, and the least and most degrees from the rest pose (the right-hand rule) |
| `side`, `twist` | degrees sideways, square to the axis, and about the part's own length |
| `ignore` | pairs of parts that pass through each other. Neighbours, and parts that overlap at rest, already do |

A part's joint sits where its bone starts and holds it to the nearest part above.

**How it is fitted** (`src/animation/rig.zig`, `src/physics/body_fit.zig`). First the
skeleton is understood: which bone is the hips, which chains are legs, arms, a tail or
wings, from three things put together — the flesh that follows each bone, the shape
(what leaves the trunk and stands on the ground is a leg, a fox's `LeftForeArm` too), and
the names where they say something. Fingers, hair and twist bones only ride along. Then
each stretch gets the shape its flesh fills, by the vertices that follow it; a knee and
an elbow fold the way they are bent at rest, or the way the model's own clips bend them,
and **no clip of the model bends a joint past its limits**. Weights are the shapes'
volumes, a person's held to what people weigh, and no part is more than fifteen times
lighter than the one it hangs from, because a light part under a heavy one shakes.

**A body has at most 32 parts.** A model with more limbs than that keeps its spine, its
head, its arms and its legs, with fewer joints in each when it has many (a centipede's leg
is one part). What is left goes to its other limbs, the longest first: tails, wings,
tentacles. Limbs that hang from one bone, each about as long as the next, have a part each
or none has: half of a skirt would swing and the other half stand. A limb without a part
goes stiff with what it hangs from, and `zigame check`, `make_body` and `get_body` say how
many do (`stiff_limbs`). To choose others, give their bones a row in the file. A bone that
shares its name with one before it in the model has no part: a body names its bones, and a
name means the first.

**Look at it**: `zigame asset <dir> render assets/hero.glb --body` (`render_asset` with
`body`) draws the shapes over the model from every side: blue on the character's own
left, orange on its right, white in the middle; at each joint a yellow wedge is how far
it bends and a pink arc how far sideways. `zigame body <dir> show assets/hero.glb`
(`get_body`) prints a line per part.

**What `zigame check` says** of it, each with its line: a bone the model has not (with the
nearest name), two parts for one bone and a part with no size are errors, since the row
does nothing; angles the wrong way round, a shape far from its bone, a part over twenty
times lighter or heavier than the one above, a part with none above it and a pair naming
no part are warnings. A body whose model is gone is a warning too.

The file belongs to its model: `zigame asset ls` doesn't list it and `asset rm` takes it
along. `make_body` never writes over one that is there unless told to (`replace`,
`--force`). A stranger's file is safe to read (the fuzz target `skeleton_body`).

## A character that falls

`Ragdoll`, on the entity whose `MeshRenderer` draws a skinned model, makes a character
that can go limp. Its clips play until it is told to fall; then its body ("A body from a
skeleton") takes over from the pose it was in, every part with the speed its bones had. It
lands, comes to rest, goes to sleep, and gets up where it lies, by a clip for the side it
lies on. 3D only.

```lua
local hit = zigame.physics.raycast(muzzle, aim, 100)
if hit and hit.ragdoll then
  -- hit.bone "LeftUpperArm", hit.region "left arm", hit.part 10
  zigame.ragdoll.fall(hit.entity, { x = aim.x * 90, y = 20, z = aim.z * 90 }, hit.part, hit.point)
end
```

It needs nothing else: put it on the model, name the get-up clips if there are any, and set
`get_up_after`. Without a body file one is fitted as the model loads. The ground has to be solid
(`RigidBody` with `motion` static and a `Collider`, a `Terrain`, a `Planet`): `zigame check` says
when nothing in the scene is.

| Field | What it says |
| --- | --- |
| `body` | the body's file; empty: the one beside the model, or one fitted |
| `state` | `animated`, `limp`, `getting_up`. Written by a scene, a script or an agent it is an order: a scene can start with someone lying |
| `get_up_after` | seconds it lies still before it gets up by itself; 0: when told |
| `knock_down` | the push that knocks it over, as the speed it gives the whole body, m/s (2: a hard shove). 0: no push does |
| `rock`, `recover` | how far a lighter push rocks what it hits (0: not at all), and the seconds until it is back in its clip |
| `loose` | bones that hang loose while its clips play: `LeftUpperArm`, `Tail 0.5` |
| `from_back`, `from_front`, `from_left`, `from_right` | the clips that get up. A side with none takes the nearer of back and front; with none at all it rises without a clip |
| `blend` | seconds from the pose it lies in to the clip's (more when an arm or a leg has far to go: none is swung faster than some 4 m/s), and from the clip's end to what plays after |
| `stiffness` | how much of a part's own weight its limp joint holds: 0 a rag, 0.1 a sleeper, 1 stands stiff |
| `hit_shapes` | while it plays its clips, rays meet its parts and say which bone, in place of its capsule |
| `mass`, `layer` | the whole body's kilograms (0: what its file says); the collision layer it falls on (empty: its capsule's) |
| `time`, `side`, `settled`, `position`, `rotation`, `joints` | how it lies now, kept by the engine, and why a save and a player who joins late find it lying where it lay |

**What carries it** is the nearest of the entity itself and those above it with a
`CharacterBody`, or with a `RigidBody` or a `NavAgent` right above a model; with none, the model itself.
While the character is limp its capsule leaves the simulation and the entity follows the body:
at the pelvis across the ground, its feet at the body's lowest point, facing as it did. So a
camera, a health bar and a chasing enemy find it where it lies. Moving the carrier from a
script moves the body with it. `move` and `jump` do nothing until it stands.

**A character that plays its clips has no bodies**, and costs the simulation nothing.
A ray or a sphere cast that comes near it works its pose out then, and tests each part.

**Falling.** The bodies are made where the bones are drawn that very step. A joint that a
clip holds past its range starts with that much range and loses it as the limb comes back;
parts that overlap in the pose pass through each other until they are apart. A straight leg
under the weight gives way at the knee, one a little sooner than the other, or a person let
go of standing straight would stand on the bones of its legs. A push makes the part it hits at
most 4 m/s faster: what is over goes on into the parts it hangs from, so a blow that throws the
whole body doesn't tear one arm ahead of it.

**Coming to rest.** Still means its parts no longer move against its pelvis and the pelvis
no longer falls. The joints then stiffen over 0.4 s to what holds the pose, the body goes to
sleep, and `settled` is written with every joint. It costs nothing more, and a push wakes it.

**Getting up.** The side is the one that faces down. The character is placed where the clip's
first pose lies over the body, head on head, on the ground that is there. With no room for its
capsule to stand, there or a step beside it, it lies on and looks again four times a second:
nobody is told until it does get up, `ragdoll_stats` says `no room to get up`, and a script reads
`zigame.ragdoll.state(entity).no_room`. One without a capsule needs only the ground. The bodies
go, the pose blends into the clip and the clip into what its `Animator` plays: `Animator` and
`AnimationLayers` run on underneath through all of it and are never touched. Without a clip it
goes from the pose it lies in straight to what they play, in as long as its farthest hand or
foot needs.

**Events**, about the carrier, with the model as `other` (`zigame.on(name, fn)`, and a
`custom` reaction row): `ragdoll_hit` (a push that rocked it, `value` how hard), `ragdoll_fell`,
`ragdoll_settled` (it went to sleep: one that gets up sooner never settles) and `ragdoll_up`,
when its clips have it again.

**A film has the last word.** While a time line moves the character or plays a clip of its own
on it, it stands: `fall`, `push` and `get_up` answer `false`, and a push only rocks it. The film's
own keys of `state` have it fall and get up (docs/STORY.md → "Somebody who falls").

**What a game changes meanwhile.** Its weight, its layer and what carries it may change in the air
or on the ground (a corpse on a layer of its own, a player destroyed while the model stays): the
body goes on as it went, and one that lies still sleeps on, unless its new layer may let it through
the floor. Another model, another body file or another size is another body, which takes the fall
over from rest where the first one was.

**See it.** `zigame ragdolls <dir> --seconds 3` and the tool `ragdoll_stats` list every one:
how it lies, whether it lacks the room to get up, its body and weight, its clips, and why one
can't fall. The debug layer `bodies` draws each body over its model. `zigame check` says it when
there is no skeleton to fall with, a clip the model has not, a body file that is not there.

**Limits.** A model drawn as no body can be plays its clips and falls once it can: one that its
entity's negative scale mirrors (turn it round instead), a flat one, one far smaller or bigger
than anything a simulation holds. Bones the model's own file mirrors are no such thing: they fall
as the others do (docs/RENDERING.md → "Mirrored bones"), and so do bones it gives as matrices. A
body with a bone whose matrix shears never falls, and `zigame check` names the bone. One on another:
characters don't stop at a lying one, they walk through it.
A world has room for 4,096 bodies, which are about 240 people of sixteen parts who fall at once. Of
those that move, 12,288 may touch at once, and floors and walls have room of their own beside that. In
a heap of more than about a hundred people more touch than that: some of their limbs pass through each
other until they lie further apart, and nobody goes through the ground. The log says it once.
Who is told to fall when no body is left goes on standing, the same ones on every machine of a match,
and the log says that once too: take away some that lie before more fall.
Two of the same history fall the same way to the last bit; a world loaded from a save with
others in it solves in another order and does not.

### A push that doesn't knock it over

`zigame.ragdoll.push(entity, push, part, point)` pushes a character that plays its clips, and
what comes of it is the push's own doing. One that gives the whole body `knock_down` m/s
knocks it over, with every part as fast as it was. A lighter one rocks **the part it hit**: the
arm swings out and back, the chest it hangs from gives a little, and in `recover` seconds it
is in the clip again, whatever clip plays by then.

```lua
-- A shot: 8 kg m/s is a heavy rifle bullet. 110 throws a person of 55 kg off their feet.
local hit = zigame.physics.raycast(muzzle, aim, 100)
if hit and hit.ragdoll then
  zigame.ragdoll.push(hit.entity, { x = aim.x * 8, y = aim.y * 8, z = aim.z * 8 }, hit.part, hit.point)
end
```

Pushes add up while they are fresh (half a second), so a burst of shots that each only rock it
can knock it over together. `zigame.physics.apply_impulse_at_point` on the character does the
same to the part nearest the point.

**What moves, and how far, is worked out from its body**: how heavy each part of the limb is,
how the limb is bent, where on it the push lands. A joint does what the body file lets it: a
knee doesn't give sideways, the hip above it does. The swing is laid over the clip and dies out
on its own, so there is nothing in the simulation for it, nothing it can be stuck in, and it
costs nothing until someone is hit. `rock` makes it wilder or calmer; 0 leaves the clip alone.

Measured, a push of 0.5 m/s for the whole body on one limb: a person's hand goes 13 cm out, a
fox's tail 16, both widest after 0.07 s and back in the clip after 0.6.

### A limb that hangs loose

`Ragdoll.loose` names bones that hang from the character while its clips play on: a broken arm
(`LeftUpperArm`), a tail (`Tail`), a chain, two of them with a comma between. Each hangs with
everything below it, on the joints its body file gives them, swings as the character runs,
brushes the hip and the floor, and pushes a light crate away. A number makes it loose in part:
`Tail 0.5` is held half way between where the clip has it and straight down, and lags behind a
quick turn. Regions work as well as bones (`tail`, `left arm`). A push on what hangs moves it, and
what is too much for it goes on into the part it hangs from, which rocks.

Set it and clear it while playing, from a script or the inspector: the limb goes from where it
is with the speed it had, and what is no longer named is back in the clip after `blend` seconds.
Only a character with something loose has bodies. What hangs is met by no ray and by no
character's capsule, and tells no script what it touches: a ray meets the pose that is drawn,
as before. `zigame check` names a bone the model has not.

### Standing by its own strength

`ActiveRagdoll` ("Active ragdolls", below) beside a `Ragdoll` makes every part of the character a
body, which does what its clips do by the strength of its joints. Nobody who only looks at it can
tell: standing, walking and dashing it is where its clips had it a sixtieth of a second ago. But
what touches it moves it. A crate that flies at it bounces off and leaves it swaying, a shove
throws it off its stride and it catches itself, a swinging door takes its arm along.

| `ActiveRagdoll` | On a skinned character |
| --- | --- |
| `strength` | how hard its joints follow the clip. A push that swings a person's hand 8 cm at 1 swings it 13 cm at 0.4, and its limbs start late; below 0.25 it can't hold itself up and goes down |
| `balance` | how hard it is held over its feet, and how hard a push it takes: at 1 a person falls from one that gives them 2 m/s, at 0.5 from 1 |
| `max_torque`, `frequency` | what one joint may use at least, N m (a heavy limb gets what it needs), and how fast it comes back to the clip, Hz |
| `limp` | it goes down and stays down until it is off again |

It falls as `Ragdoll` says, and gets up the same way, on its own strength again. What throws it is
its balance and not `knock_down`: where its weight would come to a stop, counted from its
feet. Its capsule still says where it is, so `move`, `jump`, stairs and platforms are as they
were, and nobody is thrown by their own dash. Its feet go where the clips put them, and its legs
meet only what moves: the ground holds up the capsule. `loose` works beside it.

Every such character is a body per part, awake all the time. Use it for the one in front of the
camera, and pushes that rock for a crowd.

## The physics kit

the parts for a physics game: the
simulation's state as bytes, ragdolls that stand, hands that hold, walls that break,
ropes and the sound of a hit. `src/physics/kit.zig` is the `Kit` a host ticks beside its
`PhysicsWorld` — the Session owns one, made in `open`, reset with the world on Stop and
every scene load:

1. `Kit.beforeStep`, **before** `sync`: ropes build and winch their links, so the same
   frame's `sync` gives them bodies;
2. `sync`, `step`, `writeBack` — the engine (active ragdolls and grips are driven inside
   the Jolt backend, `jolt_ragdolls.zig`, around its own step);
3. `Kit.tick`, **after** the collision events reach the scripts: this step's contacts
   become impact sounds and shatter breakables (the pieces get bodies at once, so they
   move from the next step).

| Component | Engines | On | Runtime state (never saved) |
| --- | --- | --- | --- |
| `ActiveRagdoll` | 3D | a ragdoll's root, or a skinned character with a `Ragdoll` | the pose, the pelvis height, the balance target |
| `Grab` | 3D | a ragdoll's hand (a forearm) | what it holds |
| `Breakable` | both | a body with a mesh | broken, the hit's impulse |
| `Rope` | both (measured in 3D) | the hook | the links, how many are out, the slack |
| `ImpactSound` | both | any body | when it last played |

The gate is `src/physics/gate26a_tests.zig` (every clause, both engines where the table
says both); `src/ops/physics_kit_ops_tests.zig` is the same kit ticked by a real
`Session`, with its two ops.

### Saving and restoring the simulation

`PhysicsWorld.saveState(allocator)` answers the whole simulation as bytes and
`restoreState(bytes)` puts it back, over the same bodies (a match that goes back a few
ticks, bodies made and destroyed since included, uses the next section's)
(`physics/state.zig`: a `ZGPS` header naming the engine, then everything in a fixed
order, entity ids sorted, so two saves of one simulation are the same bytes). It is not
a file format: it lives in memory between a save and a restore in one process, and a
state from another engine or another body set is refused as `StateMismatch` with
nothing touched. So is one from an older layout: `state.version` goes up with every
change after the header (6 since the bodies of skinned characters joined it: one that lies,
a loose limb, one that stands by its strength; 5 since the ground's chunks and, in 2D, the
forces waiting for the next step), so a peer on an older build is refused rather than misread
(`review_phys_p8`).

- **3D**: Jolt's own `PhysicsSystem::SaveState`/`RestoreState` over a
  `StateRecorderImpl` (`JPC_ZG_*` in zigame's C glue) — every body, the contact cache,
  every constraint's impulses, the warm-start ratio — plus what `jolt_world.zig` keeps
  beside Jolt: each character's controller and requests, each joint's value and whether
  it snapped, the pairs touching, what each `Ragdoll` that lies or falls is made of, and the pushes
  that wait for the next step.
  **Bit for bit**: a run saved at frame 100, run on to
  200, restored and run to 200 again ends on the same world digest
  (`0xecc5516249044ec6` both times, a 1035-byte state).
- **2D**: Box2D v3 has no state recorder, so the state is every body's transform,
  velocities, sleep and the forces waiting for its next step (and the same character, joint
  and touching extras), put back through the public setters; a body that is where the state
  says is left alone. What cannot come back is the solver's warm-start cache —
  the last step's contact impulses — so a restored run lands **within the solver's
  tolerance, not bit for bit**: within 3.2 cm after 100 frames of a stacked pile, and
  within 6.7e-7 m after 8 frames (a rollback's size), measured. A 2D game that needs
  the same floats goes back the way the next section does.

### Going back a few ticks

A rollback match guesses the other players' input, and when it guessed wrong it goes
back and runs those ticks again (docs/NETWORKING.md → "Rollback"). The physics has to
come back whole: every body that was made or destroyed since, every contact, what the
solver starts its next step from. Five calls do it, in both engines:

```zig
try simulation.startRewinding();       // once: empty from here on, and able to go back
const moment = try simulation.save(&world);   // between two ticks
const whole = simulation.goBack(&moment, &world);    // `world` was put back first
simulation.forget(moment);             // nobody goes back there any more
simulation.stopRewinding();            // the match is over: an ordinary world from its next `reset` on
```

`goBack` answers whether the world's memory came back. A moment in which nothing had stood in it yet
holds none: the world is empty again then, and what is kept beside it starts anew too (a rope's strands).

**To the bit.** From there the world steps to the same floats, contacts and events as one
that never went anywhere (`rewind_tests.zig`: the same story told to two worlds, one of
which hears wrong versions of it first, for up to eight ticks at a time; bodies, joints,
ropes, characters, a car, a doll, water, meshes and height fields; `net/rollback_fall_tests.zig` does it
to characters that are rocked, shot down, lifted and on their way up).

- **3D**: Jolt cannot save which bodies there are, so its whole world is saved as memory.
  All it allocates, and the tables `jolt_world.zig` keeps beside it, come from one block at
  an address that never changes (`util/state_block.zig`); a save copies the part in use and
  going back copies it over. Memory is handed out blank, so a field Jolt never set is the
  same in both runs.
- **2D**: Box2D 3.2 writes and reads a snapshot of its own (`b2World_Snapshot`); our tables
  beside it are in a block like the one above.
- **What came from files stays outside**, once and for all moments: the triangles of a mesh,
  a height field's samples, a tile map. They are kept until the match is over, and going back
  only puts right how many bodies use each (`jolt_hold.zig`); after it, ground that is built anew lets
  go of what stood there before, as in any other game.
- **Ground that stands only under what moves** (a planet's chunks, what grows solid) is made and let
  go of all the time, so its shapes are not kept like that. They are outside the block too, and a save
  keeps the ones its bodies stand on for as long as there is that save (`Hold.keepPiece`).
- **A budget**: 64 MB for the block (16 in the browser). A world that outgrows it steps on
  as before, but no tick of it can be saved whole any more (`outgrown`): the match plays on,
  its guesses stand, and `net_status` says why.

A save of a small match in 3D (34 bodies, the world and the scripts with them) is 0.4 MB and takes
0.2 ms, and going back 0.3 ms at most (a release build); 0.3 MB of it is what an empty Jolt world
holds. With 60 people on the ground in one heap it is 3.5 MB and 1 ms, with 150 of them 8.4 MB and
2.3 ms. In 2D a match with 200 bodies is 0.5 MB and takes 0.3 ms. A world nobody asks to go back uses
none of this: it allocates from Jolt's ordinary heap and costs nothing more.

- **Room for contacts costs nothing until something touches.** Such a world has the same room as any
  other, and a save leaves out what is empty of the tables the contacts stand in
  (`JoltWorld.idleRoom`, `StateBlock.saveWithout`): 8 MB of them in a quiet match. Jolt fills
  those from the front and writes an entry before it reads it, so nothing depends on what stands in the
  rest. A contact that is there takes 120 to 230 bytes of a save.

### A trial

`restoreState` needs the bodies the state was saved with. A chunk of the agent's Lua that
fails is taken back (docs/SCRIPTING.md → "The agent's Lua"), and two calls change which
bodies there are at once, not in the next `sync`: `break_now` gives the pieces bodies and
takes the broken thing's, and a dig in a stopped game does the same with the ground below the
camera (while it plays, the next step has the new ground stand). A body once destroyed
cannot be made again as it was: its joints went with it, and what the solver knew of the
things resting on it.

So the chunk runs in a **trial** (`jolt_trial.zig`, `box2d_trial.zig`). After `beginTrial`
no body is destroyed: one that goes is set aside, out of the simulation and of every query,
with its joints still on it, and one that is made is written down. `keepTrial` then destroys
what was set aside, and `undoTrial` goes back over the changes, last one first: the bodies are
the ones the state names, and the next one made has the id it would have had. A trial lasts for
one chunk. A `sync`, a `reset` or a new height map ends it, and what it changed stands. Outside
a trial `break_now` is a whole `sync`, as in a game. The pieces of a chunk that ended well start at
the same speeds as in a game, but their bodies have other ids, which the solver goes by, so they
fly nearly alike; in 2D, where they are boxes that overlap, not even that.

What is set aside keeps its place among Jolt's 4,096 bodies. So a chunk that digs the same land
again and again sets a piece of the ground aside once, as it was before the chunk; what the
chunk itself made there gives its place to what comes next. When there is no place left for a
body all the same (a chunk that breaks a thing in a scene that is nearly full), the
trial ends there and what it changed stands. If such a chunk fails, the scene goes back and the
next step gives the broken thing its body anew, but no body has the speed it
had: the answer says `"not_taken_back": ["the bodies' speeds"]`.

- **3D**: aside is out of the broad phase, and a run that goes on after `undoTrial` and
  `restoreState` is the run in which nothing was tried, **bit for bit**.
- **2D**: aside is a body that no query finds; Box2D itself is not told, for it ends the contacts
  of a body it switches off, and what had rested on it would land anew. So a run that goes on is
  the run in which nothing was tried, within a millimetre after ninety steps.

`trial_tests.zig` runs a twin that never had the trial beside each engine;
`ops/lua_take_back_twin_tests.zig` does it with whole games, each call alone and in random mixes.

### Active ragdolls

On a skinned character with a `Ragdoll` the same component makes it
[stand by its own strength](#standing-by-its-own-strength), playing its clips. This is about
the doll of boxes:

`ActiveRagdoll` on a ragdoll's root (`make_ragdoll`'s entity, or any entity whose
children are jointed bodies) turns every joint under it into a torque-limited position
motor chasing a pose — the standing pose the doll was built in unless something sets
another — and runs a balance controller (`physics/active_ragdoll.zig`, pure) that holds
the pelvis over the feet and upright. `strength` (0 limp … 2 stiff), `max_torque`,
`frequency` and `balance` (0 off … 2 planted) are sliders in the drawer; `limp` drops it
all (an ordinary ragdoll) until it is switched off again, when the doll stands back up.
A cone's target reaches Jolt through `SetTargetOrientationBS`, a hinge's as an angle
(`JPC_ZG_Joint_DriveToPose`).

**A pose** is live state, never saved, by the part's name: a number is a hinge's angle
in degrees (an elbow, a knee), three numbers a cone's rotation about the part's own axes
(a shoulder, a hip, the spine, the neck), `{angle | degrees, strength}` either with a
per-joint strength, and `null` (or `false` in Lua) puts the part back to the rest pose.
`physics/ragdoll_pose.zig` is the one place a name becomes a target; an unknown part or a
bad entry changes nothing.

Measured (gate): standing 10 s the pelvis stays within [0.978, 1.020] of 1.020 and the
feet do not move (0.000 m); shoved 150 N s it is pushed 14.9 cm off its feet and is back
over them, head at 1.62, five seconds later; after an 80 N s shove it stands where it
recovered for the next 10 s (0.000 m); limp, its head falls to 0.11; recovered it stands
with the pelvis at 0.959 and the head at 1.61.

⚠ **The upright torque's damping is capped by the part's own inertia**
(`active_ragdoll.dampingLimit`: half of what would stop its spin dead in one step). The
torque is added once a step from the spin at its start, and at 10 per kilogram a pelvis
(10.9 kg, 0.065 kg m²) was turned back 28 times its spin every 1/60 s: the doll shook,
and walked on the shaking — 0.97 m in 10 s standing still, 2 m in the 10 s after a
shove, found by the live check (a doll skated off the edge of the level). Held still, a
doll is a balanced stack that stays standing on locked knees when its motors go, so
**going limp tips the chest forward** at 0.15 m/s (`jolt_ragdolls.buckle`).

**Doors**: the `ragdoll_pose` op and MCP tool (`entity`, `strength`, `balance`, `limp`,
`pose`; adds the `ActiveRagdoll` when the root has none), `/ragdoll_pose <entity>
[pose-json] [--strength S] [--balance B] [--limp|--recover]` in the chat, `zigame scene
<dir> pose <id> [pose-json] [--strength S] [--balance B] [--limp|--recover]` (saves the
dials; a CLI process runs no game, so it checks a pose and says it was not kept), and
`zigame.ragdoll.set_pose(root, {ForearmLeft = 90, UpperArmRight = {0, 60, 0}})`,
`.strength(root, s)`, `.balance(root, b)`, `.limp(root, bool)` in a script
(docs/SCRIPTING.md → "Physics"). While playing, a dial `ragdoll_pose` turns is the
running game's and Stop puts it back, like any change made while playing.

### Grabbing

`Grab` on a ragdoll's hand: while `grab` is on, the first thing the hand touches — or
`target`, when one is named — is welded to it by a fixed constraint that snaps past
`break_force` newtons (0 never lets go); off lets go. With an `ActiveRagdoll` on the root
and `reach` on, the shoulder and elbow motors are aimed at `target` first (two-bone IK,
`active_ragdoll.reach`), so a script that names a crate and sets `grab` sees the hand go
to it and close on it. `held` and `holding` say what it has (runtime). Measured (gate): a
1 kg box dropped against a standing doll's hand falls to the floor without a `Grab`; with
one the hand closes on it at the first touch and holds it 0.79 m up; a 60 N s yank past a
400 N `break_force` tears it loose and it falls. 3D only: the grip is a Jolt constraint.

### Destruction

`Breakable` on a body whose `pieces` names a **pre-fractured glTF** — one node per
fragment, the nodes where the whole thing was (the Blender pipeline makes them;
`fixtures.fracturedBoxGlb` cuts a box into Voronoi pieces for tests, and `zig build
fixtures` writes one as `wall.glb`). A contact whose impulse reaches `threshold`
newton-seconds swaps the body and mesh for one dynamic convex body per node, each
drawing its node (`assets/wall.glb#Piece3`) with `piece_mass`, carrying the intact
body's velocity plus `scatter` of the hit, and despawning after `despawn_after` seconds
(a `Lifetime`; 0 keeps them); `broke` fires once for the reaction rows, and the entity
stays for its reactions and scripts. Measured in both engines: 4 kg at 2 m/s (8 N s)
leaves a 20 N s wall whole; at 12 m/s it breaks on frame 13 at 47.4 N s (3D) / 47.5 (2D)
into six bodies, gone 1.5 s later.

The pieces are measured with the file's **import settings** applied (docs/ASSETS.md →
"Import settings"), so a wall modelled in centimetres or with z up breaks the size and the
way round it is drawn, and a changed file or `.import.json` is read again by the next break.
Leave `merge` off on a pieces file: merging joins its nodes, so the thing breaks as one
piece, and the log says which setting did it.

**Doors**: `break_now` (op, MCP tool, `/break_now <entity>`, `zigame scene <dir> break
<id>`) shatters one whatever hit it. While playing the pieces are the game's and Stop
puts the wall back; **stopped, it is an edit**: the pieces are the scene's rubble for
good (no `Lifetime`) and the entity stops being a `Breakable` — `broken` is not saved, so
one left there would shatter into a second set of pieces the next time the scene was
opened.

### Ropes and cables

`Rope` on the hook (a crane arm, a post): when Play starts, `physics/ropes.zig` builds
`segments` capsule links from `anchor` toward `target` as ordinary runtime entities
(`Transform`, `RigidBody`, `Collider`, `Joint`, a `MeshRenderer` tube of `radius`), joined
end to end by point joints (springy distance joints when `stiffness` asks), and gives the
target a point joint to the last link (only when it has no `Joint` of its own). `length`
is live: shorten it and the links nearest the anchor wind in at `winch_speed`, lengthen it
and they pay out; the first link out hangs on a distance joint holding the fractional
slack. A winch stalls while the chain lags behind it. The links are never saved and are
gone at Stop.

Two things made a rope hold: every link's constraint asks Jolt for 32 velocity and 16
position iterations (a hidden `ropes.Link` marker the joint builder reads; two `u32`s
added to `JPC_ZG_JointDesc`, now 116 bytes), and a distance joint's range changes in
place in both engines (`JPC_ZG_Joint_SetDistance`, `b2DistanceJoint_SetLengthRange`)
instead of rebuilding the constraint — a winch rebuilt it every frame and lost its warm
start. Measured (3D): a 5 kg crate on a 3 m, 8-link, 1 kg rope hangs at 2.979 below a
hook at 6, swings with a 3.452 s period (a pendulum's 2π√(L/g) is 3.475 s), and winched
to 2 m settles at 3.970.

### Impact audio

`ImpactSound` on a body: a contact whose impulse reaches `threshold` plays one clip at
the contact point on `bus` — the clip from a `pairs` row naming the other body's
`material` (either body's table may hold the row), else the body's own `clip`. The
volume rises from 15 % toward `volume` and the pitch falls from `pitch_high` toward
`pitch_low` as the impulse nears `max_impulse`, and a `cooldown` per body keeps one hit
from sounding twice; when both bodies have one, the hit still plays once. It goes
through the Session's own `play_sound`, so a headless host mixes it silently.

`CollisionEvent.impulse` is how hard a pair met, newton-seconds: in 2D Box2D's own
accumulated normal impulse; in 3D, where Jolt reports a contact before solving it, the
impulse that stops the approach (the closing speed along the normal times the pair's
reduced mass). Measured in both engines: dropped from 0.5 m volume 0.279 and pitch 1.105,
from 3 m volume 0.470 and pitch 1.037, one play each. ⚠ **A rebound is a hit**: a 2 kg
ball dropped 1.25 m with `restitution` 0 lands at 10.0 N s and — pushed back out of the
floor it sank into during the step — lands again 0.3 s later at 3.0 N s; with a 0.5 N s
threshold that is two plays, with 4 N s one (`physics_kit_ops_tests.zig`).

### Over the network (state sync)

A physics game is networked in **state sync** (docs/NETWORKING.md → "State sync"): the host
simulates every body and sends `Replicated` ones' transforms and velocities. On a client the
kit's parts follow the authority rule: an `ActiveRagdoll` and a `Grab` are removed from every
ragdoll that is not the client's own (the host drives them; the parts are drawn), a replicated
dynamic body is a kinematic **trigger** (moved where the snapshots say, pushing nothing), a
`Breakable` breaks only when the host's does (the client then shatters its own copy — the
pieces are the client's, not replicated), a `Rope` is the client's own chain that follows the
replicated `Rope.length` and `Rope.enabled`, and `ImpactSound` plays from the client's own
contacts. The client's own ragdoll is simulated with the full kit and corrected by
`PhysicsWorld.shiftBody` — moving every part by the same step, keeping rotation and velocity
(both engines) — never by a velocity: friction takes part of a velocity during the step, and
Knockabout's corrections were 43 cm that way instead of 3 (`net/gate26_tests.zig`).

A skinned character with a `Ragdoll` falls, lies and gets up as the host's does, in the same
place, on every machine: docs/NETWORKING.md → "Characters that fall".

## Where physics runs in a frame

`ops.Session.tickSystems` — only while playing, or one frame per `step`:

0. **the movers that move things** (`Mover` in `waypoints`, `oscillate` and `rotate`
   mode; `components.behaviours.beforePhysics`), so this frame's step moves a lift's
   body — and carries its riders — to where the lift is drawn this frame
   ([Moving platforms](#moving-platforms)).
1. **`physics.sync`** — the ECS is the truth. Component edits from the previous frame
   (a script's, the inspector's, an MCP `set_component`) reach the bodies here.
2. **`physics.step(dt)`** — **characters move first**, then the solver runs. That
   order is what makes a coin fire in the same frame it is touched: a character's
   probe is already where the character ended up when the broad phase looks for
   pairs.
3. **`physics.writeBack`** — simulated positions and rotations land on `Transform`,
   for **dynamic bodies and characters only**.
4. **collision events → the script bus**, so a contact and the reaction to it happen
   in the same frame. The [physics kit](#the-physics-kit) wraps steps 1–4: its ropes
   lay out their links before `sync`, and after the events its impacts play and its
   breakables shatter.
5. **the behaviours** (`components/behaviours.zig`): `Timer`, `Lifetime`, `Trigger`
   and `Collectible` emit onto the event bus, the `Reactions` rows drain it, and what
   died or was taken is removed afterwards — so a `death` row still finds the entity
   it is about (docs/ARCHITECTURE.md → "The tick order").
6. **scripts `on_update(self, dt)`** — game logic reads `Transform`s that are already
   current for this frame; whatever it writes (a velocity, an impulse, a component
   edit) is picked up by step 1 of the *next* frame.
7. **bound `Label`s resolve** (`{coins}` → the variable), after the scripts, so a
   number a script just wrote is on screen in the same frame.
8. **`Spinner`** last, so a data-only animation always beats physics on the entity it
   is on.

Why this order and not scripts-first: with a fixed timestep, a frame reads the world
the solver just produced. A script that sets a velocity is asking for it to apply
*from now on*, which is exactly one `sync` away.

**Retuning versus rebuilding.** `mass`, `restitution`, `friction`, both damping values
and `gravity_scale` are re-applied on every `sync`, so editing them mid-play takes
effect on the next frame without disturbing the body. Changing `motion`, the shape,
its dimensions, `offset`, `lock_rotation` or `is_trigger` rebuilds the body from
scratch — it keeps its `Transform` but loses its velocity.

**A destroyed id handed out again is a new body.** The free list gives a destroyed
entity's id to the next spawn, often in the same frame (a script that swaps a crate for its
pieces, an agent's `edit_entities` list). Before it syncs, the physics world drops every
body and character whose id was born after its last sync (`World.bornAfter`), with the
joints, vehicle and contacts that held it, so the new entity starts where its `Transform`
says, at rest, and never takes the old one's place and speed. The audio engine does the
same for its sounds and music.

A `CharacterBody` is rebuilt only when its capsule (`radius`, `height`) changes;
slope, step height, gravity and mass are re-read every step. Writing a *different*
position to a character's `Transform` than the one physics last wrote is understood
as a teleport (a respawn, a checkpoint) and moves the solver; the character's own
motion is not, or it would fight itself.

**Lifecycle.** The physics world is created in `Session.open` and lives as long as the
session — but Jolt's own heap does not belong to the session (see
[Memory](#memory-who-allocates-what)). **Stop** and **every scene load** reset it: all
bodies are dropped, the engine's own simulation (Jolt's `PhysicsSystem`, the Box2D
world) is replaced by a new one, and the next tick's `sync` rebuilds the bodies from
the restored scene — so the Play after a Stop is the same run as the first
([A reset world is a fresh world](#a-reset-world-is-a-fresh-world)). While stopped nothing
simulates. `step(n)` advances physics along with everything else.

If Jolt cannot start, the session still opens, edits and renders — one warning is
logged and `RigidBody` components are inert. That is the same contract the Lua runtime
has.

## Parented bodies

The ECS stores **local** transforms and the solver works in **world** space, so both
backends translate at the boundary (`scene/world_matrices.zig`, docs/RENDERING.md →
"Hierarchy"):

- **`sync` reads the world transform.** A body is created and moved to
  `world_matrices.transformOf(world, entity)`, so a crate inside a grouping entity collides
  where it is *drawn*. An entity with no `Transform` of its own still gets no body — that
  gate is unchanged — but one that has a `Transform` and a parent is now placed correctly.
- **`writeBack` writes the local transform.** The simulated world position and rotation go
  through `world_matrices.localOf(world, entity, wanted)`, which re-bases them under the
  entity's parent. An entity with **no** parent gets its world transform back untouched, so
  the common case is byte-identical to before. `scale` is never written: only the two lanes
  the solver owns.

What that buys, per motion type:

| Under a parent | Behaviour |
| --- | --- |
| **static** | Exact. The body is where the entity is drawn; moving the parent moves the body on the next `sync`. |
| **kinematic** | Exact, and the parent is a perfectly good way to drive it: `moveTo` teleports the body onto the composed world transform every frame. |
| **dynamic** | The solver owns the world position. A **still** parent is exact (the body spawns and teleports correctly, and the write-back stays in the parent's frame). A **moving** parent is **undefined**. |
| **`CharacterBody`** | Same as dynamic: the character solver owns the position. |

**The rule for a dynamic body under a moving parent.** The solver and the parent would each
be authoritative over the same position, and there is no correct answer — so the engine
picks the one that keeps the scene running and *says so*: the **solver wins**, the parent's
motion is ignored, and the world logs

```
entity 7: a dynamic body under a MOVING parent is undefined; the solver owns its
world position and the parent motion is ignored (docs/PHYSICS.md)
```

once per world, naming the first entity it saw. Refusing to build the body instead would
silently drop it out of a scene that otherwise works, which is worse. Detection is a
per-body comparison of the parent's world origin against the previous `sync`, so grouping
props under a **still** empty — by far the common case — never warns.

If you want a crate that rides a moving platform, make the crate **kinematic** and parent
it, or leave it **dynamic** and unparented and let friction carry it. Both are exact.

## Moving platforms

**A character rides what it stands on**, in both engines, whatever moves it: a `Mover`,
a script writing the body's `Transform`, or the solver (a dynamic box sliding across
the floor). Standing still, it stays on its spot on the platform; walking, it walks
across the platform; jumping, it leaves with the platform's speed.

| | 3D (Jolt) | 2D (Box2D) |
| --- | --- | --- |
| what carries it | Jolt's `CharacterVirtual` ground velocity at the character's position, from the body `sync` just moved (`UpdateGroundVelocity`) | the floor probe's body: its velocity and spin at the feet (`Box2dWorld.carryAt`) |
| a turning platform | carried round the axis exactly (Jolt rotates the point, not along the tangent), and its **facing turns with it** | a platform that tilts carries it round its pivot; it stays upright |
| a lift going down | the character solver sweeps against where the platform IS — the rigid-body step moves it after — so the rider owes the floor its drop, paid after that step (`settleCharacters`, right after `system.update`) | the floor probe compares with where the surface will be at the end of the step |

**The rules:**

- **`move` and `jump` are relative to what the character stands on.** The engine adds
  the ground's motion to every step itself, so a script **never** adds a platform's
  velocity. `zigame.physics.ground(self).velocity` is the
  floor's speed for a script that wants to READ it (an animation, a sound).
- **A jump off a moving platform keeps the platform's velocity** — sideways and up — until
  it lands, as on Mario's lifts and Celeste's: the player is standing in the platform's
  frame, so a jump straight up from a sliding platform lands back on the same spot, and
  a jump from a rising lift rises as high above the lift as a jump from the ground does
  (0.849 m for 4 m/s, still or rising at 1.5 m/s). Walking off the edge keeps it too.
  Landing, the new ground takes over (static ground: none). `jump(speed)` from the ground
  is `speed` above the ground's own vertical speed; in the air it sets the speed in the
  frame the character left with. A teleport (a respawn writing the `Transform`) drops
  the frame.
- **A turntable turns its rider's facing by the same yaw** (the rule chosen: standing
  still on a merry-go-round you keep facing the same way *on* it, as Super Mario 64 does).
  Physics adds the yaw to the entity's `Transform.rotation` — the one time it touches a
  character's rotation — and writes it to `CharacterBody.ground_turn` (radians, runtime
  only); `PlayerController` adds that to the yaw it keeps, and a script that writes its
  own facing every frame adds it too, or it undoes the turn. Only the turn about up: a
  platform that tilts carries the character round but never tips it.
- **Kinematic bodies hold still when their Transform does.** A kinematic body keeps the
  velocity it was moved with, so a lift whose `Mover` waited at a stop sailed one step
  past it, was pulled back the next, and rocked ±3.3 cm (at 2 m/s) every frame of the
  wait, its rider with it. Now a kinematic body whose Transform did not move this frame
  is given zero velocity (both engines), and a teleport too. (A kinematic body is moved by
  velocity toward its Transform: Jolt's `moveKinematic`, Box2D's `SetTargetTransform`.)
  In 2D a kinematic body is built with **no damping**: Box2D damps a kinematic body's velocity as well, which left
  a platform short of its Transform each step while its riders, carried at the velocity
  it was given, walked off it at 1 mm a second.
- **Movers move before physics.** A `Mover` that moves things (`waypoints`,
  `oscillate`, `rotate`) ticks before `sync` (`components.behaviours.beforePhysics`;
  the bus opens for the frame there too, and `behaviours.tick` skips both when it ran — a
  host that never calls it gets the whole phase from `tick`), so the step moves the platform's body to where
  the platform is drawn THIS frame and carries its riders there. When it ran in the
  behaviour phase, after physics, a platform's Transform led its own body by one step:
  every rider was drawn v/60 behind it — hanging 5 cm above a lift falling at 3 m/s,
  sunk as far into a rising one. `look_at` stays after physics, so a turret faces where
  its target is this frame. A platform a **script** moves in `on_update` (scripts run
  after physics) still leads its body by a step: its riders keep their spot (the lead
  is constant at a constant speed) but are drawn v/60 from it while it speeds up or
  slows down. Drive a platform with a `Mover`.
- **Deterministic.** The frame a character moves in is simulation state: saved with it
  (`saveState`; state version 2), so a rollback or a state-sync correction made in
  mid-jump re-simulates the same floats, and the same ride twice is the same digest on
  every frame, in both engines.

A platform is a `Mover` (or a script) on an entity with a **kinematic** `RigidBody` and
a `Collider`. A `static` body is not motion — a static body a script moves is
teleported, and nothing on it is carried.

**Tests:** `src/ops/moving_platform_tests.zig` drives the Session in both engines and
measures the TRANSFORMS (what is drawn) every frame: standing on the run-4 game's Drift
(3 m either way every 7 s), on a platform travelling 24 m one way, on a lift oscillating
2 m at up to 3.1 m/s, on a turntable (position and facing, with and without a
`PlayerController`), on a platform that waits at its stops, on one a script moves and on
a dynamic box sliding across the floor — all within 5 mm, measured 0.00 — a jump
off a moving platform landing on its spot, a jump from a rising lift, walking across a
moving platform, and the same ride and jump twice to the same digest on every frame.
`src/physics/moving_platform_tests.zig` adds the 2D platform that tilts and a ride saved
in mid-jump and restored; `scripting/bindings_tests.zig` the `velocity` Lua reads.
Before the fix the Session tests failed with a sideways drift of 8.8 cm (3D, the
one-step lead), 15 cm on the lift, the facing 180° off on the turntable, the jump from a
rising lift 0.34 m instead of 0.85, ±3.3 cm of rocking at a stop — and in 2D no carry at
all (4.1 m off a sliding box).

## Collision events

Contacts arrive on the existing script event bus:

```lua
function on_start(self)
  zigame.on("collision", function(e)
    if e.began then
      zigame.log("hit", tostring(e.a), tostring(e.b), e.normal.y)
    end
  end)
end
```

The payload:

| Key | Type | Meaning |
| --- | --- | --- |
| `a`, `b` | entity handles | the two entities |
| `began` | boolean | `true` when the contact starts, `false` when it ends |
| `point` | `{x, y, z}` | world-space contact point |
| `normal` | `{x, y, z}` | contact normal |

An **ended** contact (`began == false`) has no `point` or `normal` — the contact no
longer exists — so both read as zero. A contact that persists across frames fires
once at the start and once at the end, never in between.

Triggers (`is_trigger = true`) report contacts exactly like solid bodies but push
nothing, which is what a pickup, a checkpoint or a kill volume wants — and they
report **characters** too, so a coin is a trigger plus three lines of Lua.

⚠ **A dynamic body that comes to rest falls asleep after about a second, and Jolt
reports its contacts as ended when it does.** So a crate sitting on the floor fires
`began` on landing and `began == false` a second later without having moved. Sensors
and characters never sleep, so a pickup, a kill volume and a standing player are
never affected; this only bites a script that counts contacts between two solid
bodies.

**A character that falls is one thing all the while** (`jolt_touches.zig`). Its capsule goes and
sixteen parts come, and back again as it gets up, but a zone it fell in never hears that it left
and came: `began` once, with the first of it that touches, and `began == false` once, when none
of it does any more. It touches on while it sleeps, unlike a crate, so a kill volume or a counter
has it for as long as it lies there. A character without a capsule is in a zone only while it lies.

### `overlaps`

`zigame.physics.overlaps(a, b)` answers the same question a `collision` event carries,
for a script that would rather ask than remember:

```lua
if zigame.physics.overlaps(self.id, zigame.world.find("Lava")) then
  zigame.emit("player:hurt", { amount = 10 })
end
```

It is the set of contacts you were told about minus the ones you were told ended, so
it inherits the rules above: a crate that sleeps overlaps nothing, one who lies still
does. The question is symmetric: `overlaps(a, b)` and
`overlaps(b, a)` are the same.

## Queries

Four questions the engine asks the simulation, each a ray through Jolt's narrow phase with
its own filter (Box2D answers the same ones in its plane, except the last):

| Query | Hits | Asked by |
| --- | --- | --- |
| `PhysicsWorld.raycast` | anything, characters included | `zigame.physics.raycast` |
| `raycastWorld` | anything but a character or its probe | foot IK's ground ray |
| `lineBlocked` | anything solid but the two ends and every sensor | audio occlusion |
| `castStatic` | **static, solid bodies only**, minus a list of entities and anything thinner than `min_width` on both x and z | `FollowCamera.pull_in` |

**`castStatic`** (`types.StaticCast`) answers the share of the way from `from` to `to` at
which the first wall stands, or null. A trigger, a character's probe and anything that moves
— dynamic or kinematic — never count: a crate rolling past must not shove the camera, and a
moving platform under the player is not a wall. `ignore` names what the line passes through
(the camera's target and everything under it, the camera itself); `min_width` passes through
posts and trunks, a body whose world box is narrower than it on both x and z
(`body.getWorldSpaceBounds`), and each thing that grows by its own width
([What grows, solid](#what-grows-solid)). The ground of a planet, a volume and a terrain counts,
wherever it is. **2D answers null** — no camera line stands in Box2D's plane, and a `FollowCamera`
over a 2D game never pulls in.

`FollowCamera.pull_in` (`components/follow_camera.zig`, on by default for `third_person` and
`free`) asks through the `reactions.Physics.cast_static` hook, every frame, about two spots:
where the camera **wants** to be (the target plus the offset and look-ahead) and where it is
**going** this frame (one damped step toward it; one spot when the two agree). Toward each it
casts five lines — to the spot and to four points `pull_in_radius` around it, square to the
line (the camera's own size), each starting that radius out from the target so it never
starts inside the floor — and keeps the camera no farther from the target than the nearest
hit less the radius. Both spots, because each misses walls the other sees: a soft camera
(damping 5.5) pulled in front of a wall a metre short of its spot steps toward that spot by
less than its own size, so the line to the next step falls short of the wall, the hold ran out
and the camera pumped 17 cm in and out every half second until the destination's line was
cast too; and a camera still swinging round after its target crosses walls the line to its
destination never meets. It snaps in (a lens is never behind a wall), holds while any line
hits and 0.4 s after (a fence's gaps never make it jitter), then lets the damping ease it back
out. With `fade_occluders` on, `min_width` is 1 m: posts and tree trunks are faded rather than
pulled in for (docs/RENDERING.md → "Fading what is in the way"). ⚠ Never judge the hold on the
damped step alone — that is the pumping above. A host that hands no `cast_static` hook never
pulls in. It moves the camera's `Transform`, so it is the game's state — in the digest, the
replay and the rollback save: same rays, same floats, the same digest on every
machine and in every replay (`ops/follow_camera_pull_in_tests.zig` against a real wall;
`components/follow_camera_tests.zig` holds the contract — the presets, the ignore list —
against a stand-in).

## The Lua surface

Eleven calls (and `velocity`, a second name for `get_velocity`), under `zigame.physics`. Everything else about a body is component data and
already works through `self:get("RigidBody")` / `self:set("Collider", …)` — no
per-component binding code exists, and none is needed.

| Call | Returns |
| --- | --- |
| `zigame.physics.apply_impulse(entity, {x, y, z})` | `true` if it reached a dynamic body or a character |
| `zigame.physics.set_velocity(entity, {x, y, z})` | `true` if it reached a dynamic body or a character |
| `zigame.physics.get_velocity(entity)` | `{x, y, z}` or `nil` |
| `zigame.physics.velocity(entity)` | the same call under the name a character wants |
| `zigame.physics.raycast(origin, direction, max_distance)` | `{entity, point, normal, distance}` or `nil`; on a character that can fall also `{ragdoll, part, bone, region}` |
| `zigame.physics.move(entity, {x, y, z})` | `true` if it reached a `CharacterBody` |
| `zigame.physics.jump(entity, speed)` | `true` if it reached a `CharacterBody` |
| `zigame.physics.is_grounded(entity)` | `true`/`false`, or `nil` for something that is not a character |
| `zigame.physics.ground(entity)` | `{grounded, entity, normal, velocity}` — what it is standing on and how fast that moves under its feet (already carried; [Moving platforms](#moving-platforms)), or `nil` for something that is not a character |
| `zigame.physics.overlaps(a, b)` | `true` while the two are touching |
| `zigame.physics.joint(entity)` | `{value, broken}` — a joint's angle (degrees) or position/length (metres) and whether it snapped, or `nil` without a `Joint` |
| `zigame.physics.vehicle(entity)` | `{speed, rpm, gear, wheels_down}` — a car's gauges, or `nil` without a `Vehicle` |

Impulses are in newton-seconds: on a 1 kg body, `{x = 0, y = 5, z = 0}` adds 5 m/s
upward. Velocities are m/s. `raycast`'s `direction` need not be normalised,
`max_distance` is metres and defaults to 1000, and the ray wakes nothing.

Vectors accept `{x = …, y = …, z = …}`, `{1, 2, 3}` or three loose numbers, and come
back carrying both spellings — the same convention as vector component fields.

### Driving a character

`move` sets the **horizontal** speed the character walks at from the next step on;
the vertical part is gravity and `jump`, so the y of the vector is ignored. It is
**sticky** — it holds until the next `move` — so a script sets it from input every
frame and a zero stops the character. It is relative to what the character stands
on: on a moving platform a zero stands still ON it, and the engine adds the
platform's motion itself — never add it in the script
([Moving platforms](#moving-platforms)).

`jump` **sets** the upward speed rather than adding to it, so a jump out of a fall is
the same jump as one from standing, and it does not check the ground itself. That is
deliberate: gating on `is_grounded` gives a single jump, not gating gives a double
one, and the rule belongs to the game.

A whole platformer player:

```lua
function on_update(self, dt)
  local h = zigame.input.axis("Horizontal")
  zigame.physics.move(self.id, { x = h * 6, y = 0, z = 0 })
  if zigame.input.pressed("Space") and zigame.physics.is_grounded(self.id) then
    zigame.physics.jump(self.id, 7)
  end
end
```

Six metres a second sideways, seven metres a second up — about 2.5 m of jump under
the default gravity.

**Crouching with a `PlayerController`** needs an action and nothing else. Give the
project's input map a `crouch` action (`zigame input . set crouch --keys C`) and
every controller crouches while it is held, at `crouch_speed` (3 m/s), and in the
`first_person` preset lowers a child camera with the top of the capsule. Until the project
has that action the controller never touches `CharacterBody.crouch`, so a game made before
this, and one whose script decides who is down, play as they did. Another name goes in
`crouch_action`; a button that toggles is a script's, with `crouch_action` left empty:

```lua
function on_update(self, dt)
  if zigame.input.pressed("sneak") then
    self.state.down = not self.state.down
    zigame.physics.crouch(self.id, self.state.down)
  end
end
```

Jumping is allowed while crouched; a game that does not want it clears the controller's
`jump_action` or asks `is_crouched` first.

A jump for a *dynamic* body (no `CharacterBody`), where the ground check is yours:

```lua
function on_update(self, dt)
  if zigame.input.pressed("space") then
    local ground = zigame.physics.raycast(
      self:get("Transform").position, { x = 0, y = -1, z = 0 }, 0.6)
    if ground then
      zigame.physics.apply_impulse(self, { x = 0, y = 5, z = 0 })
    end
  end
end
```

## Determinism

Jolt is built with `JPH_CROSS_PLATFORM_DETERMINISTIC` (the vendored package's
default) **and `-ffp-contract=off`** — the flag Jolt's own CMake adds for that mode, and
the half of it a define cannot give: without it clang fuses `a * b + c` into one FMA on
any CPU that has one (a native build targets the host's), so a machine with FMA and one
without — or the browser build, wasm32 having none — step the same scene to different
floats. That is how it was found: the top-down template's digests on the web parted
from native at frame 151 of 601; with the flag they agree on every frame
(docs/WEB.md → "Jolt on the web"). Its job system runs with **zero worker threads**
(the web build: Jolt's single-threaded job system, the same results): every contact callback
executes on the thread that called `step`, which is the thread that owns the ECS. So

- the same scene stepped the same number of times produces the same floats on every
  platform — the tests assert exact resting heights because of this;
- contact callbacks need no locking, and `docs/ARCHITECTURE.md`'s "the ECS is
  single-threaded and lock-free by construction" stays true.

The cost is that physics does not use other cores. That is the right trade at this
scale; if a scene ever needs it, the knob is `num_threads` in `globalAcquire`, and
paying for it means making the contact sink thread-safe.

Determinism is *within a build*: it does not survive a Jolt bump, a change to the
step order, or different component values.

**Nothing steps in a map's order.** A hash map walks its entries in an order that hangs on
its history (what came and went, how far it grew), so two characters pushing one crate
would push it in a different order after a spawn and despawn. Both engines step their
characters lowest entity first (`stepCharacters` through `sortCharacters`, a list kept
between frames), and the separation pass takes the lowest 64 characters, not the first 64
the map hands over (`orderedCharacters`). Tests: `review_phys_p7_*`.

**Pinned across platforms**: `src/physics/cross_platform_tests.zig` steps a
pendulum, a limited hinge, a float in a current and a car on the throttle for 240
frames in each engine and hashes every final position and rotation bit for bit
against a PINNED value — and the same test runs as wasm32 under Node
(`zig build web-test`, `build.zig` → `web_jolt_test_filters`). Native Debug, native
ReleaseFast and the browser build all land on `0xe6953ecdb87bcd6c` (3D) and
`0x41fa82d72912f9bd` (2D). The guard is real: with `-ffp-contract=off` taken out of
the native Jolt build the 3D hash became `0x58c9c4af13091ae8` and the test failed. A
Jolt/Box2D bump moves the hash everywhere at once — re-pin from the native run's
message and confirm `web-test` agrees. Characters that fall are pinned there too, step by
step: one that is pushed and swings back into its clip, two that fall over each other, lie
and get up, one that keeps its feet by its own strength, on bodies fitted to them. **What a
step works out itself is additions, multiplications, divisions and roots**, which every
machine rounds alike. How a C library rounds the last bit of `exp`, `sin` or `log10` is its
own business, so a character's step asks none: it takes `math/steady.zig` and `zmath`'s
sines. (Linux's and the browser's agreed on each of 20,000 numbers; no other was tried.)

### A reset world is a fresh world

Stop and every scene load `reset` the world, and **the Play after it must step exactly
like the first**: the editor's Record button does a Stop-then-Play before it records
(docs/TESTING.md → "Frame numbering, and what Stop resets"), and the `replay` op checks
the file in a second Session whose world is new. An emptied engine is not a new one, and
until 2026-09-26 an emptied engine is all `reset` made:

- **Jolt** hands a destroyed body's index out again last-in first-out, with its sequence
  number bumped, so the same scene rebuilt got different `BodyID`s — and Jolt breaks
  ties by them: contact constraints are sorted by a hash of the two ids, and a
  `CharacterVirtual` sorts its contacts by id. The broad phase's node pool, the contact
  cache and the last step's `dt` (the warm-start ratio) survived too.
- **Box2D** reuses body ids from its free list the same way, and the world kept the
  joints' shapeless ground body, which a fresh world makes only when the first joint asks.
- **The world's own maps** were cleared rather than freed, and a hash map's iteration
  order depends on its capacity, so after a bigger scene every pass that walks one — the
  sweep that removes bodies, the characters' step (two characters pushing one crate add
  their impulses in that order), joints snapping — can run in a different order than in a
  fresh world. The first two are shown to matter (the churn test below).

Measured: a ball on a small tile map rested at 0.39999962 in two fresh worlds and
0.3999965 after a reset; a scene of a
pile, three characters, two joints, a car, a pool and a tile map parted from a fresh world
at frame 8 in both engines; and a recording of the second Play made the editor's way
failed `replay` at frame 9, in both.

So `reset` now **replaces the simulation** — a new `PhysicsSystem` over the same three
filter objects and contact sink (made before the old one is destroyed, so running out of
memory costs only this guarantee, with one warning), a new `b2World` with the same gravity
and contact filter — and frees the maps, keeping only configuration (gravity, the layer
matrix) and content (the glTF and tile-map caches, whose shapes are the same bytes either
way). `destroy` does not build a system to throw away: both start from `dropEverything`.
A reset costs that new system — 0.37 ms in Debug and 0.08 ms in ReleaseFast for Jolt
(sized for `max_bodies`, 4096), 14 µs and 7 µs for Box2D — once per Stop or scene load.

**Tests**: `src/physics/reset_tests.zig` steps that scene in a fresh world and in one
that ran it (losing a box on the way) and was reset, comparing the world digest on every
one of 240 frames in both engines — and again after a scene a hundred bodies bigger,
with three boxes removed in one frame and three balls dropped the next.
`src/ops/physics_reset_tests.zig` is the Session: Play with input, Stop, Play again with
the recorder on and a digest row before every frame, then `replay` — which agrees on all
240, in both engines — and the same for `restart_from_checkpoint` called mid-game (a scene
load under a running game; before the fix its recording parted at frame 9 too;
`play_from_here` is a Stop and a Play plus a camera move, the first case). Each half of
the fix is load-bearing: keeping the old system parts at frame 8 (both engines), keeping
the maps parts the churn run at frame 79 (Jolt) and 80 (Box2D).

## Memory: who allocates what

Two heaps, on purpose, and only one of them belongs to the caller.

**The world's Zig side** — the `JoltWorld`/`Box2dWorld` struct, the collision filter
objects, the entity↔body maps, the contact queues — is allocated with the allocator
passed to `PhysicsWorld.create`. That is the Session's allocator, so the engine's own
physics bookkeeping lands on the frame allocation counter (docs/TESTING.md → "What is
counted"), and it is freed when the world is destroyed.

**Jolt's C++ heap** — every shape, body, constraint and broad-phase node, allocated by
`operator new` inside Jolt — is not. `zphy.init` registers **process-global** allocation
hooks, and Jolt reads them on every allocation for as long as any physics system exists.
So they are backed by an allocator this module owns for the lifetime of the process
(`jolt_world.zig` → "Global Jolt state"): in a build with safety checks a
`std.heap.DebugAllocator` that is created once and never destroyed, in a release build the C
library's heap, because the shapes of streamed ground are made on several threads at once
("Streamed terrain chunks") and one lock behind every allocation would have them wait for each
other. `globalAcquire` takes **no allocator argument at all**, so there is no way to offer Jolt one
that can die.

That is not a stylistic preference. The hook used to be whichever allocator created the
*first* world in the process, and since `ops.Session` began wrapping its allocator in a
counting wrapper that lives **inside** the Session, the first world could install a hook
that pointed into a Session. Close that Session while a second one is still simulating —
a long-lived second Session, or a Session closed out of order — and Jolt's next
`operator new` writes through freed memory. `src/physics/physics_tests.zig` reproduces it
exactly: with the old code, `PhysicsWorld.sync` on the surviving world segfaults inside
`JPC_BoxShapeSettings_Create`.

Two things keep it honest:

- `globalAcquire` asserts on every acquire that the registered hook is this module's
  allocator (`globalHeapIs`), so a future edit that hands Jolt a caller's allocator trips
  a debug assertion at world creation rather than a use-after-free hours later.
- The last `globalRelease` — the one that runs `zphy.deinit` — asks the heap for leaks in
  safety builds. Nothing is left to hold Jolt memory at that point, so anything still
  allocated is a leak, and `DebugAllocator.detectLeaks` reports it through `std.log.err`,
  which the test runner counts as a failure. That replaces the leak check we used to get
  for free from `std.testing.allocator` being the hook.

Box2D is not in this story: the 2D backend never calls `b2SetAllocator`, so Box2D's C heap
is plain `malloc` and no allocator of ours is involved.

**A 3D world has places for 4,096 bodies** (`JoltWorld.max_bodies`). The pieces of the ground,
the tiles' and the characters' own count too. A body that finds no place waits, with a warning
that names its entity, and gets one in the first step that has one.

## The layout check

translate-c **silently drops `alignas` on struct fields**, so the translated `JPC_*`
types are the wrong size and the binding's 103 comptime layout asserts all fail —
they compare a correct hand-written Zig struct against a broken translated twin
(`vendor/zphysics/PORTING.md`). The asserts are disabled and replaced by two runtime
checks in `JoltWorld.create`:

`assertJoltLayout()` lets the **C side** populate a `BodyCreationSettings` in a
poisoned, over-sized buffer, then confirms that (a) nothing past
`@sizeOf(BodyCreationSettings)` was touched and (b) each known C++ default landed in
the field our Zig struct says it should. A Jolt bump that resizes or reorders the
struct fails loudly at startup instead of corrupting memory quietly. Jolt's C API has
no size query, so this is the closest thing to one.

`assertCharacterLayout()` does the same for `CharacterVirtualSettings`, which cannot
use the poisoned buffer (Jolt heap-allocates it): it lets the C++ **constructor** fill
in its own documented defaults and checks each one landed where our struct says —
`mass == 70`, `max_strength == 100`, `character_padding == 0.02`, and so on.

⚠ **That check is not theoretical: the vendored binding fails it.** zphysics's
`CharacterVirtualSettings` was written for an older Jolt. 5.3 inserted a
`CharacterID mID` in front of `mMass`, so the binding's `mass` writes the character's
id and its `max_strength` writes the mass — silently, because the *next* field
(`mShapeOffset`) is 16-byte aligned and re-syncs everything after it. It is also
missing `mInnerBodyIDOverride`, which shifts `inner_body_layer`, and its
`create`/`release` `@ptrCast` between the 8- and 16-aligned twins without an
`@alignCast` (a compile error on our pin). `jolt_world.zig` therefore declares
`JPC_CharacterVirtualSettings_Create`/`_Release` itself and writes through a
hand-written `CharacterVirtualSettingsAbi`. **Fixing zphysics is the better home for
this** and is left as a `vendor/` change.

**Rule for anyone touching `vendor/zphysics`:** never let translate-c own the layout of
a struct that crosses the ABI. Hand-write it in Zig with the right `align(…)` and use
the translated type only as a *pointer*.

## The 2D switch

A project that only needs a side view says so once, in `project.json`:

```json
{
  "name": "MyPlatformer",
  "physics": "2d"
}
```

`"3d"` is the default and what a missing key means. Opening a project validates
the spelling, gravity and collision matrix; invalid settings are reported instead
of silently choosing another simulation. `ops.Session.open` builds the world with
`PhysicsWorld.createForProject`, including the saved gravity, collision layers and
the directory a mesh collider or tile map loads from.

The optional top-level `gravity` is `[x, y, z]` in m/s² (default `[0, -9.81, 0]`).
All three values must be finite; Box2D uses X and Y. `/settings` → **Physics** and
`zigame physics <dir> ls|set <json-object>` share `get_physics_settings` and
`set_physics_settings` with the agent. A partial patch such as
`{"mode":"2d","gravity":[0,-3,0]}` preserves other project fields. Apply works
while stopped: prepare the new simulation, save the validated manifest, then swap
it in. Playing and paused previews refuse the change. Failed validation or saves
leave the old file and simulation intact. A hand edit of the file counts at once, or at
Stop while the game plays (docs/PROJECT_FORMAT.md → "Hot reload").

**Why two engines.** Box2D v3 is pure C11, deterministic across platforms by design,
and roughly a tenth of Jolt's API surface for a game that only needs one plane. Jolt
could do 2D by freezing an axis, but every 2D-specific convenience would then be ours
to write; Box2D cannot do 3D at any price.

**Nothing above `src/physics/` changes.** `PhysicsWorld` (`src/physics/world.zig`) is
one type over either engine, so the Session, the Lua bindings and the tests are
written once. The components are engine-agnostic already: the same scene runs on
either engine.

**What carries over unchanged.** `RigidBody` (all three motion types, mass,
restitution, friction, both dampings, gravity scale, locked rotation, triggers),
`Collider` (box, sphere, capsule, plane — the plane's top face is at the entity's y in
both — plus `layer`, `enabled`, `scaled` and `one_way`), `CharacterBody` (ground state
included), the collision-layer matrix, tile colliders, `collision` events with `began`,
`overlaps`, `raycast`,
`apply_impulse`, `set_velocity`, `get_velocity`, `move`, `jump`, `is_grounded`, and
Play/Stop/step.

**Where the two differ.**

| | 3D (Jolt) | 2D (Box2D) |
| --- | --- | --- |
| Plane | all three axes | **XY only**; a body's z is remembered at build time and written back untouched, so depth is yours to use for layering |
| Rotation | full quaternion | the angle about z; other axes are dropped |
| Mass | `RigidBody.mass` directly | a **density** over the shape's area, because Box2D has no direct mass — the result is the mass asked for |
| Contacts | a callback during the step | **polled after** it (`b2World_GetContactEvents`), plus a separate sensor list for triggers |
| Contact point | from the manifold | from the manifold; an `ended` contact carries none, as in 3D |
| Character | Jolt's `CharacterVirtual`: real slide-and-solve, `ExtendedUpdate` stair walking, solver ground state | a kinematic capsule this engine moves itself, with a downward ray for the floor and a forward ray at kerb height for walls |
| `max_slope_deg` | honoured | **honoured** : the floor probe's normal is checked against it, so a surface steeper than the limit is not ground: the character slides down its surface, faster as it goes, and a step up it is not taken |
| `step_height` | climbed by the solver | decides how high the wall probe looks, so a kerb up to that height is walked over and anything taller is a wall |
| Characters vs each other | pushed apart sideways where their heights overlap | pushed apart along the line between their middles, so one above another is pushed up too |
| `mesh` / `convex` colliders | glTF geometry | **no meaning**: a glTF file is 3D, so the collider's `size` is used as a box and the entity is named in a warning |
| Tile colliders | one compound body | one body, one shape per merged run |
| One-way platforms | contact validation | a custom contact filter |

The 2D character is deliberately the simple version: it is a kinematic body, so the
solver never fights it, and with slopes and step-up it is enough for a real
platformer with walls, triggers, moving platforms and one-way ledges.

## Collision layers

What collides with what is a table in `project.json`, said once:

```json
"collision": {
  "layers": ["default", "player", "enemy", "pickup", "ghost"],
  "ignore": [["player", "pickup"], ["enemy", "enemy"], ["ghost", "default"]]
}
```

and a `Collider` (or a `CharacterBody`) names its layer with a **word**:

```json
"Collider": { "shape": "sphere", "radius": 0.4, "layer": "enemy" }
```

The rules, each deliberate:

- **Everything collides with everything until an `ignore` pair says otherwise.**
  A game that has said nothing about layers behaves exactly as it did before
  there were any.
- **`default` is always layer 0**, and is what an empty `layer` means whether or
  not the project lists it.
- **Names, not numbers**, so reordering the list never silently re-tags a level;
  and `zigame check` reports a `layer` no project declares, naming the entity and
  the word, which is the only way a typo here could ever be found.
- At most **16 layers**. That is a `u16` mask per layer, which is what Box2D's
  category bits are.
- Names are unique, valid UTF-8, 1–23 bytes, with no NUL or outer whitespace.
  Ignored pairs must name declared layers (including implicit `default`), with
  no duplicate or reversed duplicate pairs. Invalid manifests refuse to open.
- `/settings` → **Physics** → **Collision layers** edits the symmetric matrix.
  A checked box means the pair collides. Add and remove layers there; `default`
  stays first and cannot be removed. Removing a layer removes its ignored pairs,
  but does not retag scene entities: update their layer names and run `check`.

Both engines read the same table. Jolt packs the layer into its object layer
(`kind * 16 + layer`, three kinds: static, moving, character probe) and consults
the matrix in its pair filter and in every character's own filter; Box2D turns it
into `categoryBits`/`maskBits`. A raycast is **not** filtered by it: a game's
`raycast` asks what is there, and the matrix is about what bodies do to each
other.

## One-way platforms

`Collider.one_way` makes a shape solid from one side only — the classic platform
you jump up through and land on top of:

```json
"Collider": { "shape": "box", "size": [2, 0.1, 2], "one_way": true }
```

`one_way_normal` (default `[0, 1, 0]`, rotated with the entity) is the side you
land on. The rule is the one a player expects rather than the one a physicist
would write: the contact is refused when the other body is **behind** the normal,
and also when it is in front but moving away faster than 5 cm/s — so leaving the
platform never catches on its lip. Two one-way bodies never stop each other.

Jolt decides this in its contact-validation callback; Box2D in a custom contact
filter, which is why a one-way shape is the only one that asks for
`enableCustomFiltering`.

## Tile colliders

A `Tilemap` is the cheapest way to draw a level and the most tedious way to
collide with one. `Tilemap.solid` says which cells stop things:

| `solid` | what is solid |
| --- | --- |
| `none` (default) | nothing — the map is scenery |
| `filled` | every cell that holds a tile at all |
| `range` | every cell whose tile index is `solid_first … solid_last` |

The solid cells are **merged into as few rectangles as they make** — greedily
along a row, then down while the runs line up — and the whole map becomes **one
static body**: a compound shape in Jolt, one body with many shapes in Box2D. A
32 x 32 room with a solid border is 4 boxes rather than 124, and a solid block is
one. `solid_depth` is how thick a cell is on Z (a 2D level wants enough that
nothing tunnels through), and `solid_layer` puts them on a collision layer.

An entity that also carries a `Collider` keeps the collider: an author who wrote
one meant that shape.

**The map file is read the way the renderer reads it** — `decode.decodeTilemap`, the
same reader, parser and limits (`physics/tile_colliders.zig`) — so every map the
renderer draws, up to 4096 × 4096 cells, collides. Until 2026-09-26 the physics read
with a 4 MB ceiling of its own, and a 4096² map with `solid` set got no colliders at all
(`tilemap "assets/big.map" has no colliders (StreamTooLong)`). Memory stays bounded by
the map: the parsed grid (4 bytes a cell, held once per world per file), one byte a cell
while it merges, and at most **512 boxes** per map — a map whose solid cells make more
rectangles than that keeps the first 512 and says so once, with the count
(`tilemap "…": N solid rectangles, only the first 512 collide`). A 4096² floor with a
four-column pit is two boxes, and in Debug the read, parse, merge and 180 steps take
~2 s (`tile_colliders_tests.zig` drops a ball on the floor and one down the pit, in both
engines, and runs it twice for the same digest).

A map's runtime edits (`zigame.tilemap.set`, up to 512) are laid over that byte a cell once per
rebuild, so a map with every edit used merges as fast as one with none: asking the edits per
cell took ~1.7 s in Debug for a 1024² map, and `find_path` and the sprite mesh read them
through `tilemap.PatchLookup`, sorted once (pre-release review, 2026-12).

## Seeing it: the debug draw

"The enemy sometimes falls through the floor" is a question about shapes nobody can
see. The editor's **bug chip**, `zigame screenshot
--debug colliders` and the MCP `screenshot`'s `debug` argument draw them over the
picture, **as the body is built** — `src/debug_draw/builder.zig` follows this file's
rules rather than the author's intent:

| You see | It means |
| --- | --- |
| no lines round the floor at all | it has no `Collider` (and no solid `Tilemap` cells) |
| a grey, dashed floor | a `Collider` with **no body**: no `RigidBody`, `enabled` off, or on an entity a `CharacterBody` owns |
| the floor's lines a different colour from the enemy's usual partner | it is on another **collision layer** — colour is the layer's index in `collision.layers` (`default` is green); check the `ignore` pairs |
| lines beside the mesh, or smaller than it | the `offset`, the `size`, or `scaled` off while the model was scaled up (sizes are never scaled unless `scaled` is on) |
| a sliver of a floor | too thin for a fast body: thicken it, or it tunnels |
| a dimmer outline | a **static** body; full brightness moves |
| an orange cross with a line through it | a `Joint`'s anchor and its axis (a hinge or a slider both ways, a cone with its rim), a dashed line to what it holds; a distance joint is its rope to the far end. **Grey and dashed**: switched off or `broken` |
| orange rings under a car | a `Vehicle`'s wheels where its layout puts them, at the middle of their travel — a ring in the ground or off the body says the numbers, not the model, are wrong |
| a mesh collider drawn as a box | its file could not be read — the body is that box too. So is a `mesh`/`convex` collider whose `mesh` is empty on an entity that draws no model (no `MeshRenderer`, or a primitive): an empty `mesh` takes the entity's own `MeshRenderer` model, drawn and built alike (run 6, 2026-11-13; until then the backends read `Collider.mesh` alone and an empty one was a silent 1 m box) |

A 2D project draws what Box2D has — the XY outline at the entity's depth — so a
`mesh` collider there is its `size` as a rectangle, as the body is. Trigger bodies are
the **triggers** layer, dashed in their layer's colour.

**Contact points** (the `contacts` layer) are every manifold point of the last step:
a red cross and a yellow normal, the normal pointing **out of the static body** (a ball
on a floor has normals pointing up). They come from a fixed buffer each backend fills
— Jolt from its `OnContactAdded`/`OnContactPersisted` callbacks during `step`, Box2D
by reading each body's touching contacts after it — so recording them costs no
allocation (`PhysicsWorld.contactPoints`, at most `max_contact_points` = 512 a step).
Two things differ between the engines: ⚠ **Jolt drops the contacts of a body that
falls asleep** (about a second at rest — the same rule as collision events above), so
a crate resting long enough shows none; Box2D keeps them. Triggers and character
probes make no contact points: they touch, they do not push. A stopped scene has no
bodies and so no contacts.

**Water** (the **triggers** layer): a `Buoyancy` pool is its box dashed in blue and
its surface solid, at the entity's world position as the physics reads it — so a
boat that floats a metre too high is sitting on a surface drawn a metre too high.

**Character probes** (the `probes` layer): the ground probe from the capsule's bottom
sphere down `radius + 0.15 m` past the feet, green while `grounded` and red in the air,
the ground normal, and a dashed ring at `step_height`.

**Ragdoll motors** (the `motors` layer): a green ring facing the camera at every joint an
`ActiveRagdoll` drives — at least 5 px across however far the doll stands, grey and dashed
while it is limp — and, once a step has computed it, a dashed
line from the pelvis to the balance target with a cross there (where the controller is
pulling the pelvis: a cross far from the feet is a doll about to fall); every `Grab`
that holds something draws its grip line to what it holds.

**Navigation** (the `nav_mesh` layer): where agents can walk, where the ground ends, the
links between, and each agent with its way (docs/NAVIGATION.md → "Seeing it").

**Ropes** (the `ropes` layer): each `Rope`'s anchor as a cross, a line along every link
that is out, the winch's slack dashed from the anchor to the first link, and a ring at
the anchor for links wound in. Before Play builds it, a grey cross and a dashed grey line
to where it will hold its target.

## Streamed terrain chunks

A `Planet` or `TerrainVolume` (docs/PROCGEN.md → "Collision") with `collision` on is solid in the 3D
world: its finest chunks, each that holds a surface as one **static mesh body** (a Jolt `MeshShape`
from the chunk's triangles, fewer of them where a cave is flat, in the entity's space, placed at its
world position and rotation, non-moving layer 0), keyed by entity and chunk. A raycast hit on one
names the planet's entity.

**It stands only under what moves, and is found everywhere.** A land has far more chunks than a
physics world has room for bodies. So whoever keeps such ground, `ops/voxel_ground_ops.zig` and, for
what grows on it, `ops/solid_growth_ops.zig`, sets a **ground hook** (`PhysicsWorld.setGroundHook`):

- **`beforeStep`** has the ground stand wherever something may be before the step is over.
  `PhysicsWorld.movers` lists what that is: the characters by entity, each with all that its step may
  touch, then every body that is awake by its number, kinematic ones included, each with the box it is
  in at the speed and the spin it has, a car's wheels included, and how far it goes, or what a joint
  ties it to. A mover the hook marks `held` has no ground yet: it stays as it is through the step,
  whatever pushes it, and goes on after it with the speed it had. A kinematic body goes where it is
  told to all the same.
- **Nothing goes through.** Such ground is a surface with one side: what moves is free of it as soon as
  its middle is under, however many triangles it still touches. A light crate gets there under
  somebody's feet, and so does somebody whose floor is struck away. So after a step the way the middle of
  every mover went is put to `ask` as a line, and that of what only woke within the step
  (`JoltWorld.keepOut`). A body that went in from outside goes along the ground instead, without what took
  it in of its way and of its speed. Where the ground or another body is in its way there, it is back
  where it was before the step, and so is a character. What a joint holds in its place, a door on the
  world or on a post, is stopped where it was: set aside, its hinge would pull it in again in every step.
  What comes out of the ground is let go. A limb of
  one who falls is a body like any other here, but joints hold it: it is put back where it was before the
  step, without its speed into the ground, and its joints bring it along. For a
  character it is the middle of the ball it stands on that counts: what touches a capsule above that
  pushes it aside, never up, and it would be stuck in the ground to the waist. A body whose collider is a
  `mesh` has no inside and falls through, as it does through every mesh.
- **`ask`** answers a query. The bodies answer first, those pieces of ground left out; then the same
  `Question` is put to the pieces on its way, standing or not, and each answers as a body of it would
  there, bit for bit (`physics/ground_question.zig`). Nothing stands up for a question and no body
  gets another number, so a ray, a sound or a click leaves the simulation as it was, also one between
  two ticks: a ray of the agent's `run_lua` finds what a script's finds. `lineBlocked`, the sound's
  occlusion, asks too: a hill shuts a sound out wherever it is.

**No bump from one chunk to the next.** Jolt forgives a body the edges between the triangles of one
mesh and knows nothing of the next mesh's, so whatever rolls or walks over the border of two chunks
is sent up by an edge that is not there. A triangle on the border of a chunk carries a mark that says
which of its corners are on it and how far the ground bends down there (`physics/ground_border.zig`):
a contact on that edge counts only as far as the bend, and the next chunk's own triangles hold the
rest. Over strips of level ground a rolling ball left its height by 9 cm and a walking character by
8 mm; with the marks they stay within 2 mm and 1 mm.

The shape is made apart from its body (`GroundMesh.build`, `physics/jolt_ground_mesh.zig`, on
any thread) and stood up by `setGroundMesh`; `moveStaticMesh` moves a chunk with its entity.
`reset` (Stop, a scene load, a moved origin) drops the bodies and the shapes stand again.
Box2D has no mesh bodies: a 2D project's planet does not collide (one warning). A scaled entity
collides at scale 1 (one warning). Tests: `physics/ground_question_tests.zig`,
`physics/static_mesh_tests.zig`, `physics/ground_border_tests.zig`,
`ops/ground_underfoot_tests.zig`, `ops/voxel_ground_ops_tests.zig`, `ops/procgen_ops_tests.zig`.

## Height maps

A `Terrain` with a `heightmap` (docs/RENDERING.md → "Height maps") is solid over **the whole of
the map, at every sample, from the first tick**: nothing about the ground follows a camera, a body
or what is drawn. So every peer, a replay and the game after a Stop stand on the same ground, a
ray hits a hill kilometres off, and nothing falls through ground still on its way.

It is **one static body with one Jolt `HeightFieldShape` over the whole map**
(`physics/jolt_height_field.zig`), and a raycast hit on it names the terrain's entity. One, not a
body for each piece: where two height fields meet, Jolt treats the edge as sharp from both sides
whatever the ground does there, and a character walking across one on level ground rose 5 mm where
it rises not a micrometre elsewhere. Jolt walks a power of two of blocks a side (with another count
it reads blocks it never wrote), so the map is given as the smallest such square that holds it,
with blocks of 4 to 7 samples and no ground past the map: 8,193 samples become 2,048 blocks of 5.
Each sample is kept in 8 bits between its block's lowest and highest, so the ground a body stands
on is within a 510th of a block's own height of the map's. `zigame.terrain.height` and `normal`
read the map itself.

- **The shape is built once for a map at a size**, on the loader's thread, in the background while
  the game is stopped; the first tick waits for it. Moving the entity or pressing Stop reuses it,
  changing `size`, `height` or the scale builds another. For 8,193 samples it takes about 2.6 s in
  a release build and holds 159 MB by Jolt's own count.
- **The body is made by the tick alone**, one that a screen pauses too (a script that starts behind
  a title finds the ground with a ray), and before any other body of that frame
  (`ops/height_terrain_ops.zig`), so its id does not depend on how long the disk took.
- **Every dynamic body is swept** along its step while a height map or the ground of a planet or a
  volume is in the world, as `ccd` does: it is a surface with nothing under it, and a small fast body
  would be past it in a step.
- **A ball rolls without a hop.** The ground's body has Jolt's enhanced internal edge removal, for
  every body that touches it: a contact just past a triangle's edge takes the triangle's own
  normal. Without it a ball a metre across set rolling at 6 m/s hopped 10 cm crossing a vertex, as
  it still does on a noise `Terrain`'s mesh (an old project rolls as it did). A character has its
  own and never did.
- **It is open where a volume is set into it** (docs/PROCGEN.md → "A volume set into a height map"):
  the shape has no ground in the volume's square, whose chunks stand there in its place. Another
  set of squares is another shape of the whole map, made as for another size. A dig in the volume
  changes only its chunks.
- No `Collider` is needed. A `Planet`'s chunks and a noise `Terrain` are static meshes as before.
- Box2D has no height fields: in a 2D project a map is drawn and is not solid (one warning).

Tests: `physics/height_field_tests.zig`, `ops/height_terrain_ops_tests.zig`,
`ops/terrain_window_ops_tests.zig`.

## Solid copies of a model

`solid` on a `ModelScatter`, and `whole` on a `TerrainScatter` rule that grows a model, make every copy
stop a body. Nothing else is needed: no `Collider`, and no body for each. They stand by the same rules
as "What grows, solid" says below: only squares near something that moves have a body, a ray or an
overlap finds them all, however far off, and agents go round them or over them.

**The shape** is the model's own, made simpler: its corners are joined on a grid of 16 × 16 × 16 over
the model (`physics/scatter_shape.zig`), so a thin or very small part may be gone, and what is hollow
stays so. It is made once for a model, however many copies there are and however each is turned and
sized, mirrored ones too. `trunk` stands a post up the middle, as for a primitive. A model without a
single triangle that has an area stops nothing, and the log names it; what grows beside it does. Neither does a
copy more than 1,000 km from the middle of its file (`places.furthest`), where a body would no longer be
where the copy is drawn.

**The files** are read beside the game (`ops/solid_models.zig`). A window doesn't begin to play before
they are there, and shows the scene meanwhile; a step in the middle of a game that asks for one waits
for it, so what a body meets doesn't follow from how fast a disk is. A file that changes on disk is
another one: the bodies of its copies are made again, and those who slept on them wake.

What a hit names is the entity with the `ModelScatter` or the terrain, not the single copy. A copy
can't be pushed or broken: for that spawn an entity in its place.

A game made with zigame 1.0 keeps to that version's rules, which grew no models: there one with a model
grows nothing until `rules_grow_models` is on (docs/PROJECT_FORMAT.md → "Behaviour").

## What grows, solid

A `TerrainScatter` rule (docs/RENDERING.md → "What grows on the ground") stops bodies when it says
so. `solid` is `none`, the default; `whole`, all of a thing as it is drawn, for rocks; or `trunk`,
an upright post up its middle as tall as the thing and `trunk_width` metres across, for trees whose
crown one walks under. The thing `scale_jitter` makes bigger has the thicker trunk.

**It is what is drawn.** The places are the renderer's own (`terrain/scatter.zig`), and
`physics/growth.zig` puts a form on each where it is drawn, turned, sized, leaning and stretched
with its terrain: a box, a cone, a cylinder, a torus and a sheet are the drawn mesh to the
millimetre, and so is a sphere more than 1.5 m in radius (a smaller one is round, within a
hundredth of its radius). `gpu/height_scatter_tests.zig` holds them against the meshes corner for
corner. On a terrain stretched more one way than another they are so nearly: what leans or is
turned there is drawn aslant, which a body's form cannot be, and a box of two metres is up to 0.3 m
off at a scale of 1.4, 1, 0.8 with `tilt`. What is drawn thinner far from the eye is solid all the
same: the eye decides nothing here.

**Only near what moves** (`ops/solid_growth_ops.zig`). A landscape grows a hundred thousand trees
and a physics world takes 4,096 bodies, so growth stands by squares of 32 m, one static body each:

- Before a step, the squares with something a body may meet in it: every dynamic body, asleep or
  not, and every character, with 3 m around it.
- A ray, a cast or an overlap is answered from the shapes of the squares on its way, however far off,
  and has none of them stand up ("Streamed terrain chunks"). It looks at 4,096 squares at most, so
  what is wider than 2 km passes through growth and meets the ground.
- A square nothing came near for 120 ticks is taken down, and its shape is kept for 600 more. At
  most 1,024 stand at once; past that the longest unneeded go first.
- A square is made on the job pool, and stands up in the order of the squares on the step that needs
  it. Neither a camera, a frame nor a clock is asked, so every peer, a replay and a host that draws
  nothing hold the same bodies with the same numbers, on any number of threads.

**The ground under it.** What stood on ground that a volume's dig took away goes on that tick, with
whatever leant on it awake. A changed rule, a changed map, a moved terrain, a Stop, a loaded save, a
moved origin and other physics settings all leave growth where it is drawn.

**What asks.** A ray, a shape cast and an overlap meet growth as they meet a wall, in a tick and
between two, and a hit names the terrain. `castStatic` measures each thing by itself: with
`min_width` 1 a camera looks past a trunk and not past the rock beside it, and it is never pulled in
by a whole square. A sound is not shut out by growth (`lineBlocked` looks through it).

**Who walks.** Agents (`NavAgent`) go round what grows, near a body or far from all of them
([NAVIGATION.md](NAVIGATION.md) → "What counts as ground").

*Left:* a crowd, a cloth and `zigame.nav.find_path` do not know what grows; a 2D project has no
height map to grow it on; growth over a camera's line is not faded (`fade_occluders` fades
entities).

Tests: `physics/growth_tests.zig`, `ops/solid_growth_ops_tests.zig`.

## Spatial queries, dynamics, CCD, and character contacts

Both 3D (Jolt) and 2D (Box2D) expose the same query and dynamics surface through `PhysicsWorld` and `zigame.physics.*`:

- **Filtered spatial queries (`QueryFilter`):** `raycast(origin, dir, max_dist [, filter])`, `raycast_all(...)`, `sphere_cast(origin, radius, dir, max_dist [, filter])`, `overlap_sphere(center, radius [, filter])`, and `overlap_box(center, half_extents [, rotation] [, filter])`. Filters accept `layer` / `layers` (project layer names), `ignore` (entity or list), `include_triggers` (default `false` so invisible trigger zones do not block gameplay queries), and `include_characters` (default `true`).
  **More hits than slots** (`raycast_all` answers at most 64, the overlaps 128): the answer is
  the closest hits (the lower entity first at the same distance) and the lowest entities, in
  both engines, never the first ones a tree visited. Box2D sees every hit and keeps the best
  (`keepLowest`, `closerHit` in `box2d_world.zig`); Jolt's glue sorts all hits before its cap
  the closest 64 rays, an overlap answers every body there is, sixteen for one who lies, and
  `jolt_world.zig` keeps the lowest entities among them. Tests: `review_phys_p6_*`,
  `ragdoll_crowd_tests.zig`.
- **Forces, torques, angular velocity, gravity, and teleport:** `apply_force`, `apply_force_at_point`, `apply_impulse_at_point`, `apply_torque`, `apply_angular_impulse`, `set_angular_velocity`, `angular_velocity`, `gravity`, `set_gravity`, `teleport`, and `break_now` (plus `zigame.ragdoll.state` and `zigame.ragdoll.held`). Mid-play `RigidBody.mass` edits retune mass/inertia and wake sleeping bodies in both engines.
- **Continuous Collision Detection (`RigidBody.ccd`):** Enables swept motion (`LinearCast` in Jolt, `isBullet` in Box2D) to stop fast projectiles tunnelling through thin walls.
- **Character walls, ceilings, triggers, and one-way platforms:** Both backends track steep wall contacts (`PhysicsWorld.wallInfo` / `zigame.physics.wall`), skip triggers on character probes, pass upward through `Collider.one_way` platforms and land on top, support `shiftBody` on `CharacterBody`, and enforce ceiling collisions and dynamic crate pushing in 2D. `PlayerController` reads the simulation's gravity for jump height and tilts a direct child `Camera` by `pitch` in `first_person` mode.
- **Collision payloads and 2D joints:** Lua `collision` events include `impulse` and `is_trigger`; `zigame.physics.ground(e).entity` returns an entity handle; 2D hinge/slider motors retune in place without resetting rest pose.

**Tests:** `src/physics/upgrades_tests.zig` (both 3D and 2D) and `src/scripting/bindings_tests.zig`.

### Hostile numbers

A script is a stranger's code and runs even in an untrusted project (docs/PRIVACY.md →
"Trusting a project"), and both engines' own checks are asserts: they abort a Debug build
and are gone from a release one, where one NaN body poisons the step. So every
`PhysicsWorld` call checks its numbers at the door (`physics/world.zig` → `door`) before
an engine sees them, and a refused call gives the answer it gives for an entity with no
body (`false`, `nil`, no hits):

- a vector (position, velocity, force, impulse, torque, gravity) must be finite and within
  ±1e9 on each axis (`input_limit`); `set_gravity` with one is ignored;
- a distance or radius must be above zero and is clamped to 1e6 m (`query_limit`), so
  `raycast_all(o, d, math.huge)` means "as far as it goes"; a box's half extents are
  clamped to [1 mm, 1e6 m]; NaN is refused;
- `teleport`'s rotation must be a unit quaternion within 0.1 % (`unit_tolerance`): zero,
  NaN or a length-2 one is refused (it would draw the mesh four times its collider), and
  one within rounding reaches the engine, and the entity's `Transform`, normalized;
  `overlap_box`'s rotation is normalized, a zero one is identity;
- a 2D character pushes a crate no faster than Box2D's own 400 m/s limit;
- a 3D body moves at most 500 m/s and turns at most 47 rad/s, Jolt's own limits. A script may
  set more and reads it back until the next step, which holds the body to the limit; the log
  says so once a play. What has to be faster than that is a raycast, not a body;
- a `Transform` with a NaN or an infinity in it is no place: a body the entity has stays where it
  is, and a new one is made once there is a place for it; the log says so once a play. A body is
  put no farther out than 1e14 m on any axis (`types.farthest`);
- a character that falls takes its place and its last push from its `Ragdoll`, where a scene
  file or another machine may have written anything: each number is held to ±1e6, and one
  drawn at a place or a size past that has no body;
- a clip with a key that is no number, or is past those ±1e6, plays as it did; a body that
  falls out of such a pose starts from how the model stands at rest;
- a model with flesh or bones past 1e9 of its own units, or with bones that hang from each
  other in a circle, has no skeleton to make a body from: `zigame check` says that it never
  falls, and `ragdoll_stats` why;
- a character given another model by a script is its capsule to a ray until the next step,
  which makes the new one's body.

Jolt's C glue (`JoltPhysicsC_Zigame.cpp`, the query functions) applies the same rules
again for any other caller. `src/physics/review_phys_tests.zig` swaps in counting assert
handlers (`b2SetAssertFcn`, `zphy.registerAssertFailed`) so a test sees an assert rather
than dying of it, and puts trapping ones back after.

## What is left

The limits that can be measured are, in `src/physics/limits_tests.zig`.

- **Character extras.** `max_strength` (how hard a character can push) is Jolt's
  default rather than a field. Character-vs-character is a separation pass rather than a
  solver contact, so two characters do not push against each other through a crate: in 3D
  the first to push shoves the crate and the other character along with it, in 2D the
  crate stops dead between them. In 3D a character standing still on a slope creeps down
  it, 3 cm a second at 10° and 7 at 30°; in 2D it stays put.
- **Moving platforms a script drives** still lead their body by one step (scripts run
  after physics), so their riders are drawn v/60 from their spot while the platform
  changes speed; a `Mover` has no lead. No `set_velocity` for a kinematic body yet,
  which would let a script drive one in step. A platform's own `velocity` is not on
  any Lua call but the rider's `ground().velocity`. Characters are not ground to each
  other, so none carries another: in 3D one that lands on another slips off to the side;
  in 2D, square on top, it sinks into it.
- **Joints**: no six-degree-of-freedom, gear, pulley or path constraint, and one
  joint per entity.
  In 2D a spring softens only a distance joint (Box2D's limits are rigid).
- **Vehicles**: the wheels are drawn only by entities you name, and a tracked vehicle's
  belts are neither simulated nor drawn; no gear or rpm on screen unless a script reads
  `zigame.physics.vehicle`; the 2D side view has no gearbox, no lean and no turn on the
  spot. No editor button makes one: the component is added in the drawer.
- **Buoyancy**: a flat surface in an axis-aligned box, or the waves of a `Water` it follows,
  which in 2D lift a body and do not tip it —
  and a `CharacterBody` does not float (it is driven, not simulated).
- **`make_ragdoll` has no button** — its editor door is the `/make_ragdoll` chat
  command, not a menu item or a drag from a palette.
- **`Ragdoll` in 2D**: a skinned character falls in 3D projects only, and no one stops at a
  character that lies on the ground: they walk through it.
- **The kit in 2D**: `ActiveRagdoll` and `Grab` are driven in the Jolt backend only —
  in a 2D project they do nothing (and nothing says so yet); a rope builds there from
  the same joints and holds its crate, but only the 3D one's swing is measured; a 2D
  state restore is within the solver's tolerance, not bit for bit (no warm-start cache in
  Box2D's public API).
- **Destruction** swaps in pieces someone already cut: nothing fractures a mesh at
  runtime, a piece does not break again, and a piece's collider is its node's convex
  hull.
- **Ropes** are chains of rigid links: no cable that wraps round a pulley, and the
  hook end hangs from the rope's own entity (a rope between two free bodies is a
  `Joint`).
- **Active ragdolls** balance by holding the pelvis up and over the feet; they do not
  take a step to catch themselves.
- **A `mesh` collider on a dynamic body** is accepted, with one warning in the console:
  it rests on a floor made of any simple shape or convex hull, and falls through one made
  of a mesh (`mesh_shapes_tests.zig` measures all four). Use `convex` for anything that
  moves.

Verification uses both `tools/zig build test` and `tools/zig build test:all`.
Session-level physics tests are in `src/ops/ops_tests.zig`; the direct backend
tests in `src/physics/physics_tests.zig` require `test:all`. Saved gravity is
verified by measured velocity in both engines. Editor tests also cover invalid
drafts, persistence, layer removal and reaching the last row and column at 175%.
