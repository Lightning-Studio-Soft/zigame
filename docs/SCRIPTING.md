# Scripting (Lua 5.4)

Behaviour in a zigame project is written in Lua. A script is a plain file
under `scripts/`, attached to an entity with a `Script` component, and reloaded the moment
you save it. Everything a script can reach is generated from the **Component Registry**, so
any component the engine knows — including one added yesterday — is readable and writable by
name, with no binding code in between.

The engine side is `src/scripting/` (`ScriptRuntime`); this file is the language reference.

## Attaching a script

```json
{ "id": 4, "name": "Coin", "components": {
    "Transform": { "position": [3, 0.5, -2], "rotation": [0, 0, 0, 1], "scale": [1, 1, 1] },
    "Script":    { "path": "scripts/coin.lua", "enabled": true }
} }
```

`path` is project-relative and may not leave the project. Set `enabled` to `false` to stop a
script (its `on_destroy` runs); set it back to start it fresh. `runs_while_paused` (off unless
set) keeps it running behind a pause or options screen ("While the world is paused").

A behaviour from a **package** is named the same way, by its path under `packages/`:
`"path": "packages/coins/scripts/coin.lua"` (docs/PROJECT_FORMAT.md → "Packages").
It runs exactly like a script of the project's own; it is tuned through the fields it
declares (below) and never edited, because `zigame check` holds a package's files to the
content hash `project.json` pins.

## Lifecycle

| Callback | When |
| --- | --- |
| `on_start(self)` | once, the first frame the script is loaded — even behind a screen that pauses the world (a title shown on start), which holds back only `on_update`, timers and coroutines ("While the world is paused" below) |
| `on_update(self, dt)` | every frame while it is enabled, but not behind a screen that pauses the world unless the script `runs_while_paused`; `dt` is one fixed step, 1/60 s ("Time" below) |
| `on_destroy(self)` | the entity died, the component was removed, or it was disabled |
| `on_reload(self)` | after the file changed on disk and was re-run (`on_start` is **not** run again) |

All four are optional; define the ones you need as plain globals.

```lua
function on_start(self)
  self.state.spin = 0
end

function on_update(self, dt)
  self.state.spin = self.state.spin + dt
end
```

Order in a frame: the data-only behaviours run first (`Timer`, `Lifetime`, `Trigger`,
`Collectible` and their reactions — docs/ARCHITECTURE.md), then instances sync (new scripts
start, gone ones get `on_destroy`) → queued events → `on_update` for every instance in
creation order → timers → coroutines. A script created during a frame starts on the **next**
one, and so does an event emitted during this one. Behind a screen that pauses the world every
script still syncs and hears its events, and only those that `runs_while_paused` go on to
`on_update`, timers and coroutines.

Each instance gets its own environment. Globals you declare are private to that instance —
two entities running the same file do not share `count`. There is no `_G`; use `self.state`
for your own state and events to talk between entities.

## Time: `dt`, slow motion and pauses

**`dt` is one step, always.** The game advances in fixed steps of 1/60 s, and `on_update`'s
`dt`, the timers and `zigame.wait` all count those steps: `dt` is 1/60 on every frame, at every
speed. **Slow motion does not shrink `dt`**: `zigame.time.set_scale(0.25)` (or the editor's
speed chip) runs a quarter as many steps in a real second, each of them the same 1/60 s step.
In a game from 1.0.0 a script's speed does nothing in the game's own window, as it did, until you turn
`slow_motion_in_window` on (docs/PROJECT_FORMAT.md → "Behaviour").
So everything slows together (physics, animation, a script's own clock), the replay of a slow
run is the replay of a fast one, and a timer of 0.5 s fires after 30 steps, which is two real
seconds at 0.25. A script that wants real seconds during slow motion divides by the scale,
`dt / zigame.time.scale()`, while the world runs; behind a screen that pauses it a step is
already real time (below). When a game loads a scene it plays at full speed again.

`zigame.time.elapsed()` is the game's time: it does not move while a screen pauses the world.
`zigame.time.tick()` is the frame number, which does.

### While the world is paused

A screen that `pauses_world` (a pause menu, an options screen, a title, docs/UI.md) freezes
physics, the behaviours and the game's scripts' updates, and so does an online match the game
opened until it runs (docs/NETWORKING.md → "A game's own menus"). A script whose `Script` sets
**`runs_while_paused`** keeps running behind it:

| | a script | a script that `runs_while_paused` |
| --- | --- | --- |
| `on_start` | runs when it loads, paused or not | the same |
| `on_update(self, dt)` | waits | runs, `dt` 1/60 |
| its timers and coroutines | wait | run |
| its `zigame.on` listeners | get an event on the next frame, paused or not | the same |

```json
"Script": { "path": "scripts/menu.lua", "runs_while_paused": true }
```

```lua
-- scripts/menu.lua: the pause menu's lines blink while the fight stands still
local t = 0
function on_update(self, dt)
  if not zigame.time.paused() then return end
  t = t + dt
  zigame.ui.set_visible("pause", "Hint", math.floor(t * 2) % 2 == 0)
end
```

- `zigame.time.paused()` says whether this frame is one a screen froze the world for.
- The script can use everything a script can: `zigame.ui.*`, `zigame.vars`, the world. What
  it writes to the world is state (in the digest, in a replay); physics picks up a moved body
  when the world runs again. A ray it casts meets the ground from the first frame on, and a body
  where the last step left it: behind a title shown on start there are none yet.
- Its sounds: the world's audio buses are paused with the world; `ui` and `music` play on
  (docs/AUDIO.md), so a menu's sounds go on the `ui` bus.
- Input: a screen that `captures_input` lets only the six `ui_` actions and the pause action
  through, for this script as for any other.
- **Events are delivered right away**, as in Unity and Unreal, where a pause stops only the
  per-frame update: an event emitted while the world is paused (by the menu, or the
  `screen_shown` of the pause screen) reaches every listener on the next frame, a paused
  script's too. That listener runs during the pause; what it writes to the world is state,
  and anything it starts on a timer or a coroutine waits for play.
- **A pause runs at real speed.** While a screen pauses the world, a real second is 60 steps
  whatever the time scale: nothing the scale slows is moving, and the menu answers at the
  person's speed. The scale itself is kept and comes back with play.
- Off by default: a game that never sets it keeps every script's `on_update`, timers and
  coroutines waiting behind the screen. `src/ops/live_pause_tests.zig` walks each of these, a
  play test and a replay included.

## `self`

| | |
| --- | --- |
| `self.id` | the entity id (a number) |
| `self.name` | the entity's current name, read live from the world (may be `nil`) |
| `self.state` | a table that is yours; **survives hot reload** |
| `self.fields` | the values of what this script declared with `zigame.fields` (below) |
| `self:has(name)` | does the entity have that component |
| `self:get(name)` | the component as a table, or `nil` |
| `self:set(name, fields)` | write the listed fields |
| `self:add(name[, fields])` | add with defaults (then apply `fields`), returns the component table |
| `self:remove(name)` | remove it; returns whether it was there |
| `self:parent()` | parent entity handle, or `nil` |
| `self:set_parent(parent)` | reparent under `parent` (or `nil` for root); returns `bool` |
| `self:children()` | array of direct child entity handles |
| `self:find_child(name)` | first child with that name (recursive), or `nil` |
| `self:world_position()` | composed world position `{x, y, z}` through ancestor transforms |
| `self:world_rotation()` | composed world quaternion `{x, y, z, w}` through ancestor transforms |
| `self:destroy_tree()` | destroy this entity and all of its descendants; returns count destroyed |
| `self:position()` | the Transform's position as three numbers, `x, y, z` (no table is made), or `nil` without a Transform |
| `self:set_position(x, y [, z])` | write the position; a `nil` keeps that lane. The cheap way to move one thing every step ("What a script costs") |
| `self:rotation()` / `self:set_rotation(x, y, z, w)` | the same for the rotation quaternion |
| `self:scale()` / `self:set_scale(x, y, z)` | the same for the scale |

`self` is an **entity handle**, and so is anything `zigame.world` hands back: the same
methods work on any entity.

```lua
local player = zigame.world.find("Player")
if player and player:has("Transform") then
  local position = player:get("Transform").position
end
```

Handles compare by entity (`a == b`), print usefully (`tostring(handle)`), and stay usable
after the entity is destroyed — reads simply return `nil`.

## Components

`get` returns a table with one key per registered field; `set` takes the same shape and
writes **only the keys you list**. A name that is not a registered component, or a field that
component does not have, is an error that names the typo.

| Field type | Lua value |
| --- | --- |
| float, int | number (ints must be whole) |
| bool | boolean (strictly `true`/`false`) |
| string | string (over-long strings are rejected, not cut) |
| enum | the variant name, e.g. `"point"` |
| entity | an entity handle, or `nil` when unset |
| vec2 / vec3 / vec4 / color | table: `{ x =, y =, z = (, w =) }` |

Vectors also carry their lanes as an array, and colors answer to `r, g, b, a` as well, so
these are all the same write:

```lua
self:set("Transform", { position = { x = 1, y = 2, z = 3 } })
self:set("Transform", { position = { 1, 2, 3 } })
self:set("Light",     { color = { r = 1, g = 0.5, b = 0.25 } })
```

A vector write is itself partial: `self:set("Transform", { position = { y = 2 } })` moves y
and leaves x and z alone.

The table `get` returns is a **snapshot**: changing it does nothing on its own, call `set`
with what you want written. `set` on a component the entity does not have is an error — use
`add` first (it is a no-op when the component is already there).

Values are range-checked against the component's metadata (the same limits the inspector
uses), and a rejected `set` writes **nothing** — a bad field cannot leave a half-applied
component.

### Rows

Some components hold a **list of rows**: `Screens.screens`, `Trigger.reactions`,
`Variables.vars`, a `Mover`'s `points`. In Lua it is an array of tables, one per row, with the
names the scene file uses (docs/PROJECT_FORMAT.md → "Row tables"):

```lua
local menus = zigame.world.spawn("Menus")
menus:add("Screens", { pause_screen = "pause", screens = {
  { name = "title", show_on_start = true },
  { name = "pause" },
} })

local list = menus:get("Screens").screens   -- one row more: read, change, write back
list[#list + 1] = { name = "win" }
menus:set("Screens", { screens = list })

self:add("Trigger", { reactions = {
  { on = "enter", ["do"] = "add_to_variable", target = "coins", value = "1" },
} })
```

A written list **replaces every row**: a field a row leaves out takes its default, and `{}`
clears the list. It is checked as the scene file's is and refused in the same words, rows
counted from 1: `Variables.vars[2].number must be a number`. (`do` is a word of Lua's own, so
that key needs its brackets.) To change **one** thing in a row there are better calls:
`zigame.vars.set` for a variable (reactions `on` `variable` hear it, and never hear a written
list), `zigame.animation.set_layer` and `set_limb` for a layer or a limb, which leave the
others' fades running, `zigame.animation.set_shape` and `set_shapes` for a face.

### Native components

A project's own **native** components (Zig in `src/`, docs/PROJECT_FORMAT.md → "Native code")
are registered components like any other: `self:get("Wobble").amplitude`, `self:set("Wobble",
{ amplitude = 2 })`, and `Buoy.Wobble.amplitude` in the console, with their own descriptors'
ranges. Only their described fields reach Lua; the struct's runtime state does not.

### The built-in components

| Component | Fields |
| --- | --- |
| `Transform` | `position` (vec3), `rotation` (vec4 quaternion, identity is `{0,0,0,1}`), `scale` (vec3) |
| `Fur` | `enabled`, `part` (model node or empty), `length` (metres), `layers` (8 to 96), `quality` (`auto`, `low`, `medium`, `high`, `full`), `density`, `root_thickness`, `tip_thickness`, `clump`, `curl`, `gravity`, `wind` (vec3), `root_tint`, `tip_tint` (linear colours), `shine`, `shape_map`, `color_map`, `state_map`, `region_map` (PNG paths). See [Fur](RENDERING.md#fur). |
| `MeshRenderer` | `mesh`, `material` (strings), `visible`, `cast_shadows`, `receive_shadows` (bools) |
| `Camera` | `mode` (`"perspective"`/`"orthographic"`), `fov`, `ortho_size`, `near`, `far`, `priority` (int), `active` |
| `Light` | `kind` (`"directional"`/`"point"`/`"spot"`), `color`, `intensity`, `range`, `inner_cone`, `outer_cone`, `cast_shadows` |
| `Tag` | `value` (string, ≤ 31 bytes) |
| `Script` | `path` (string), `enabled` (bool) |
| `Spinner` | `axis` (vec3), `degrees_per_second` (float), `enabled` (bool) — **superseded by `Mover` in `rotate` mode**; still loads, and an entity with both runs only the `Mover` |
| `Mover` | `mode` (`"waypoints"`/`"oscillate"`/`"rotate"`/`"look_at"`), `speed`, `wait`, `loop` (`"loop"`/`"ping_pong"`/`"once"`), `axis` (vec3), `amplitude`, `period`, `degrees_per_second`, `target` (entity), `turn_speed`, `enabled` + a `points` table and `reactions` — moves the entity with no script; emits `arrived` and `loop` |
| `FollowCamera` | `target` (entity), `preset` (`"third_person"`/`"top_down"`/`"side_scroller"`/`"free"`), `offset` (vec3), `damping`, `dead_zone`, `look_ahead`, `use_bounds`, `bounds_min`/`bounds_max` (vec3), `enabled`, `fade_occluders`, `fade_radius`, `fade_near`, `fade_opacity`, `pull_in`, `pull_in_radius` |
| `Health` | `max`, `current`, `invulnerable`, `destroy_on_death` (bool) + `reactions` — emits `hit` and `death` |
| `Damage` | `amount`, `cooldown`, `tag_filter` (string), `knockback`, `destroy_on_hit` (bool) |
| `Hitbox` | `size`/`offset` (vec3), `from_collider`, `enabled` (bools) — applies this entity's `Damage` to every `Health` in the box |
| `Spawner` | `prefab` (entity), `interval`, `count` (int), `max_alive` (int), `lifetime`, `area`/`offset` (vec3), `enabled`, `burst` (int), `layout` (`"box"`, `"grid"`, `"ring"`, `"line"`), `grid`/`spacing`/`to` (vec3), `radius`, `seed` (int) + `reactions`, `variations` — emits `spawned` (docs/PROJECT_FORMAT.md → "Spawners: one entity, many copies") |
| `Projectile` | `speed`, `direction` (vec3), `lifetime`, `damage`, `radius`, `hit_tag` (string), `gravity`, `destroy_on_hit` (bools) + `reactions` |
| `Shooter` | `projectile` (entity) or `prefab_path` (a prefab file, string), `rate`, `muzzle` (vec3), `action` (string), `auto`, `enabled` (bools) + `reactions` — emits `fire` |
| `Checkpoint` | `size`/`offset`/`respawn_offset` (vec3), `filter_tag` (string), `enabled` + `reactions` |
| `Respawn` | `delay`, `reset_health` (bool), `point` (vec3), `has_point` (bool), `lives` (int) + `reactions` — emits `respawn` |
| `Door` | `link` (string), `open` (bool), `move` (vec3), `speed`, `enabled` + `reactions` — emits `opened` and `closed` |
| `Switch` | `link` (string), `trigger` (`"enter"`/`"interact"`/`"hit"`), `size`/`offset` (vec3), `filter_tag`, `action` (strings), `toggle`, `state`, `momentary`, `enabled` (bools) + `reactions` |
| `SceneLoader` | `scene` (string), `fade`, `fade_in` (numbers), `fade_color` (colour), `mode` (`replace`, `additive`, `swap`), `on_enter` (bool), `size`/`offset` (vec3), `filter_tag` (string), `load_now`, `enabled` (bools) + `reactions` — emits `scene_loading` |
| `SubScenes` | `scenes` (rows of `path`) — the levels a persistent start scene loads under it (docs/PROJECT_FORMAT.md → "Several scenes at once") |
| `SpriteAnimator` | `state` (string), `playing` (bool), `speed` + a `clips` table (`name`, `first`, `count`, `fps`, `loop`) and `reactions` — writes `Sprite.frame`, emits `clip_end` |
| `Music` | `track` (string), `volume`, `looping` (bool), `fade_in`, `fade_out`, `playing` (bool), `bus` (string) — the background track, with a crossfade when `track` changes |
| `RigidBody` | `motion` (`"static"`/`"kinematic"`/`"dynamic"`), `mass`, `restitution`, `friction`, `linear_damping`, `angular_damping`, `gravity_scale`, `lock_rotation`, `is_trigger` — docs/PHYSICS.md |
| `Collider` | `shape` (`"box"`/`"sphere"`/`"capsule"`/`"plane"`/`"mesh"`/`"convex"`), `size` (vec3), `radius`, `height`, `offset` (vec3), `mesh`, `layer` (strings), `enabled`, `scaled`, `one_way` (bools), `one_way_normal` (vec3) |
| `CharacterBody` | `radius`, `height`, `max_slope_deg`, `step_height`, `gravity_scale`, `mass`, `lock_2d`, `collide_characters` (bools), `layer` (string), `crouch_height`, `crouch` (bool) — a walking character; replaces `RigidBody`, docs/PHYSICS.md |
| `Vehicle` | `wheel_radius`, `wheel_width`, `half_track`, `front_axle`/`rear_axle`, `wheel_height`, `suspension_min`/`suspension_max`, `suspension_frequency`, `suspension_damping`, `max_steer_deg`, `engine_torque`, `max_rpm`, `drive` (`"front"`/`"rear"`/`"all"`), `brake_torque`, `handbrake_torque`, `anti_roll`, `max_tilt_deg`, the driver `throttle`/`steering`/`brake`/`handbrake`, the four `*_action` names (strings; empty leaves that number to the script), `wheel_front_left` … `wheel_rear_right` (entities that draw the wheels), `enabled`, `layout` (`"car"`/`"motorcycle"`/`"tracked"`), `max_lean_deg`, `wheels` (up to eight rows `{position, radius, steer, driven, handbrake, entity}`) — a car, motorcycle or tracked vehicle on a dynamic body, docs/PHYSICS.md → "Vehicle" |
| `Buoyancy` | `size`/`offset`/`flow` (vec3), `buoyancy`, `linear_drag`, `angular_drag`, `enabled` (bool) — a pool whose top face is the water's surface: every dynamic body reaching into it floats, feels drag and drifts, docs/PHYSICS.md → "Buoyancy" |
| `Joint` | `kind` (`"fixed"`/`"point"`/`"hinge"`/`"slider"`/`"distance"`/`"cone"`), `target` (entity), `anchor`/`axis`/`target_anchor` (vec3), `limited` (bool), `limit_min`/`limit_max`, `cone_angle`, `min_distance`/`max_distance`, `spring_frequency`, `spring_damping`, `motor` (`"off"`/`"velocity"`/`"position"`), `motor_target`, `motor_max_force`, `friction`, `break_force`, `collide_connected`, `enabled` (bools) — holds this body to another or to the world; `self:set("Joint", { motor_target = 90 })` drives a motor without rebuilding it; emits `broke`, docs/PHYSICS.md → "Joints" |
| `PlayerController` | `preset` (`"platformer"`/`"top_down"`/`"first_person"`/`"third_person"`), `speed`, `acceleration`, `air_control`, `jump_height`, `coyote_time`, `jump_buffer`, `variable_jump`, `jump_cut`, `rotate_to_move`, `turn_speed`, `look_sensitivity`, `pitch_min`/`pitch_max`, `enabled`, the six `*_action` names, `crouch_speed` + `reactions` — drives a `CharacterBody` from the input map; emits `jumped` and `moved` |
| `Persist` | `key` (string), `active` (bool) — this entity is part of a saved game (docs/PROJECT_FORMAT.md → "Saves") |
| `PlayerSlot` | `slot` (int, 1…16) — which player drives this entity: the slot `zigame.input.player(n)` reads and a network peer is given (docs/NETWORKING.md → "Players") |
| `SettingsPage` | `pages` (string: which, commas between), `player`, `rows` (ints), `row_height`, `gap` (numbers), `back_button` (bool), where it is as any widget + `reactions` — the player's own controls and options as a page; emits `click` and `focus` (docs/CONTROLS.md → "The controls page") |
| `InputContext` | `on`, `off` (strings), `player` (int) — which contexts of the input map are on for a player, by name with commas between (docs/PROJECT_FORMAT.md → "Contexts") |
| `Team` | `team`, `party` (strings, ≤ 23 bytes) — whose side the entity and what is under it is on; the nearest one above counts, and no name is no team (docs/NETWORKING.md → "Who is told") |
| `Replicated` | `fields` (string), `velocity`, `sight`, `always` (bools), `priority`, `precision`, `relevance`, `rate`, `audience` (`"everyone"`/`"team"`/`"party"`/`"owner"`/`"parts"`) — what a state-sync host sends of the entity, how often and to whom, docs/NETWORKING.md → "`Replicated`" |
| `Room` | `size` (vec3, half of it), `offset` (vec3), `margin`, `opens_to` (string, the names of rooms, `outside`) — a box whose things are told only to the players in it or in a room that opens to it, docs/NETWORKING.md → "Who is told" |
| `SaveTrigger` | `slot` (string), `mode` (`"save"`/`"load"`), `size`/`offset` (vec3), `filter_tag` (string), `cooldown`, `now`, `enabled` (bools) + `reactions` — a save point you walk into; emits `saved` / `loaded` |
| `Prefab` | `source` (string), `root` (entity), `local` (int) — which prefab instance this entity belongs to (docs/PROJECT_FORMAT.md → "Prefabs"). Read it; do not write it — `make_prefab` and `instantiate` do |
| `AudioSource` | `clip` (string), `bus` (a **name**: `"sfx"`, `"music"`, `"ui"`, `"voice"` or one the project declares), `load` (`"decode"`/`"stream"`), `volume`, `pitch`, `pan`, `looping`, `play_on_start`, `spatial`, `attenuation`, `min_distance`, `max_distance`, `rolloff`, `doppler_factor` — docs/AUDIO.md |
| `AudioListener` | `active` (bool), `master_volume` (float) |
| `AudioOcclusion` | `volume`, `cutoff`, `smoothing`, `enabled` (bool) — this `AudioSource` is heard through walls: quieter and muffled while physics finds something between it and the listener, docs/AUDIO.md → "Occlusion" |
| `ReverbZone` | `size`/`offset` (vec3), `fade`, `wet`, `room_size`, `damping`, `enabled` (bool) — a room: while the listener stands in it, world sounds ring with its reverb, docs/AUDIO.md → "Reverb zones" |
| `Label` | `text` (string, ≤ 255 bytes), `size` (float, px at 1080p), `color`, `anchor` (`"top_left"` … `"bottom_right"`), `offset` (vec2, px at 1080p), `visible`, `world` (bool), `world_offset` (vec3), `font` (`"sans"`/`"mono"`/a project font), `weight` (`"regular"`/`"bold"`), `outline`/`shadow` (px at 1080p, 0…16), `outline_color`/`shadow_color` — docs/HUD.md |
| `Animator` | `clip` (string, ≤ 63 bytes), `speed` (float), `playing` (bool), `loop` (bool), `time` (float, seconds), `fade` (float, seconds: cross-fade when `clip` changes), `root_motion` (bool: the clip's travel moves the entity) — plays a glTF animation clip on a skinned `MeshRenderer`, docs/RENDERING.md → "Animation" |
| `Morph` | `weights` (vec4: morph targets 0–3), `more_weights` (vec4: 4–7), `replace` (bool), `named` (`"blink=1 happy=0.5"`) — a few of a glTF mesh's blend-shape weights, added to its clip's or instead of them, docs/RENDERING.md → "Animation" → "Morph targets" |
| `BlendShapes` | a `shapes` table of up to 255 (`shape` (its name in the model, or its number from 0), `weight`), in the order of their names, and `replace` — a whole face; change it with `zigame.animation.set_shapes` |
| `FootIk` | `left_foot`, `right_foot` (joint names), `ray_up`, `ray_down` (metres), `weight` (0..1), `enabled` (bool) — plants a skinned character's feet on the ground under them, docs/RENDERING.md → "Animation" → "Foot IK" |
| `BlendTree` | `name` (string: what `Animator.clip` plays it by, `"Blend"`), `mode` (`"one_d"`/`"two_d"`), `x`, `y` (the parameters), `sync` (bool), `phase` (0..1) + a `motions` table (`clip`, `x`, `y`, `speed`) — blends clips by a speed or a stick, docs/RENDERING.md → "Animation" → "Blend trees" |
| `AnimationLayers` | a `layers` table of up to 8 (`name`, `clip` (a clip or a tree's name), `weight` (0..1), `bones` (`"Spine, -Head"`), `mode` (`"override"`/`"additive"`), `reference`, `speed`, `loop`, `fade`, `playing`, `time`, `root_motion`) — clips over the `Animator`'s; change one with `zigame.animation.set_layer`, docs/RENDERING.md → "Animation" → "Layers" |
| `Timeline` | `file` (a `.timeline.json` under `timelines/`), `state` (`"stopped"`/`"playing"`/`"paused"`/`"done"`), `time`, `speed` (numbers), `loop`, `hold`, `takes_input` (bools), `skip` (`"no"`/`"run"`/`"jump"`), `skip_by` (`"any"`/`"all"`/`"host"`), `skip_action`, `skip_seconds`, `priority`: a scene on a time line (docs/STORY.md) |
| `AnimationStates` | `machine` (a `.states.json` under `assets/`) + a `parameters` table (`name`, `value`) and a `layers` table (`layer`, `state`, `time`, a running transition's `from`, `from_time`, `fade`, `fade_time`) the engine writes — the character's half of a state machine; set a parameter with `zigame.animation.set_param`, docs/RENDERING.md → "Animation" → "State machines" |
| `LimbIk` | a `limbs` table of up to 8 (`name`, `bone` (the end bone), `bends`, `mode` (`"free"`/`"reach"`/`"find"`), `target`, `normal`, `cast`, `weight`, `fade`, `pole`, `sole`, `pad`, `turn`, `bend`, `limits`, `fingers` (`"Index1, Middle1"`), `curl`, `grip`, `plant`, `step`, `step_time`, `step_height`, `radius`, and the state `planted`, `goal`, `stand_in`…), `body`, `body_reach`, `body_speed`, `look_bones` (`"Neck 30, Head 50"`), `look_target`, `look_entity`, `look_weight`, `enabled` — hands and feet that reach and hold, the head that looks; change a limb with `zigame.animation.reach`, `find`, `plant`, `release` or `set_limb`, docs/RENDERING.md → "Animation" → "Limb IK" |
| `PosedBones` | a `bones` table of up to 32 (`bone`, `mode` (`"over"`/`"add"`), `turn` (degrees), `move` (metres), `weight`, and the state `left`, `leaves`…), `enabled` — bones turned by hand over the clips; change one with `zigame.animation.turn_bone` or `release_bone`, docs/RENDERING.md → "Animation" → "Bones turned by hand" |
| `Effect` | `effect` (string), `playing` (bool), `size`, `speed`, `strength`, `color` (color, alpha 0 keeps the file's), `offset` (vec3), `target` (entity), `weather_wind` (0 to 1), `seed` (int), `age`, `starts` (int), `settings` (rows: `name`, `value`, `color`) — an effect from a file, docs/EFFECTS.md |
| `ParticleEmitter` | `rate`, `burst` (int), `lifetime`, `lifetime_jitter`, `speed`, `speed_jitter`, `direction` (vec3), `spread_deg`, `gravity` (vec3), `drag`, `size_start`, `size_end`, `color_start`/`color_end` (colors), `shape` (`"point"`/`"sphere"`/`"box"`), `shape_size` (vec3), `local_space`, `looping`, `playing` (bools), `max_particles` (int), `blend` (`"alpha"`/`"additive"`), `texture` (string), `seed` (int), `rotation_deg`, `rotation_jitter_deg`, `spin_deg`, `spin_jitter_deg`, `sub_emitter` (entity), `sub_emit_on` (`"death"`/`"collision"`), `sub_emit_count` (int), `collision` (`"none"`/`"ground"`/`"physics"`), `ground_height`, `bounce`, `friction`, `die_on_collision` (bool), `render` (`"billboard"`/`"mesh"`/`"ribbon"`/`"trail"`), `mesh` (string), `spin_axis` (vec3), `trail_seconds`, `simulation` (`"cpu"`/`"gpu"`) — a particle fountain/burst, docs/RENDERING.md → "Particles" |
| `Sprite` | `texture` (string), `size`/`pivot` (vec2), `color`, `flip_x`/`flip_y` (bools), `frame` (int), `frames` (vec2), `layer` (int), `billboard` (bool), `filter` (`"linear"`/`"nearest"`) — a flat textured quad, docs/RENDERING.md → "Sprites and tilemaps" |
| `Tilemap` | `tileset` (string), `tile_size` (vec2), `columns`/`width`/`height` (int), `cell_size` (vec2), `layer` (int), `map` (string), `filter` (`"linear"`/`"nearest"`) — a grid of tiles cut from one sheet, docs/RENDERING.md → "Sprites and tilemaps" |
| `PostProcess` | `enabled` (bool), `exposure` (float, EV), `tonemap` (`"aces"`/`"reinhard"`/`"none"`), `bloom`/`bloom_threshold`, `vignette`, `saturation`, `contrast`, `color_tint` (color), `chromatic_aberration`, `film_grain`, `grain_seed`, `fxaa` (bool), `shader`, `shader_stage`, `shader_values` (up to 16 numbers), `shader_texture1`, `shader_texture2` — screen-space post-processing on a camera entity, docs/RENDERING.md → "Post-processing" |
| `Environment` | `sky` (`"color"`/`"gradient"`/`"hdri"`/`"atmosphere"`), `sky_color`/`zenith_color`/`horizon_color`/`ground_color` (colors, linear light), `hdri` (string), `hdri_rotation`, `sky_intensity`/`ambient_intensity`/`reflection_intensity`, `fog` (`"none"`/`"linear"`/`"exponential"`), `fog_color`, `fog_start`/`fog_end`/`fog_density`/`fog_height`/`fog_height_falloff`, `atmosphere_model` (`"simple"`/`"full"`), `aerial_perspective`, `sun_size`, `moon_phase`, `moon_intensity`, `stars`, `shadow_quality` (`"low"`/`"medium"`/`"high"`), `shadow_memory` (megabytes, 128; 0 for none), `shadow_lights` (0 to 64; 0 is eight point lights and eight spots, or up to 16 in all where light bounces and the scene has more), `contact_shadows` (metres, 0 is off), `bounced_light` (`"off"`/`"low"`/`"medium"`/`"high"`), and for the atmosphere sky `time_of_day` (hours; the tick advances it by `day_length`), `day_length`, `sun_tilt`, `sun_intensity`, `atmosphere_height`, `atmosphere_density`; the lit fog: `air` (bool), `air_density`, `air_color`, `air_height`, `air_height_falloff`, `air_anisotropy`, `air_distance`, `air_ambient`, `air_light`, `air_noise`, `air_noise_size`, `air_wind` (vec3; docs/RENDERING.md → "Air that light shines through") — the scene's sky, sky lighting, fog, shadow quality and bounced light, one per scene, docs/RENDERING.md → "Environment" |
| `FogVolume` | `shape` (`"box"`/`"sphere"`), `size` (vec3), `density` (below 0 clears the air), `color`, `softness` — fog of its own shape that light shines through, while `Environment.air` is on, docs/RENDERING.md → "Air that light shines through" |
| `Weather` | `kind` (`"clear"`/`"cloudy"`/`"overcast"`/`"rain"`/`"storm"`/`"snow"`/`"fog"`/`"sandstorm"`), `intensity`, `blend_seconds`, `wind` (0: the kind's own), `wind_direction` (vec3), `changes_minutes`, `climate` (`"mild"`/`"cold"`/`"dry"`), `seed`, `sound`; to read: `change`, `wetness`, `snow_depth` — write `kind` and the weather changes over `blend_seconds`; the rest of its fields are the engine's own, docs/RENDERING.md → "Weather" |
| `NightLight` | `sun_below`, `fade`, `spread` (degrees of the sun), `in_storms` — beside a lamp's `Light` or glowing mesh: on at dusk, off at dawn, docs/RENDERING.md → "Lamps at dusk" |
| `Clouds` | `coverage`, `kind` (0 a sheet, 0.5 heaps, 1 towers), `bottom`/`top` (metres), `density`, `color`, `detail`, `wind` (vec3), `seed`, `high_clouds`, `shadow` — the scene's own clouds; a `Weather` brings its own over them, docs/RENDERING.md → "Clouds" |
| `FloatingOrigin` | `enabled` (bool), `focus` (entity), `threshold`, `cell`, `origin_x`/`origin_y`/`origin_z` (ints, cells), `shifts` (int) — keeps a big world near zero while playing: past the threshold every root `Transform` shifts back by whole cells, so a world position is `origin × cell + position`; one per scene, docs/PROCGEN.md → "The floating origin" |
| `Crowd` | `capacity`, `spawn_at_start` (ints), `spawn_radius`, `region_size`, `cell_size`, `tick_rate`, `speed`, `radius`, `separation`, `climb_density`/`climb_height`/`climb_speed`, `max_slope`, `health`, `target_tag`/`avoid_layers` (strings), `mesh`/`material` (strings), `unit_height`, `seed` (int), `attack_damage`, `attack_range`, `attack_tags` (string, comma list) — the settings of up to a million units; the units themselves are `zigame.crowd.*` (below, docs/SCALE.md) |
| `CrowdWaves` | `crowd` (entity), `enabled` (bool), `count`/`growth` (ints), `interval`, `next_in` (seconds), `radius`, `waves`/`wave` (ints) — a spawn point sending a crowd growing waves on the crowd's clock; `wave` is how many came, docs/SCALE.md → "Waves" |
| `Cloth` | `preset` (`"mesh"`/`"sheet"`/`"tube"`/`"skirt"`/`"pants"`), `mesh`/`material` (strings), `skeleton`/`body` (entities), `cols`/`rows`/`substeps`/`layer` (ints), `width`/`height`/`top_radius`/`bottom_radius`/`density`/`shrink`/`thickness`/`stretch_compliance`/`shear_compliance`/`bend_compliance`/`damping`/`friction`/`turbulence`/`drag`/`max_tether`, `wind` (vec3), `pin_mode`, `self_collision`/`collide_world`/`double_sided`/`cast_shadows`/`receive_shadows`/`enabled` (bools) — real-time XPBD garment simulation; interactive controls live in `zigame.cloth.*`, docs/CLOTH.md |
| `ClothCollider` | `kind` (`"tapered_capsule"`/`"capsule"`/`"sphere"`/`"box"`/`"plane"`/`"mesh"`), `target` (entity), `bone` (string), `offset_a`/`offset_b`/`size` (vec3), `radius_a`/`radius_b`/`margin`/`friction`, `enabled` (bool) — anatomical body collider for `Cloth`, docs/CLOTH.md |
| `NavAgent` | `target` (entity), `speed`, `acceleration`, `turn_speed`, `facing` (`"travel"`/`"target"`/`"none"`), `stop_distance`, `loop` (`"loop"`/`"ping_pong"`/`"once"`), `wait`, `next_point` (int), `radius`, `height`, `over_ground`, `jump_far`, `jump_up`, `drop`, `ladders`/`doors`/`avoid`/`enabled` (bools), `priority` (int), `costs` (`"mud=5, water=0"`) + a `points` table and `reactions` — finds its own way over the level and walks it; emits `arrived`, `loop`, `stuck` and `link`, docs/NAVIGATION.md |
| `NavArea` | `name` (string), `covers` (`"box"`/`"own_ground"`), `size` (vec3), `cost`, `blocked`/`enabled` (bools) — what a kind of ground costs those who walk on it, docs/NAVIGATION.md → "Areas" |
| `NavLink` | `kind` (`"jump"`/`"drop"`/`"climb"`/`"ladder"`/`"door"`/`"custom"`), `start`/`end` (vec3), `both_ways` (bool), `cost`, `door` (entity), `enabled` (bool) — a way between two places that is not walked, docs/NAVIGATION.md → "Links" |
| `NavMesh` | `radius`, `height`, `step_height`, `max_slope_deg`, `cell`, `ahead`, `ignore_layers` (string), `links` (bool) — how the ground is found, for the whole level; one per scene, docs/NAVIGATION.md → "Sizes" |
| `Lod` | `mesh1`/`mesh2` (strings, the names `MeshRenderer.mesh` takes), `distance1`/`distance2`, `cull_distance` (metres; 0 never hides) — simpler meshes farther from the camera, docs/RENDERING.md → "Level of detail" |
| `Decal` | `texture` (string), `color`, `size` (vec3: width X, depth Y, height Z), `blend` (`"alpha"`/`"multiply"`), `normal_fade` (0..1), `order` (int) — a picture projected down its box onto opaque surfaces, docs/RENDERING.md → "Decals" |
| `Light2D` | `kind` (`"point"`/`"ambient"`), `color`, `intensity`, `radius`, `falloff`, `height` — a light for sprites and tile maps; the first one turns 2D lighting on, docs/RENDERING.md → "2D lighting" |
| `SpriteLighting` | `normal_map` (string), `normal_strength`, `lit` (bool) — how the `Sprite`/`Tilemap` beside it takes the 2D lights |
| `Terrain` | `size`, `resolution` (int), `height`, `frequency`, `octaves` (int), `seed` (int), `material` (string), `cast_shadows`/`receive_shadows` (bools) — ground generated from noise, docs/RENDERING.md → "Terrain and water" |
| `TerrainMaterials` | `materials` (a row table: `material`/`mask` (strings), `tile`, `mask_channel` (`"red"`/`"green"`/`"blue"`/`"alpha"`), `slope_min`/`slope_max`/`slope_blend`, `height_min`/`height_max`/`height_blend`) — up to eight materials painted over a height-mapped `Terrain` by slope, height and mask, docs/RENDERING.md → "Ground materials" |
| `ModelScatter` | `mesh`, `places` (strings), `draw_distance`, `cast_shadows`, `solid` (bool) — copies of a model from a binary file, docs/RENDERING.md → "Many copies of a model" |
| `TerrainScatter` | `rules` (a row table: `mesh`/`material`/`mask` (strings), `density`, `spacing`, `slope_min`/`slope_max`, `height_min`/`height_max`, `mask_channel`, `on_material` (int), `scale` (vec3), `scale_jitter`, `sink`, `tilt`, `seed` (int), `draw_distance`, `cast_shadows` (bool), `weather_wind`, `solid` (`"none"`/`"whole"`/`"trunk"`), `trunk_width`) — grass, rocks and trees grown on a height-mapped `Terrain` by rule, docs/RENDERING.md → "What grows on the ground" |
| `Water` | `size` (vec2), `resolution` (int), `color`, `wave_height`, `wave_length`, `wave_speed`, `direction` (degrees), `roughness`, `clarity` (metres one sees down; above 0 the water has depth and the rest counts), `foam`, `foam_width`, `chop`, `caustics`, `ripples` (what wades stirs it), `ripple_area` (metres), `wetness`, `depth` (metres of water under it, for a camera in it), `tide` and `tide_time` (metres from low to high, seconds from one high water to the next), `current` (vec2, metres a second), `shader`, `shader_texture1`, `shader_texture2`, `shader_reach` (vec2), `shader_values` (a list of up to 32 numbers) — moving water driven by the scene clock |
| `ReflectionProbe` | `size` (vec3), `intensity`, `resolution` (int), `realtime` (bool) — a local reflection captured at the entity, docs/RENDERING.md → "Reflection probes" |
| `Occluder` | `enabled` (bool) — marks an opaque cube or plane as hiding what is behind it from the draw lists, docs/RENDERING.md → "Occlusion culling" |
| `Fighter` | `moveset` (string), `player` (int), `input_prefix` (string), `turn_model` (bool); live and written by the fight each frame: `health`, `meter`, `combo` (ints), `action` (`"idle"`, `"attack"`, `"hitstun"`, `"ko"`, …) — a character in a fight, docs/FIGHTING.md |
| `FightCamera` | `stage` (entity), `distance`, `max_distance`, `zoom`, `height`, `look_height`, `follow`, `shake`, `cinematic` (bool), `cinematic_offset` (vec3) — frames a FightStage's fighters, shakes on hits, cuts to a close shot for supers, docs/FIGHTING.md → "Presentation" |
| `FightStage` | `fighter_a`/`fighter_b` (entities), `half_width`, `max_distance`, `start_distance`, `round_seconds`, `rounds_to_win`, `intro_frames`, `outro_frames` (ints); live: `time_left`, `round`, `wins_a`, `wins_b` (ints), `phase` (`"intro"`/`"fight"`/`"round_over"`/`"match_over"`); training: `training` (bool), `dummy` (`"player"`/`"stand"`/`"crouch"`/`"jump"`/`"block_all"`/`"record"`/`"playback"`), live `advantage` (int) — two fighters and their rounds, docs/FIGHTING.md → "In a scene" |
| `Variables` | `vars` (a row table: `name`, `kind`, `number`, `text`, `flag`, `description`) — the game's own numbers; read and written with `zigame.vars.*` rather than `self:get` |
| `Timer` | `duration`, `mode` (`"once"`/`"repeat"`), `running` (bool), `reactions` (rows) — emits `timer` |
| `Lifetime` | `seconds`, `destroy_on_end` (bool), `reactions` (rows) — emits `death`, then removes the entity |
| `Trigger` | `size`/`offset` (vec3), `filter_tag` (string), `enabled`, `once` (bools), `reactions` (rows) — emits `enter`, `stay`, `exit` |
| `Collectible` | `collector_tag` (string), `radius`, `variable` (string), `amount`, `sound` (string), `destroy_on_collect`, `enabled` (bools), `reactions` (rows) — emits `collect` |

`zigame schema <dir> <Component>` prints the authoritative field list for any of them.

Like every component, `Animator` is plain data through `self:get`/`self:set`. A script switching gaits when the player starts moving — with
`fade` set, the old clip keeps running and blends out over a quarter of a second instead of
cutting:

```lua
function on_update(self, dt)
  local moving = zigame.input.axis("Horizontal") ~= 0
  local anim = self:get("Animator")
  local wanted = moving and "Run" or "Idle"
  if anim.clip ~= wanted then
    self:set("Animator", { clip = wanted, time = 0, fade = 0.25 })
  end
end
```

A `BlendTree` does the in-between for you: give the entity one with Idle at 0, Walk at 2 and
Run at 5 on its `motions`, set `Animator.clip` to the tree's name (`"Blend"`), and feed it
the speed every frame — at 3.5 it is half Walk, half Run, the two kept in step:

```lua
function on_update(self, dt)
  self:set("BlendTree", { x = 5 * math.abs(zigame.input.axis("Horizontal")) })
end
```

What plays *over* that is `AnimationLayers` (docs/RENDERING.md → "Animation" → "Layers"). Its
layers are rows, and a script changes one of them with `zigame.animation.set_layer`. Give the
character a layer called `Arms` with `bones` `Spine, -Head` and an empty `clip`; the legs keep
walking under the swing, and `once` fades the arms back to the walk at its end:

```lua
function on_update(self, dt)
  if zigame.input.pressed("fire") then
    zigame.animation.set_layer(self, "Arms", { clip = "Slash", once = true })
  end
end
```

`zigame.on("animation_finished", …)` tells when: `ev.entity`, `ev.clip` and `ev.layer`.

A character with `AnimationStates` has its clips chosen by a state machine file instead
(docs/RENDERING.md → "Animation" → "State machines"), and its script only tells it what is
going on: parameters it set and triggers it fired. Events the file puts at a time in a state
arrive as `animation_event`:

```lua
function on_start(self)
  zigame.on("animation_event", function(ev)
    if ev.entity.id == self.id and ev.name == "hit" then zigame.log("hit!") end
  end)
end

function on_update(self, dt)
  zigame.animation.set_param(self, "speed", 5 * math.abs(zigame.input.axis("Horizontal")))
  zigame.animation.set_param(self, "grounded", zigame.physics.is_grounded(self))
  if zigame.input.pressed("jump") then zigame.animation.fire(self, "jump") end
  local state, seconds = zigame.animation.state(self) -- "Run", 1.25
end
```

Limbs bend after all of that, with `LimbIk` (docs/RENDERING.md → "Animation" → "Limb IK"): a
hand that grabs a hold, a foot on a step, the head that follows the player. Its limbs are a row
table too, so a script moves one with `zigame.animation.reach` (a point in the world, and the
surface's normal there) or `find` (the surface a ray finds near a point, of any angle); it
plants where it arrives, holds that point while the body moves, and steps when the script
names another:

```lua
function on_update(self, dt)
  if zigame.input.pressed("grab") then
    local ledge = zigame.world.find("Ledge"):get("Transform").position
    zigame.animation.find(self, "RightHand", ledge)   -- palm on the ledge, fingers over it
  end
  zigame.animation.look_at(self, zigame.world.find("Player"))
  local hand = zigame.animation.limb(self, "RightHand")
  if hand.planted and hand.reach > 1 then zigame.animation.release(self, "RightHand") end
end
```

`Sprite` is the same story: there is no dedicated `zigame.sprite.*` API either, so a sheet
animates by writing `frame` on a timer. A 4-frame walk cycle (`frames = {4, 1}`) that loops
at 8 frames per second:

```lua
-- On an entity with a Sprite (texture = "assets/walk.png", frames = {4, 1}).
local fps = 8

function on_start(self)
  self.state.watch = zigame.every(1 / fps, function()
    local sprite = self:get("Sprite")
    self:set("Sprite", { frame = (sprite.frame + 1) % 4 })
  end)
end
```

`PostProcess` is the same story again: no dedicated `zigame.postprocess.*` API, just
`self:set`/`self:add`/`zigame.world.find` on whichever entity carries the camera's
`CameraComponent`. A trigger script reaching the camera from elsewhere (the `PostProcess`
component must already be on it — add it in the scene, or `self:add` first if the script runs
on the camera itself):

```lua
zigame.world.find("Camera"):set("PostProcess", { vignette = 0.4 })
-- For a screen shader, in.values[0] gets 0.5 and in.values[1] gets 2.
zigame.world.find("Camera"):set("PostProcess", { shader_values = {0.5, 2} })
```

`Environment` too: a cave entrance that thickens the fog as the player walks in is one
`set` on the scene's `Environment` entity (the sun presets are the `set_environment` op,
not a Lua call — they also turn the sun, which is a second entity):

```lua
zigame.world.find("Environment"):set("Environment", { fog = "exponential", fog_density = 0.08 })
```

## The world

| | |
| --- | --- |
| `zigame.world.find(name)` | first entity with that name, or `nil` |
| `zigame.world.get(id)` | entity handle for numeric id if alive, or `nil` |
| `zigame.world.spawn([name])` | create an entity (claimed by the caller's scene), returns its handle |
| `zigame.world.spawn_prefab(path [, pos [, name]])` | instantiate a prefab file under `prefabs/`, returning its root handle or `nil` |
| `zigame.world.destroy(entity)` | destroy it; returns whether it was alive |
| `zigame.world.entities()` | an array of every alive entity handle |
| `zigame.world.find_by_tag(tag)` | array of entities whose `Tag.value` matches `tag` |
| `zigame.world.find_with(component)` | array of entities carrying `component` |
| `zigame.world.find_in_radius(center, radius [, tag])` | array of entities within `radius` metres of `center` (optionally filtered by `tag`) |
| `zigame.world.get_many(entities, component, field [, out...])` | one field of many entities in one call, as one array per lane ("Many entities in one call") |
| `zigame.world.set_many(entities, component, field, lane...)` | write one field of many entities in one call |

### Many entities in one call

A script that moves hundreds or thousands of things every step should not call `set` once per
thing: every call crosses from Lua into the engine. `get_many` and `set_many` read or write one
field of a whole list of entities in one crossing, as arrays, one per lane:

```lua
function on_start(self)
  local ids, xs, ys = {}, {}, {}
  for i = 1, 1000 do
    local dot = zigame.world.spawn("Dot")
    dot:add("Transform", { position = { i, 0, 0 } })
    dot:add("Sprite", { size = { 8, 8 } })
    ids[i], xs[i], ys[i] = dot.id, i, 0
  end
  self.state.ids, self.state.xs, self.state.ys = ids, xs, ys
end

function on_update(self, dt)
  local s = self.state
  local t = zigame.time.elapsed()
  for i = 1, #s.ids do s.ys[i] = math.sin(t + i) end
  zigame.world.set_many(s.ids, "Transform", "position", s.xs, s.ys) -- z stays as it is
end
```

- `entities` is an array of entity handles or plain ids (`handle.id`, the cheaper of the two).
- A vector field takes one array per lane, `x, y, z` (and `w`), a colour `r, g, b, a`; a number
  or boolean field takes one. String, enum and entity fields are refused: use `get` and `set`.
- `get_many` answers new arrays, or fills the arrays you pass after the field name (elements 1
  to `#entities`) and answers those, so a script that reads every step can reuse its tables.
- `set_many` keeps a lane you pass as `nil`: `set_many(ids, "Transform", "position", nil, ys)`
  moves only y. Every value is checked as `set` checks it (a number field's range, an int's
  whole number, a boolean strictly `true` or `false`), every entity must be alive and have the
  component, and the first wrong one is an error naming it (`Transform.position y[12] must be
  a number (got nil)`, `entities[3] (entity 17) has no Sprite`): nothing is written.
- The arrays are read raw: a metatable on them is not consulted.
- Keep the state in plain arrays and loop with a numeric `for i = 1, #xs`: `ipairs` calls a
  function for every element.

### Shared modules, time, navigation, and app control

| | |
| --- | --- |
| `math.random()` / `math.random(n)` / `math.random(m, n)` | a random number: from 0 to 1, a whole one from 1 to `n`, or from `m` to `n`. Seeded by `project.json`'s `seed`, so a replay draws the same numbers |
| `zigame.require(path)` | load and cache a project-relative `.lua` module (e.g. `"scripts/lib.lua"`); rejects circular dependencies and clears on Stop / hot reload; reads only `.lua` files, never through a symbolic link ("The sandbox") |
| `zigame.time.elapsed()` | elapsed simulation seconds (it stands still while a screen pauses the world) |
| `zigame.time.tick()` | current simulation tick count (it counts every step, paused ones too) |
| `zigame.time.scale()` / `zigame.time.set_scale(s)` | read or set how fast the game runs: slow motion is `set_scale(0.25)`, a quarter speed: how many steps a real second holds, never the length of `dt` ("Time" above) |
| `zigame.time.paused()` | whether a screen froze the world on this frame ("While the world is paused" above) |
| `zigame.app.quit()` | request clean host exit |
| `zigame.nav.find_path(from, to [, opts])` | the way around the walls from one point to another, for an enemy that chases the player or a unit sent somewhere: a deterministic 2D/XZ grid A* path over static `Collider`s and solid `Tilemap` cells; returns array of `{x, y, z}` waypoints or `nil`. `opts`: `{ cell_size, radius, max_nodes, plane = "xz" \| "xy", bounds }`. An end, bound, margin or radius that is not finite or is past 10,000 km (`grid_nav.max_coordinate`) is `nil`, never an error |

```lua
local pickup = zigame.world.spawn("Pickup")
pickup:add("Transform", { position = { x = 0, y = 1, z = 0 } })
pickup:add("MeshRenderer", { mesh = "sphere", material = "gold" })
```

## Logging

| | |
| --- | --- |
| `zigame.log(...)` | one line in the engine log; `print` is the same function |

`zigame.log(...)` writes one line to the engine log (the editor's log drawer, `zigame logs`),
prefixed with the script's path. `print` is the same function — nothing goes to stdout.

## Timers

| | |
| --- | --- |
| `zigame.after(seconds, fn)` | run `fn` once, later |
| `zigame.every(seconds, fn)` | run `fn` every `seconds` |
| `zigame.cancel(handle)` / `handle:cancel()` | stop it |

Both return a handle. Callbacks take no arguments — capture what you need:

```lua
function on_start(self)
  self.state.blink = zigame.every(0.5, function()
    local renderer = self:get("MeshRenderer")
    self:set("MeshRenderer", { visible = not renderer.visible })
  end)
  zigame.after(3, function() self.state.blink:cancel() end)
end
```

Timers belong to the instance that made them: they stop when the script is destroyed, and a
hot reload cancels them (the closures came from the old version of the file — register them
again from the chunk's top level or from `on_reload`).

## Coroutines

| | |
| --- | --- |
| `zigame.spawn(fn)` | run `fn` as a coroutine, stepped once a frame; returns a handle with `cancel()` |
| `zigame.wait(seconds)` | inside a `zigame.spawn` coroutine: pause it for `seconds` of play |

`zigame.spawn(fn)` runs `fn` as a coroutine that is stepped once per frame, and
`zigame.wait(seconds)` suspends it. This is how a sequence reads as a sequence:

```lua
function on_start(self)
  zigame.spawn(function()
    self:set("Light", { intensity = 0 })
    zigame.wait(0.25)
    self:set("Light", { intensity = 4 })
    zigame.wait(0.1)
    self:set("Light", { intensity = 1 })
  end)
end
```

`zigame.spawn` returns a cancel handle. `zigame.wait` only works inside a `zigame.spawn`
coroutine (elsewhere it is an error, never a hang). The plain `coroutine` library is also
available if you want to drive one yourself.

## Events

| | |
| --- | --- |
| `zigame.emit(name [, payload])` | send a custom event with a payload, delivered at the start of the next frame |
| `zigame.on(name, fn [, {predicted = true}])` | listen for an event, the game's own or the engine's (`hit`, `collect`, `enter`, `screen_shown`…); `fn` gets its payload. With `predicted`, on a state-sync client also what its own player did to a coin or a lever before the host has answered (docs/NETWORKING.md → "Predicted actions") |

`zigame.emit(name, payload)` and `zigame.on(name, fn)` are a world-wide bus. Events are
delivered at the **start of the next frame**, in the order they were emitted, to every
listener in the order they subscribed — so an emit during delivery lands on the frame after,
never in a loop.

```lua
-- coin.lua
function on_destroy(self)
  zigame.emit("coin:collected", { id = self.id, value = 10 })
end

-- score.lua
function on_start(self)
  self.state.score = 0
  zigame.on("coin:collected", function(event)
    self.state.score = self.state.score + event.value
    zigame.log("score", self.state.score)
  end)
end
```

The payload is any Lua value (or none) and every listener sees the same table.

**The engine's own events arrive on the same bus**, so a script can listen for what
the data-only behaviours say without any of them knowing it exists:

| name | emitted by | `other` |
| --- | --- | --- |
| `enter` / `exit` / `stay` | `Trigger`, `Checkpoint`, `Switch` | what is inside |
| `hit` | `Hitbox`, `Projectile` (about the victim **and** about the attacker) | the other party |
| `death` | `Health` at zero, `Lifetime` running out | what killed it |
| `collect` | `Collectible` | who took it |
| `timer` | `Timer` | — |
| `variable` | a game variable changed, whoever wrote it | — |
| `arrived` / `loop` | `Mover`, `NavAgent` | — (`value` is the point it came to) |
| `stuck` / `link` | `NavAgent`: it can't get where it was sent; it takes a jump, a drop, a climb, a ladder or a door | — |
| `spawned` | `Spawner` | the new entity (a burst: its first copy, and `value` is how many it made) |
| `fire` | `Shooter` | the projectile |
| `clip_end` | `SpriteAnimator` | — |
| `landed` / `fell` | `CharacterBody` | the ground it landed on |
| `ragdoll_fell` / `ragdoll_settled` / `ragdoll_up` | `Ragdoll`, about what carries it | the entity with the `Ragdoll` |
| `broke` | `Joint` past its `break_force` | the joint's target |
| `respawn` | `Respawn` | — |
| `opened` / `closed` | `Door` | — |
| `ragdoll_hit` | `Ragdoll`: a push rocked it and didn't knock it over; `value` is how hard, kg m/s | the entity with the `Ragdoll` |
| `scene_loading` | `SceneLoader` when its fade starts | — |
| `jumped` / `moved` | `PlayerController` (`moved` once, when it starts moving) | — |
| `saved` / `loaded` | `SaveTrigger` | — |
| `out_of_lives` | `Respawn`, for the death after the last of its `lives` | — |
| `level_started` / `level_completed` / `game_completed` | `Levels` | — (`value` is the level's number) |
| `dawn` / `dusk` | the entity with the `Environment` | — (`value` is the hour): the sun of an `atmosphere` sky rose or set, docs/RENDERING.md → "Lamps at dusk" |
| `screen_shown` / `screen_hidden` | a screen coming up or going down; the payload is `{ screen }`, its name | — |
| `ui_click` | a button of a screen pressed, with no reaction row: `zigame.on("ui_click", function(event) if event.widget == "Play" then ... end end)`. A screen's own `emit_event` row reaches no script. The payload is `{ screen, widget }`, and in a list also `row` (its place) and `item` (its values) | — |
| `emit_event` | a reaction row, heard under the name in its `target` (a script has `zigame.emit`). On a screen only the widget's own rows hear it, and a script listens for the press instead: `zigame.on("ui_click", function(event) if event.widget == "Play" then ... end end)` | — |
| `ui_focus` | a widget of a screen given the focus; the same payload as `ui_click` | — |
| `ui_select` / `ui_activate` | a row of a `List` chosen, or used; the same payload | — |
| `ui_change` / `ui_submit` | a letter typed into a `TextField`, or Enter in it; a slider, a toggle, a tab or a drop-down changed, or a knob let go; the payload is `{ screen, widget, value }`, what it holds now | — |
| `ui_link` | a link in a rich `Text` pressed; the payload is `{ screen, widget, value }`, what the link stands for, and in a list also `row` and `item` | — |
| `ui_menu` | a line of a `ContextMenu` taken; the payload is `{ screen, widget, value }`, the line's value, and of a list's row also `row` and `item` | — |
| `ui_drag`, `ui_drop`, `ui_refuse`, `ui_discard` | something was taken into the hand, put on a slot, refused by one, or let go beside every window; the payload is `{ screen, widget, drag }`, of a list's row also `row` and `item`, and `drag` is what was dragged: `{ list, row, item, value, screen, widget }` (docs/UI.md → "Drag and drop") | — |
| `ui_yes` / `ui_no` | what a row with `"do": "ask"` asked on a screen, answered; `value` is what the question is called, with `row` and `item` as above | — |

```lua
zigame.on("landed", function(event)
  zigame.audio.play("assets/thump.wav")
end)
```

**The engine's own events arrive the same way.** A `Timer` firing, a `Trigger`
being entered, a `Collectible` taken, a `Lifetime` running out and a variable
changing are all events on the same bus, so a script subscribes to them exactly
as it does to its own — and the `Reactions` rows on those components are the
other door onto the same event (docs/PROJECT_FORMAT.md → "Reactions"):

| Event | Emitted by | Payload |
| --- | --- | --- |
| `enter` / `stay` / `exit` | a `Trigger` | `source` (the trigger), `other` (who is inside) |
| `timer` | a `Timer` | `source`, `value` (how many times it has fired) |
| `death` | a `Lifetime` running out | `source` |
| `collect` | a `Collectible` | `source` (the pickup), `other` (the collector), `value` (its amount) |
| `variable` | a game variable changed, whoever wrote it ("The game's variables") | `source` (the entity holding the table), `event` (the variable's name), `value` |
| anything else | `zigame.emit`, or an `emit_event` reaction of a game entity | whatever the emitter said |

```lua
function on_start(self)
  zigame.on("collect", function(event)
    zigame.log("picked up", tostring(event.source), "worth", event.value)
  end)
end
```

Every payload carries `source` and `other` as entity handles (`other` is `nil`
when there is none), `value` as a number, `predicted` as `true` when only a
listener that asked for it hears it, and `event` as the name it was
delivered under. A script's own `zigame.emit` also reaches the reaction rows, so
`{ on = custom, event = "boss:down" }` answers it with no Lua at all.

## The game's variables

The numbers a game keeps — score, lives, coins — live in one `Variables`
component (the templates put it on an entity called `Game`), not in a script's
`self.state`, so the HUD can bind to them, a reaction row can add to them, the
drawer can show them and `zigame test` can assert on them.

| | |
| --- | --- |
| `zigame.vars.get(name)` | read a game variable: the number, the word or the flag; `nil` when the scene has no such variable |
| `zigame.vars.set(name, value)` | write it (a number, a string or a boolean) |
| `zigame.vars.add(name, delta)` | add to a number, and return the new value |

A name the scene does not declare is an **error naming it**, not a new variable:
the component is the list of what this game has, and a typo must not quietly
join it. Add the variable in the drawer, in the scene file, or with the
`set_variable` tool's `declare`.

```lua
function on_start(self)
  zigame.vars.set("coins", 0)
end

function on_update(self, dt)
  if reached_the_chest then zigame.vars.add("coins", 10) end
end
```

A `Label` whose text holds `{coins}` follows the variable on its own — see
docs/HUD.md and docs/PROJECT_FORMAT.md → "Variables".

**A change is heard**, whoever made it: a script, a pickup, a reaction row, the drawer.
`{ on = variable, event = "coins" }` on the entity that holds the table answers it with no Lua, and
so does a script:

```lua
zigame.on("variable", function(change)
  if change.event == "coins" and change.value >= 10 then open_the_gate() end
end)
```

A script runs after the frame's reactions, so its write is heard on the next frame, once however
often the frame wrote it. Writing the value a variable already holds is no change. A game from 1.0.0
goes on hearing only what its reactions and pickups write until you turn `hear_script_variables` on
(docs/PROJECT_FORMAT.md → "Behaviour").

## Script fields

| | |
| --- | --- |
| `zigame.fields { name = default, … }` | at the top of a script: its own tunable values, shown in the inspector and set per entity in the scene; read them as `self.fields.name` |

A script can declare its own tweakable numbers at the top of the file:

```lua
zigame.fields {
  speed  = { 5, min = 0, max = 20, desc = "metres per second" },
  colour = { { 1, 0.8, 0.2, 1 } },
  chatty = true,
  title  = "Hello",
}

function on_update(self, dt)
  local position = self:get("Transform").position
  self:set("Transform", { position = { x = position.x + self.fields.speed * dt } })
end
```

What that buys: the declared fields become **fields of that entity's `Script`
component**. They show in the drawer with their range and their description, the
agent sees them in `get_entity` and can write them with `set_component`, they
are validated against `min`/`max` with a diagnostic that names the range, and
**their values live in the scene file, never in the script** — so two entities
running the same behaviour can have different speeds, and changing one is not
editing code.

- **The shape of an entry** is a value (`chatty = true`), or a table whose first
  item is the default with `min`, `max`, `step`, `desc` and `kind` beside it.
  The kind is inferred from the default — a number, a boolean, a string, a table
  of 2/3/4 numbers (vec2, vec3, colour) — or named outright with
  `kind = "number" | "bool" | "string" | "color" | "vec2" | "vec3" | "entity"`.
- **Read them as `self.fields.<name>`**, a snapshot like `self:get(…)`. **To
  change one from Lua, write the component**, this entity's or another's (example below).
  It is held to `min` and `max` like any field, and Stop puts back what the scene file says.
- **The order is alphabetical.** A Lua table has no order to read back, so the
  fields sort by name; that is what keeps the layout, and therefore every saved
  scene, identical on every machine.
- **Up to 32 fields per script, in 256 bytes**: a number or an entity
  takes 4 bytes, a boolean 1, a vector or a colour 16, a string 33, so
  a whole controller's tunables fit. Past either limit the rest are dropped, with a
  logged warning that says so. The declaration is read *without running the file*, so the
  drawer never has to execute a game to know what to draw.
- **Saving the file re-reads the declaration**, and every value already set is
  carried across by name: renaming a field forgets its value, adding one starts
  it at its declared default.

```lua
zigame.fields { speed = { 5, min = 0, max = 20 } }

function on_start(self)
  self:set("Script", { speed = 9 })
  zigame.log(self.fields.speed) -- 9.0
end
```

## Input

**A game reads ACTIONS, never keys.** `jump`, `fire`, `Horizontal` — what
presses them is `project.json`'s input map (docs/PROJECT_FORMAT.md → "Input
map"), so a person can rebind everything, a gamepad works with no change to any
script, and a recorded session survives the rebinding.

| | |
| --- | --- |
| `zigame.input.action(name)` | is this action down right now |
| `zigame.input.pressed(name)` | it went down this frame |
| `zigame.input.released(name)` | it came up this frame |
| `zigame.input.axis(name)` | an axis action's value, −1…1 (0 when there is no such axis) |
| `zigame.input.down(name)` | the same as `action`, falling back to a raw key |
| `zigame.input.mouse_pos()` | `{x, y}`: the pointer in viewport pixels, from the top left |
| `zigame.input.mouse_delta()` | `{x, y}`: how far the mouse moved this frame (mouse look) |
| `zigame.input.mouse_wheel()` | how far the wheel turned this frame |
| `zigame.input.set_cursor_locked(on)` | capture the mouse for looking around, and let it go; a screen that captures input frees it while it is up. In the editor the lock waits for a click on the playing picture, and `Esc` gives the mouse back without reaching the game (docs/EDITOR.md → "Play and test") |
| `zigame.input.set_cursor_visible(on)` | show or hide the pointer |
| `zigame.input.player(n)` | **player slot `n`'s** input (1 … 16): a table with the same `action`, `pressed`, `released`, `axis` and `down`, read from that slot's own state; `player(1)` is what `zigame.input` reads (docs/NETWORKING.md → "Players") |
| `zigame.input.rumble(pattern [, strength [, pad]])` or `zigame.input.rumble([low [, high [, seconds [, pad]]]])` | shake player 1's controller: a pattern by its name (`hit`, `explosion`, one of the project's), or motors 0…1 and seconds 0…10; `player(2).rumble("hit")` shakes player 2's |
| `zigame.input.feel(action [, kind [, numbers]])` | how the trigger behind an action pushes back from now on: `"resist"`, `"weapon"`, `"buzz"` or `"none"`, with `{ from, to, strength, hertz }`; no kind is as `project.json` says again (docs/PROJECT_FORMAT.md → "Triggers"). `player(2).feel(…)` is player 2's |
| `zigame.input.light([color [, seconds]])` | the light of player 1's controller, `"#ff3300"`: until another, or for up to 60 seconds; nothing is the player's own again (docs/PROJECT_FORMAT.md → "The light"). `player(2).light(…)` is player 2's |
| `zigame.input.local_players([n])` | how many people play at this machine; with `n` (1 … 8), that many do from here on, each on their own controller (docs/PROJECT_FORMAT.md → "Gamepads") |
| `zigame.input.controllers()` | every controller there has been: `{ number, name, player, connected }`, `player` 0 for nobody's. Empty in a network match |
| `zigame.input.device([player])` | what a player pressed last: `"keyboard"`, `"xbox"`, `"playstation"`, `"nintendo"`, `"deck"` or `"touch"`, which is what `{action:jump}` in a text is drawn for (docs/CONTROLS.md → "Button prompts"). `"keyboard"` in a match whose machines all compute the same |
| `zigame.input.move_controller(number, player)` | give a controller to another player (0: nobody); false when there is no such controller or player |
| `zigame.input.seats()` | who holds each player's seat: one row a player from 1, `{ player, device, name }` — `device` 0 for the keyboard (and a phone's touch controls), else the controller's number; an empty seat has only `player` |
| `zigame.input.enter_context(name)` / `zigame.input.leave_context(name)` | turn a context of the input map on and off for this player: what the buttons do while driving (docs/PROJECT_FORMAT.md → "Contexts"); a name the map has not is a script error with the ones it has |
| `zigame.input.in_context(name)` / `zigame.input.contexts()` | whether one is on; the names of all that are |
| `zigame.input.joining()` | the join screen is up: seats are being picked and no player's input reaches the game |
| `zigame.input.join()` | put the join screen up now, every seat empty (a "pick seats again" button); false with one player or in a network match |
| `zigame.input.leave(player)` | that player goes: what drove them is nobody's until a join button on it takes a place again (docs/PROJECT_FORMAT.md → "Joining during play"); false when nobody was there, with one player and in a network match |

A title screen that picks "Two players", and a game that notices when a controller is
pulled out (one that only has to wait for it needs no script: `"lost_controller": "pause"`,
docs/PROJECT_FORMAT.md → "A controller that is gone"):

```lua
zigame.on("two_players", function() zigame.input.local_players(2) end)
zigame.on("controller_left", function(event)   -- event.value: the controller's number
  zigame.ui.show("pause")
end)
```

A game people come to and leave as it runs (`"drop_in": true`, docs/PROJECT_FORMAT.md → "Joining
during play") makes a hero for each and takes it away again:

```lua
local heroes = {}
zigame.on("player_joined", function(event)     -- event.value: the player, from 1
  local hero = zigame.world.spawn_prefab("prefabs/hero.json", { event.value * 2, 1, 0 })
  hero:set("PlayerSlot", { slot = event.value })
  heroes[event.value] = hero
end)
zigame.on("player_left", function(event)
  if heroes[event.value] then heroes[event.value]:destroy_tree() end
  heroes[event.value] = nil
end)
zigame.on("leave_game", function() zigame.input.leave(2) end)   -- a pause menu's "Player 2: leave"
```

In a person's window, a game that becomes two players goes to the **join screen**
(docs/PROJECT_FORMAT.md → "The join screen"); the game hears `players_joined` when
everyone has sat down, and `join_cancelled` when Back left it with nobody seated (the
seats dealt, the project's own number of players: go back to the title). A seat a
keyboard hand holds has `hand` (from 1) and the hand's label as its `name`:

```lua
zigame.on("players_joined", function(event)    -- event.value: how many sat down
  for _, seat in ipairs(zigame.input.seats()) do
    if not seat.device then zigame.vars.set("cpu" .. seat.player, 1) end  -- an empty seat: the computer plays it
  end
end)
zigame.on("join_cancelled", function() zigame.ui.show("title") end)  -- event.value: 0
```

```lua
function on_update(self, dt)
  local transform = self:get("Transform")
  local speed = 4 * dt
  self:set("Transform", {
    position = { x = transform.position.x + zigame.input.axis("Horizontal") * speed },
  })
  if zigame.input.pressed("jump") then zigame.emit("player:jump") end
end
```

**A tap, a hold, a double tap or a combo is an action like any other.** The map says when its
buttons count (docs/PROJECT_FORMAT.md → "Tap, hold and the others"), so a script reads
`pressed("throw")` and never counts frames. **What a button does by what the player is doing** is a
context: the script that knows they got in says so, and every action of that context has its buttons
from the next step.

```lua
function on_update(self, dt)
  local input = zigame.input.player(self:get("PlayerSlot").slot)
  if input.pressed("use") and near_the_car(self) then input.enter_context("driving") end
  if input.pressed("get_out") then input.leave_context("driving") end   -- an action of "driving"
  if input.pressed("fireball") then zigame.emit("fireball") end         -- down, down+right, right, punch
end
```

The twelve actions every project gets without configuring anything are in
docs/PROJECT_FORMAT.md; the ones a script reaches for most are `Horizontal` and
`Vertical` (−1, 0 or 1 from the keyboard, anything in between from a stick),
`jump`, `fire`, `interact` and `pause`.

**Players.** A session has sixteen player slots, each with its own action state fed
from the same input map: `zigame.input` is slot 1 and `zigame.input.player(n)` the
others, so a script that drives player 2's entity reads
`zigame.input.player(2).axis("Horizontal")` — or, generically, the slot its
`PlayerSlot` component names: `zigame.input.player(self:get("PlayerSlot").slot)`.
The functions are the same five and the four of the contexts; `p.pressed("jump")` and
`p:pressed("jump")` both work. A slot outside 1 … 16 is a script error naming the range. A play test drives a
slot with `t.player(2).press("right", 0.5)` and the agent with `inject_input`'s
`player`; a `.replay` row records which slot a press was for (docs/TESTING.md →
"Replays", docs/NETWORKING.md → "Players").

**Rumble** is the one thing `zigame.input` sends the other way:

```lua
zigame.on("hit", function(event)
  if event.source.id == self.id then
    zigame.input.rumble("hit")           -- a pattern by its name
  end
end)
zigame.input.rumble("explosion", 0.5)    -- half as strong
zigame.input.rumble(0.8, 0.4, 0.3)       -- heavy motor, light motor, seconds
zigame.input.rumble(0.6)                 -- both motors at 0.6 for 0.25 s
zigame.input.rumble{ pattern = "shot", strength = 0.8, pad = 2 }
zigame.input.rumble{ right = 1, seconds = 0.1 }   -- the right trigger alone
```

The patterns are the engine's (`tap`, `bump`, `hit`, `hurt`, `shot`, `explosion`,
`heartbeat`, `rattle`, `quake`, `win`, `lose`) and the project's own (`input.rumbles`,
docs/PROJECT_FORMAT.md → "Rumble"). One number drives both motors; missing ones
default. `pad` (the last argument,
counted from 1) picks one controller; without it the rumble is player 1's, which
in a one-player game is every connected controller. A pattern there is none of and a value out of
range are script errors that say what there is and name the rule (`zigame.input.rumble: low is a
strength from 0 to 1`), never a
silent clamp. **It returns nothing, on purpose**: whether a pad was plugged in is
the host's business, and a script that could branch on it would make the same
replay play differently on a desk with a controller. Every call is a `rumble`
row in the event trace (about this script's entity), so a play test checks it
with `t.rumbles()`; a project with `"input": { "haptics": false }` records the
row and sends nothing (docs/PROJECT_FORMAT.md → "Rumble").

⚠ **Reading a raw key is deprecated.** `zigame.input.down("Space")`,
`.pressed("W")` and `.released("Escape")` still answer — an action is looked up
first and a key second — but a key cannot be rebound, a controller cannot press
one, and `zigame check` names any script that asks for one:

> `scripts/player.lua:12: reads the key "Space" directly; bind an action in project.json "input" and use zigame.input.action("jump") (docs/PROJECT_FORMAT.md -> "Input map")`

In the editor the input reaches scripts only while the preview owns it (pointer
over the preview or the preview clicked, and the scene playing); the standalone
window (`zigame run`) always feeds it. Both feed the keyboard, every connected
controller and the mouse's movement, and both apply the same map.

## A player's own controls and options

What the player changed for themselves, whoever's page they did it on
(docs/CONTROLS.md). The engine's own pages need no script; these are for a game
that draws its own, or shows something only to those who asked for it.

| Function | What it does |
| --- | --- |
| `zigame.player.option(name [, value [, player]])` | what a player chose: true or false, a number, or a word (`"deutan"`); with `value`, that from now on. docs/CONTROLS.md lists the names; a wrong one, or a value it cannot be, is a script error |
| `zigame.player.options([player])` | every option by its name |
| `zigame.player.controls([wanted])` | the rows of the controls page: `{ name, actions, keyboard, pad, changed, once, clash, one_hand }`, the last one where this player's one hand finds it (docs/CONTROLS.md → "One hand"), the buttons in order. With `wanted`, a table, a control gets another key or button first: `control` (`"Jump"`, or the action `"jump"`) and `input` (`"K"`, `"Mouse2"`, `"west"`; `""` with `device` clears it), `slot` (2 for the second one), `way` when another control has it (`"swap"`, `"take"`, `"both"`), `once`, `reset`, `player`. A refusal leaves everything as it was and answers nil and why |
| `zigame.player.listen(device [, player])` | "press a key" for a page of your own: ask it every frame while the page waits. nil until something was pressed on the `"keyboard"` (the mouse too) or the `"pad"`, then once its name, which `controls` takes as `input`; false when they gave up (Esc, Start, a tap on the glass, ten seconds). A frame without a call ends the wait, and no menu hears what is pressed in it |
| `zigame.player.reset([what [, player]])` | back to the game as it is: `"controls"`, `"options"` or, with nothing, both |
| `zigame.player.read_aloud(text [, { now = true }])` | say this to a player who has the menus read aloud (docs/CONTROLS.md → "Read aloud"): after what is being said, or instead of it. For what only the picture tells. Nothing for anybody else, and it answers nothing |
| `zigame.subtitles.say(text [, options])` | a subtitle with no sound of its own (docs/AUDIO.md → "Subtitles"): `speaker`, `seconds` (as long as it takes to read when left out), `from`, an entity or a `{x, y, z}` it comes from. In the size and the box the player chose, and not shown to one who has subtitles off |
| `zigame.subtitles.clear()` | the lines that are up go, and those of a sound that were still to come |

```lua
-- somebody across the room, for those who do not hear them too
zigame.subtitles.say("Who is there?", { speaker = "Guard", from = guard })

local rows, why = zigame.player.controls{ control = "Jump", input = "K" }
if not rows then zigame.ui.set_text("keys", "Notice", why) end   -- K is "Map"'s already: …

-- a row of our own page was clicked: what they press next is its key
function on_update(self, dt)
  if not self.asking then return end
  local heard = zigame.player.listen("keyboard")
  if heard then zigame.player.controls{ control = self.asking, input = heard, way = "swap" } end
  if heard ~= nil then self.asking = nil end
end
```

A script that asks is told the same in a replay: a recording holds what the
players had changed when it began. In a lockstep or rollback match every machine
must compute the same, so every option there answers the game's own value,
`controls` is empty and `listen` gives up at once; in state sync a script hears
of this machine's own player.

## Physics

Everything about a body is component data — `self:set("RigidBody", { gravity_scale = 0 })`
works with no binding code — so `zigame.physics` is only the things a component cannot
express: a push, a velocity, a ray, and driving a character.

| | |
| --- | --- |
| `zigame.physics.apply_impulse(entity, {x, y, z})` | an instantaneous push, newton-seconds |
| `zigame.physics.set_velocity(entity, {x, y, z})` | metres per second |
| `zigame.physics.get_velocity(entity)` / `.velocity(entity)` | `{x, y, z}`, or `nil` for something that does not move |
| `zigame.physics.apply_force(entity, {x, y, z})` | a push in newtons for this step; call it every frame for a steady one (a wind, a thruster) |
| `zigame.physics.apply_force_at_point(entity, force, point)` | the same at a world point, so it turns the body too |
| `zigame.physics.apply_impulse_at_point(entity, impulse, point)` | an instantaneous push at a world point |
| `zigame.physics.apply_torque(entity, {x, y, z})` | a turning push for this step, newton-metres |
| `zigame.physics.apply_angular_impulse(entity, {x, y, z})` | an instantaneous spin |
| `zigame.physics.set_angular_velocity(entity, {x, y, z})` | how fast it spins, radians per second about each axis |
| `zigame.physics.get_angular_velocity(entity)` / `zigame.physics.angular_velocity(entity)` | `{x, y, z}`, or `nil` for something that does not move |
| `zigame.physics.teleport(entity, {x, y, z} [, rotation])` | put a body at a world position at once (a respawn, a portal), with a quaternion `{x =, y =, z =, w =}` if it turns; returns whether it moved |
| `zigame.physics.gravity()` / `zigame.physics.set_gravity({x, y, z})` | read or set the world's gravity, metres per second squared |
| `zigame.physics.raycast(origin, direction, max_distance [, filter])` | `{entity, point, normal, distance}` or `nil`; `direction` need not be normalised, `max_distance` defaults to 1000; the filter is docs/PHYSICS.md's (`layer`, `ignore`, …). A character with a `Ragdoll` is hit bone by bone, and the hit says where: `part`, `bone`, `region` (`"head"`, `"left arm"`) and `ragdoll`, its model (`raycast_all` and `sphere_cast` too) |
| `zigame.physics.raycast_all(origin, direction [, max_distance [, filter]])` | every hit along the ray, the closest first: an array of `{entity, point, normal, distance}`, at most 64 |
| `zigame.physics.sphere_cast(origin, radius, direction [, max_distance [, filter]])` | a thick ray: the first thing a moving sphere would touch, `{entity, point, normal, distance}` or `nil` |
| `zigame.physics.overlap_sphere(center, radius [, filter])` | every body inside a sphere right now, an array of entity handles (an explosion, who is near) |
| `zigame.physics.overlap_box(center, half_extents [, rotation] [, filter])` | every body inside a box right now, an array of entity handles |
| `raycast(…, { as_seen_by = slot })`, `overlap_sphere(…, { as_seen_by = slot })` | **lag compensation** (docs/NETWORKING.md → "Lag compensation"): in a state-sync match the host tests the other players where that slot's client drew them when it pressed this frame (rewound up to `rewind_max_ms`), the rest of the world as it is; a ray names the `bone` of a character with a `Ragdoll` that they had in their sights; a client gets `nil` (an empty list) — the hit is the host's. Offline it is the plain query. In a project with `net.fair_hits` all five queries take it, and everything that is sent and moves is met where that player saw it, cover respected (docs/NETWORKING.md → "Fair hits") |
| `zigame.physics.move(entity, {x, y, z})` | the horizontal speed a `CharacterBody` walks at, **relative to what it stands on**: on a moving platform the engine adds the platform's motion itself (docs/PHYSICS.md → "Moving platforms") — never add it |
| `zigame.physics.jump(entity, speed)` | leave the ground at `speed` m/s above the ground's own speed: a jump off a moving platform keeps the platform's velocity until it lands |
| `zigame.physics.is_grounded(entity)` | whether it is standing on the ground: `true`/`false`, or `nil` if it is not a character |
| `zigame.physics.crouch(entity, true\|false)` | ask a `CharacterBody` to crouch (its top comes down to `crouch_height`, the feet stay) or to stand up, which waits by itself while something is overhead (docs/PHYSICS.md → "Crouching"). `true` when it reached a character |
| `zigame.physics.is_crouched(entity)` | whether it is down **now** — still `true` for one that wants to stand under a low ceiling; `nil` if it is not a character |
| `zigame.physics.ground(entity)` | `{grounded, entity, normal, velocity}` — **what it is standing on**; `entity` is `nil` in the air, `normal` is the surface, `velocity` how fast it moves under the feet (zero in the air; already carried — read it, never add it). `nil` for something that is not a character |
| `zigame.physics.wall(entity)` | `{touching, entity, normal}`: the steep wall a character is against (a wall jump); `nil` without a `CharacterBody` |
| `zigame.physics.overlaps(a, b)` | `true` while the two are touching |
| `zigame.physics.break_now(entity)` | shatter a `Breakable` now; returns how many pieces, or `nil` |
| `zigame.physics.joint(entity)` | `{value, broken}` — a `Joint` as the last step left it: a hinge's angle in degrees, a slider's position or a distance joint's length in metres. `nil` without a `Joint` |
| `zigame.physics.vehicle(entity)` | `{speed, rpm, gear, wheels_down}` — a `Vehicle`'s gauges (speed in m/s along its forward, `gear` negative in reverse). `nil` without a `Vehicle` |
| `zigame.ragdoll.set_pose(root, {part = pose, …})` | **an active ragdoll's pose by part name** (docs/PHYSICS.md → "Active ragdolls"): a number is a hinge's angle in degrees (`ForearmLeft = 90`), three numbers a cone's degrees about the part's own axes (`UpperArmRight = {0, 60, 0}`), `{angle = …, strength = …}` or `{degrees = {…}, strength = …}` with a per-joint strength, `false` back to the rest pose. Live state, gone at Stop. An error names a part the ragdoll does not have |
| `zigame.ragdoll.strength(root, s)` / `.balance(root, b)` | the `ActiveRagdoll`'s dials, 0 to 2 (held to that range), on a doll's root or a skinned character |
| `zigame.ragdoll.limp(root, true\|false)` | go limp (an ordinary ragdoll), or stand back up |
| `zigame.ragdoll.fall(entity [, push [, part [, point]]])` | **a skinned character goes limp now** (`Ragdoll` on it or on its model; docs/PHYSICS.md → "A character that falls"), every bone as fast as it was, and `push`ed: kg m/s in the world, on a part named by bone (`"LeftHand"`), by place (`"head"`, `"left arm"`) or by a hit's `part`, at a point of the world. One that lies is only pushed. Returns whether it falls: `false` on a client for a character the host sends, where this, `push` and `get_up` do nothing (docs/NETWORKING.md → "Characters that fall") |
| `zigame.ragdoll.push(entity, push [, part [, point]])` | the same push without the order to fall: a light one rocks that part and what hangs from it, over whatever clip plays, and a hard one knocks it over (docs/PHYSICS.md → "A push that doesn't knock it over"). Returns whether it falls |
| `zigame.ragdoll.get_up(entity)` | from where it lies, by the clip for the side it lies on, as soon as there is room to stand; `false` when it doesn't lie. Put elsewhere by `teleport` in the same frame, before or after, it gets up there (a respawn). `fall`, `push` and `get_up` answer `false` for a character that is gone, and for one a film has (docs/STORY.md → "Somebody who falls") |
| `zigame.ragdoll.state(entity)` | a `Ragdoll`'s `{state, side, settled, no_room, time, position, limp, standing}` (`state` is `"animated"`, `"limp"` or `"getting_up"`, `position` the pelvis, `no_room` that it should be getting up and has no room to stand, which only the host knows), with `strength` and `balance` when it stands by an `ActiveRagdoll`; or an `ActiveRagdoll` root's `{standing, strength, balance, limp}`; `nil` without either |
| `zigame.ragdoll.held(hand)` | the entity a `Grab` hand is holding, or `nil` |

Vectors accept `{x = …, y = …, z = …}`, `{1, 2, 3}` or three loose numbers, and come
back carrying both spellings — the same convention component vector fields use.

**A platformer player.** A `CharacterBody` is an upright capsule that walks, climbs
steps and never tips over. `move` sets the horizontal speed and is sticky, so calling
it every frame with the current input is the whole of "walk and stop"; `jump` sets the
upward speed and does not check the ground itself, so gating it on `is_grounded` is
what gives you a single jump.

```lua
-- scripts/player.lua, on an entity with a Transform and a CharacterBody
function on_update(self, dt)
  local h = zigame.input.axis("Horizontal")
  zigame.physics.move(self.id, { x = h * 6, y = 0, z = 0 })
  if zigame.input.pressed("Space") and zigame.physics.is_grounded(self.id) then
    zigame.physics.jump(self.id, 7)
  end
end
```

**Collecting coins.** A `RigidBody` with `is_trigger = true` overlaps without pushing
and still reports contacts, including with characters:

```lua
function on_start(self)
  self.state.score = 0
  zigame.on("collision", function(event)
    if not event.began then return end
    local other = event.a.id == self.id and event.b or event.a
    if other:get("Tag") and other:get("Tag").value == "coin" then
      self.state.score = self.state.score + 1
      zigame.world.destroy(other)
      self:set("Label", { text = "Score: " .. self.state.score })
    end
  end)
end
```

A `collision` event carries `a`, `b` (entity handles), `began` (a contact starting or
ending), `point` and `normal`; an ended contact has no point or normal. `docs/PHYSICS.md`
is the full reference — components, units, the tick order and the 2D switch.

## Procedural worlds

The `Planet` and `TerrainVolume` a scene carries (docs/PROCGEN.md) take a gameplay edit
from a script — a shovel, an explosion, a builder:

| Call | Answers |
| --- | --- |
| `zigame.planet.dig(x, y, z, r)` or `dig({x=, y=, z=}, r)` | makes a sphere of `r` metres (1 by default) air, in whichever world holds the world point; how many of the finest chunks it reaches (the same on every machine, wherever its camera is), 0 when no world is there |
| `zigame.planet.fill(x, y, z, r)` | the same sphere made rock |
| `zigame.planet.smooth(x, y, z, r)` | the same sphere smoothed |
| `zigame.planet.dig_box(center, half_extents)` | carves an axis-aligned box; the finest chunks it reaches |
| `zigame.planet.fill_box(center, half_extents)` | fills an axis-aligned box; the finest chunks it reaches |
| `zigame.planet.density(x, y, z)` | the density at a world point: negative inside rock, positive in air, about 0 on the surface; `nil` where no world is |
| `zigame.planet.biome(x, y, z)` | biome index (`0..7`) at a world point, or `nil` |
| `zigame.planet.normal(x, y, z)` | outward surface normal `{x, y, z}` from the density gradient, or `nil` |
| `zigame.planet.ground(x, y, z)` | the ground under the point (over it, when the point is in rock) along the world's up there — a planet's radius, a volume's +Y — digs included, as `{x, y, z}`; from orbit too; `nil` when there is no world. A volume that cuts a landscape (`cuts_terrain`) answers this, `normal`, `biome` and `up` over its own square alone: around it ask `zigame.terrain` |
| `zigame.planet.up(x, y, z)` | the world's up at the point: away from a planet's centre, a volume's +Y |
| `zigame.planet.structures()` | every ruin the worlds placed by rule (docs/PROCGEN.md → "Structures by rule"): `{x, y, z, pieces}` each, in world space, in placement order |
| `zigame.planet.nearest_structure(x, y, z)` | the structure nearest the point: `{x, y, z, pieces, index, distance}`, or `nil` |
| `zigame.terrain.height(x, z [, entity])` | world Y height of a `Terrain` at `(x, z)`, from its noise or its height map, or `nil` off it; where a volume is set into the map (docs/PROCGEN.md → "A volume set into a height map"), of the topmost ground there: down in a pit, on the hill over a tunnel |
| `zigame.terrain.normal(x, z [, entity])` | world-space unit surface normal `{x, y, z}` of a `Terrain` there, of the same ground, or `nil` |
| `zigame.water.height(x, z [, entity])` | how high the surface of a `Water` is at `(x, z)` right now, by its large waves and its tide; of the highest there, or of that one; `nil` where none is. As drawn, but for the small waves of `chop` and a project's own `fn water_height` (docs/RENDERING.md → "How high it is") |
| `zigame.water.depth(place [, entity])` | metres of water over a place `{x, y, z}`: 0 in the dry, and under the floor of a water that is not that deep (`Water.depth`) |
| `zigame.water.at(place [, entity])` | the water the place is in: `{entity, height, depth, normal, current}`, `normal` being how its surface leans there and `current` where it carries what floats, metres a second; `nil` in the dry |

A script's edit is the running game's, like every change a script makes: nothing is written
and Stop forgets it. **In a state-sync match the host digs**: on a client `dig`, `fill`,
`smooth` and the boxes answer 0, and the change comes a round trip later, in every world of the
scene (docs/PROCGEN.md → "Edits over the network"). The person's and the agent's edits while
stopped go through the `edit_planet` tool and are saved with the project. A read-only chunk (the
console's watch, `eval`) may read `density` and not dig.

## Audio

Sound attached to an entity is component data, so it needs no binding:
`self:set("AudioSource", { clip = "assets/hum.ogg", looping = true })` plays it, and
setting `play_on_start` back to `true` on a stopped source replays it. For a sound with
no entity behind it — a pickup, a UI click — play it and keep the handle to change it:

| | |
| --- | --- |
| `zigame.audio.play(path [, opts])` | play a sound once, mixed flat; returns its handle (0: it did not play) |
| `zigame.audio.play_at(path, {x, y, z} [, opts])` | the same, placed in the world |
| `zigame.audio.stop_all()` | cut every sound |
| `zigame.audio.stop(handle)` | stop one sound |
| `zigame.audio.is_playing(handle)` | whether it is still sounding |
| `zigame.audio.set_paused(handle, on)` | pause one sound, or go on |
| `zigame.audio.set_volume(handle, volume)` | how loud one playing sound is, linear |
| `zigame.audio.set_pitch(handle, pitch)` | its pitch, a ratio: 2 is an octave up |
| `zigame.audio.set_position(handle, {x, y, z})` | move a sound `play_at` placed |
| `zigame.audio.set_bus_volume(bus, volume)` | one mixer slider |
| `zigame.audio.get_bus_volume(bus)` | a bus's volume, or `nil` with no audio |
| `zigame.audio.set_bus_paused(bus, on)` / `zigame.audio.is_bus_paused(bus)` | pause a whole bus (every `sfx`), and ask |

`opts` is `{ volume = 1, pitch = 1, bus = "sfx" }` (any key may be omitted) and `bus` is
a **name**: the five that always exist (`master`, `sfx`, `music`, `ui`, `voice`) or one
the project declares under `"audio"` in `project.json` — anything else is an error
saying which ones do exist. `set_bus_volume` takes the same names, and `"master"` is a
multiplier over all the others. Volumes are linear gain (0 silent, 1 as recorded);
pitch is a ratio.

```lua
function on_update(self, dt)
  if zigame.input.pressed("Space") then
    zigame.audio.play("assets/jump.wav", { volume = 0.8 })
  end
end
```

Audio runs **last** in the frame, after scripts, so a sound asked for in `on_update` is
in that same frame's mix. In a session with no working audio engine these calls do
nothing rather than fail the script. The full reference, including spatial sound and the
device rule, is `docs/AUDIO.md`.

## Cues

A hit's sparks, its thud and the flinch that goes with it are **one cue**: a file,
`cues/hit.cue.json` (docs/PROJECT_FORMAT.md → "Cues"), played by name. In a match every machine that
should see it does, once, at the right moment, for a few bytes; a game for one player uses the same
call.

| | |
| --- | --- |
| `zigame.cue(name)` | play it about this script's entity |
| `zigame.cue(name, entity)` | about another |
| `zigame.cue(name, { … })` | with `at` (a place), `entity`, `normal` (which way its effect points), `seed`, `scale`, `to` (one player's slot) |
| `zigame.on("cue", fn)` | one was played on this machine: `{name, at, seed, scale}`, with `entity` and `normal` when it had them |

The answer is the cue's number, or `nil` and why it was not played. `name` may be the path of a
sound, a prefab or an effect file, for a cue of that alone.

```lua
zigame.on("collision", function(event)
  if event.began then zigame.cue("thud", { at = event.point, normal = event.normal }) end
end)

-- What only this player feels: the camera shakes when something blows up near it.
zigame.on("cue", function(cue)
  if cue.name == "boom" then zigame.camera.shake(0.3, 0.4) end
end)
```

A cue is for the eye and the ear: nothing a rule reads may hang on it, and a script changes no game
state in its `cue` handler, because which cues a machine plays depends on who is looking.

## Saving the game

| | |
| --- | --- |
| `zigame.save.write(slot)` | write the game to a slot; true when it landed |
| `zigame.save.read(slot)` | read one back into the live world |
| `zigame.save.list()` | the slot names, as an array, newest first (by the file's modified time) |
| `zigame.save.delete(slot)` | throw one away |
| `zigame.save.on_load(fn)` | call `fn(saved)` each time a save has been loaded, with what the save said |

A save holds the scene's game variables and every entity carrying a `Persist`
component, with all of its components (docs/PROJECT_FORMAT.md → "Saves"). A slot
is a **name**, not a path: letters, digits, `.`, `-` and `_`.

```lua
function on_update(self, dt)
  if zigame.input.pressed("interact") then
    if zigame.save.write("quick") then zigame.log("saved") end
  end
end

-- A continue button, from the slot list.
local slots = zigame.save.list()
if #slots > 0 then zigame.save.read(slots[1]) end
```

Every call **answers** rather than throwing: a game must not die because a disk
is full, and a script run without a session (a unit test) gets `false` and an
empty list. Loading replaces entities, so it happens at the end of the frame,
not in the middle of one — the values a script reads after calling `read` are
this frame's, and the loaded ones arrive on the next.

A save keeps `self.state` as plain data. A state that holds itself (`self.state.me =
self.state`, or any table that leads back to one around it) or is larger than a save may be
(8 MiB, after at most ~4 million entries looked at: a table kept under several keys is
written once per key) is not written: `write` answers `false` and why, as a second value —
`local ok, why = zigame.save.write("quick")`. So is a game whose save could not be loaded
again: more than 64 MiB, or more than 8 MiB without its changed fur. So is one the disk has
no room for, and on Windows one whose slot another program keeps open: `write` waits about four
seconds for it first. The save before stays in the slot each time. Before, eight keys back to the
root asked for 8^16 rows and hung the game. The `save_game` op (the editor, the CLI, the
agent's tool) refuses the same state as a bad field, with the reason in the log. A slot that
holds a save of a newer zigame is not written over either: `write` answers `false` and why.

Nothing here is needed for the common case: `save_game` and `load_game` are
reaction actions, and a `SaveTrigger` is a save point you walk into. Reach for
Lua when the moment to save is something only a script knows.

### A save from an older version of the game

A player's save holds the game as it was that day. The engine brings its own part forward: its
files, and components and fields that have another name now. What your scripts keep in
`self.state` and in the game's variables is the game's to bring forward.
`zigame.save.on_load(fn)` calls `fn(saved)` each time a save has been loaded, before any script
runs again:

```lua
function on_start(self)
  self.state.gold = 0
  zigame.save.on_load(function(saved)
    -- Version 1 of the game called it coins. A save of zigame 1.0.0 names no version.
    if saved.version == nil or saved.version == "1" then
      self.state.gold = self.state.coins or self.state.gold or 0
      self.state.coins = nil
    end
  end)
end
```

| | |
| --- | --- |
| `saved.version` | the game's own `version` in `project.json` when it was saved; `nil` when it had none, and in every save zigame 1.0.0 wrote, because it left the version out |
| `saved.engine` | the zigame that wrote it |
| `saved.scene`, `saved.playtime` | the scene it was saved in, and the seconds played |
| `saved.variables` | each game variable by name: a number, a text or true/false |
| `saved.entities` | an array of the saved entities: `id` and `parent` (the ids they have now), `key`, `name`, `components`, `state` |

`saved` is what the save said, so what the game has no place for any more is still in it. Every
script that asked gets the same table: read it, and change your own state. A script whose entity
came with the save is called right after its `on_start`.

Give the game a new `version` (Settings → Game → Project details) each time players get one, or a
script can't tell two apart. Keep a save of each as a sample, and `zigame saves <dir> check` says
what a player would still lose (docs/PROJECT_FORMAT.md → "Sample saves").

## Particles

An emitter is component data like any other — start, stop or retune a fountain with
`self:set("ParticleEmitter", { playing = true })` or `self:set("ParticleEmitter", { rate =
40, color_start = { 1, 0.8, 0.3, 1 } })` — plus calls for the things a field cannot
express, the first of them firing the emitter's `burst` count on demand, whatever `playing` is:

| | |
| --- | --- |
| `zigame.particles.burst(entity)` | fire `ParticleEmitter.burst` particles right now |
| `zigame.particles.burst_at(entity, {x, y, z} [, count])` | emit at a world point instead: one emitter serves every impact (`count` in place of its `burst`) |
| `zigame.particles.clear(entity)` | remove its live particles at once |
| `zigame.particles.count(entity)` | how many are alive now (CPU emitters) |

`entity` is a handle or a raw id, the same convention every other `zigame.*` call taking an
entity uses. A coin that pops a burst of sparks when collected, and stays inert (no
continuous `rate` emission) until then:

```lua
-- scripts/coin.lua, on an entity with a ParticleEmitter (rate = 0, burst = 12, playing = true)
function on_start(self)
  self.state.watch = zigame.every(0.25, function()
    local player = zigame.world.find("Player")
    if not player then return end
    local here, there = self:get("Transform").position, player:get("Transform").position
    local dx, dy, dz = here.x - there.x, here.y - there.y, here.z - there.z
    if math.sqrt(dx * dx + dy * dy + dz * dz) < 1.0 then
      zigame.particles.burst(self)
      self:set("MeshRenderer", { visible = false })
      self.state.watch:cancel()
      zigame.after(1.0, function() zigame.world.destroy(self) end) -- let the sparks finish
    end
  end)
end
```

Runtime particles are not scene data — a `ParticleEmitter`'s live particles reset on Stop
and on a scene reload, same as physics bodies and script state, and are never written to the
saved scene file. The full reference, including the simulation model and the GPU billboard
pipeline, is `docs/RENDERING.md` → "Particles".

## Effects

An effect (fire, an explosion, a slash) is a file, `effects/<name>.effect.json`, or one of the
engine's ready set (docs/EFFECTS.md). An entity can carry one in its `Effect` component, and a script
turns it on like any other field: `self:set("Effect", { playing = true })`. What happens at a moment
and belongs to nobody (a hit, a blast) is played by name:

| | |
| --- | --- |
| `zigame.effects.play(name [, where] [, opts])` | play a fire, an explosion, smoke, sparks, a torch, any effect by its name, and get its handle. `where` is an entity (it moves with it) or a place `{x, y, z}` |
| `zigame.effects.stop(handle [, now])` | what lives finishes; with `now` it is gone at once |
| `zigame.effects.set(handle, setting, value)` | change a setting while it plays; or `set(handle, { strength = 2, color = "#66ccff" })`. `target` is one too, and `nil` puts it back to the file's |
| `zigame.effects.move(handle, place [, opts])` | put it elsewhere; `normal`, `facing` or `rotation` in `opts` turns it |
| `zigame.effects.seek(handle, seconds)` | jump to a moment of it |
| `zigame.effects.playing(handle)` | whether it still plays |
| `zigame.effects.count()` | how many play |
| `zigame.effects.list()` | the names there are: the project's files and the ready set |
| `zigame.effects.load(name, ...)` | read them now, so the first of each to play does not stop the picture for a moment. Only for names that come from a variable: one written in a `play` call is read as the script loads |
| `zigame.effects.shake_share([share])`, `zigame.effects.flash_share([share])` | how much of either effects do, `0` (none) to `1`: the game's own say, on top of the player's options of those names (docs/CONTROLS.md), which effects follow by themselves. Answers what it is; it stays until the game closes |
| `zigame.effects.simple([on])` | `true` draws effects the simple way, for a small graphics card (docs/EFFECTS.md -> "In a browser"): no flowing smoke, nothing that bends, fewer lights. A browser starts that way. Answers whether they are |

The `opts` of `play`, all of them optional:

| | |
| --- | --- |
| `at`, `entity`, `bone` | a place; the entity it moves with; a bone of that entity, by name |
| `offset` | metres from the entity or the bone, turned with it |
| `normal` | the way out of the surface it hit: its up points there |
| `facing`, `rotation` | the way it looks (`{x, y, z}`), or a quaternion `{x, y, z, w}` |
| `target` | an entity or a place |
| `size`, `speed`, `seed`, `from` | twice as large; twice as fast; its dice; seconds it has already played |
| `weather_wind` | how much of the weather's wind it is in: 1, or 0 for indoors |
| any setting of the file | a number, `"#rrggbb"`, or `{r, g, b}` |

```lua
function on_start(self)
  self.state.aura = zigame.effects.play("fire", self, { bone = "hand.R", color = "#8a5cff" })
end

local function shoot(from, direction)
  local hit = zigame.physics.raycast(from, direction, 60)
  if hit then zigame.effects.play("fire", { at = hit.point, normal = hit.normal, size = 0.3 }) end
end
```

A name or a setting that does not exist is an error that names the nearest real one. The answers
(`playing`, `count`, the handles) follow from the script's own calls and the effect's length, never
from a camera, and a frame that runs again after a rollback gets the answers it got the first time. So a
game played over the network may use them; the particles themselves are only drawn, and are the same on
every machine.

## Navigation

A `NavAgent` (docs/NAVIGATION.md) finds its own way to its `target` or along its `points` with no
script. `zigame.nav.*` sends one somewhere else, says how it does, and answers questions about the
ground and the ways over it. A place is `{ x =, y =, z = }` or an entity (a handle or an id):

| | |
| --- | --- |
| `zigame.nav.go_to(entity, place [, opts])` | send an agent (an NPC, an enemy) to a place, or have it follow an entity, such as the player, from now on. `opts`: `{ speed =, stop_distance = }` in metres. An error on an entity without a `NavAgent` |
| `zigame.nav.stop(entity)` | the agent stands still and forgets where it was going; a `Mover` whose waypoints it walks is switched off |
| `zigame.nav.state(entity)` | how an agent does, and why it does not move: `{ state =, why =, left =, goal =, link =, next_point = }`, where `state` is `"idle"`, `"finding"`, `"walking"`, `"crossing"`, `"arrived"` or `"stuck"`, `why` the reason it waits or is stuck, and `left` the metres still to walk (to a far goal partly as the crow flies); `nil` without a `NavAgent` |
| `zigame.nav.nearest(place [, opts])` | the nearest place somebody can stand, or `nil` when there is none within `opts.within` metres (4) of it, or of the sides of a solid entity |
| `zigame.nav.route(from, to [, opts])` | the way on foot from one place to another: an array of corners `{ x, y, z, how = }` (`how` is `"walk"`, `"jump"`, `"drop"`, `"climb"`, `"ladder"`, `"door"` or `"custom"`), then whether it gets all the way, then its metres; `nil` when `from` is on no ground |
| `zigame.nav.distance(from, to [, opts])` | how far it is on foot by the cheapest way, in metres, or `nil` when none leads there |
| `zigame.nav.can_reach(from, to [, opts])` | whether somebody can walk there: `true` or `false`. Costs less than `distance`, as any way will do |
| `zigame.nav.random(place, radius [, opts])` | a random place within `radius` metres of walking, to wander to, and how far it is; drawn from `math.random` |
| `zigame.nav.best_spot(place [, opts])` | the best place near one to hide from somebody (`hidden_from`), to see somebody (`sees`) or to keep a distance (`range`), for an enemy that takes cover from the player; and how far it is, or `nil` when no place is true to all of it |

`opts` also says whose way it is: `entity`, or `radius`, `height`, `jump_far`, `jump_up` and `drop` for
somebody who is not there. All of it, and `best_spot`'s wishes: docs/NAVIGATION.md → "Asking".

```lua
-- guard.lua: hears a noise and runs there, when a way leads there
function on_start(self)
  zigame.on("noise", function(event)
    if zigame.nav.can_reach(self, event.place) then
      zigame.nav.go_to(self, event.place, { speed = 5 })
    end
  end)
end
```

## Crowds

A `Crowd` (docs/SCALE.md) is component data — retune it with `self:set("Crowd", { speed = 4 })`
— but its units are rows outside the ECS, so a script reaches them through `zigame.crowd.*`.
`crowd` is the entity carrying the component (a handle or an id); a session with no crowds, or an
entity without one, answers nothing (0, `{}`, `nil`) rather than failing the script:

| | |
| --- | --- |
| `zigame.crowd.count(crowd)` | live units |
| `zigame.crowd.spawn(crowd, count [, {x, y, z} [, radius]])` | units in a disc on the ground (at the crowd entity when no point is given), up to the capacity; how many fit |
| `zigame.crowd.in_radius(crowd, {x, y, z}, radius [, max])` | an array of `{id, x, y, z, health}`, at most `max` (64) of them |
| `zigame.crowd.in_cone(crowd, apex, {x, z}, radius, angle_degrees [, max])` | the rows within `radius` of the apex and `angle_degrees / 2` either side of the direction (`{x, y, z}` works too; y is ignored) |
| `zigame.crowd.count_in(crowd, corner, corner)` | live units in the box between two points on the ground |
| `zigame.crowd.raycast(crowd, origin, direction, max_distance [, hit_radius])` | the first unit along a ray on the ground, or `nil` |
| `zigame.crowd.damage(crowd, {x, y, z}, radius [, amount])` | hurt every unit in the 3D sphere (`amount` 0 or omitted kills); how many were hit. The dead are reaped by this frame's crowd step, firing `zigame.on("crowd_death", fn)` (`{crowd, unit, x, y, z, more}`) and `crowd_death` trace rows |
| `zigame.crowd.damage_unit(crowd, id [, amount])` | deal `amount` damage (0 or omitted kills) to a single unit by stable id; `false` if gone |
| `zigame.crowd.kill(crowd, id)` | one unit by id; `false` when it is already gone |
| `zigame.crowd.clear(crowd)` | remove all live units immediately without emitting death records; returns count removed |
| `zigame.crowd.set_target(crowd, pos_or_nil)` | override (or clear with `nil`) the flow-field target directly from Lua |
| `zigame.crowd.flow_at(crowd, pos)` | sample flow-field steering direction `{x, z}` at a world point, or `nil` outside the field |
| `zigame.crowd.unit(crowd, id)` | one `{id, x, y, z, health}`, or `nil` — an id is stable for the unit's life |
| `zigame.crowd.nearest(crowd, {x, y, z}, radius)` | the nearest live unit within `radius` on the ground, `{id, x, y, z, health}`, or `nil` (the lower row on a tie): what a turret aims at |
| `zigame.crowd.stats(crowd)` | `{alive, capacity, spawned, died}` over the crowd's life: a score's and a wave counter's numbers |

Waves are data, not a script: a `CrowdWaves` spawn point sends `count`, then `count + growth`, …
units every `interval` seconds; `self:get("CrowdWaves").wave` is how many came, and writing
`{ wave = 0, next_in = 5 }` starts it over (docs/SCALE.md → "Waves"). A crowd with
`attack_damage` hurts every `Health` tagged one of its `attack_tags` that its units reach — a
`hit` about the target from the crowd's entity, `zigame.on("hit", …)` hears it.

A turret that fires at the nearest unit in front of it every quarter second:

```lua
-- scripts/turret.lua, on an entity facing +X; the scene has a Crowd entity called "Swarm"
function on_start(self)
  self.state.fire = zigame.every(0.25, function()
    local swarm = zigame.world.find("Swarm")
    if not swarm then return end
    local here = self:get("Transform").position
    local seen = zigame.crowd.in_cone(swarm, here, { x = 1, z = 0 }, 30, 60, 1)
    if seen[1] then
      zigame.crowd.kill(swarm, seen[1].id)
      zigame.particles.burst(self)
    end
  end)
end
```

## Photo mode

Save a picture from the game camera in a desktop game, including an exported
one. The camera and pose stay at the end of this tick for 8 to 32 samples. The
renderer applies the scene's post effects and smooths fine detail such as fur
at the requested resolution. No game time passes between samples. On a lower
picture quality the light that bounces is the window's in the photo too.

| Call | Result |
| --- | --- |
| `zigame.photo.take([options])` | Save a picture at window size, scaled down to fit the limits below, or set both `width` and `height` in pixels. The picture excludes screens, labels and the pointer by default. Set `screens = true` to include the UI or `pointer = true` to draw an arrow at the game's mouse position. With `save = false` the game only shows the picture. |
| `zigame.photo.open_folder()` | Ask to open the game's folder in the system file manager. Only an interactive desktop game opens it. |

Both return `true` on acceptance or `false, reason` immediately on refusal.
One photo can be requested per step. Allow 60 steps between requests to save
and 120 between folder requests. A preview alone needs no extra wait.
The answer depends on those steps and the arguments alone, including in a
replay or rollback. Acceptance does not guarantee a file or an open folder.
Explicit sizes must be 1 to 4096 pixels per side, up to 9,437,184 pixels
in all. A square or 3840 by 2160 works. Larger images take longer to draw.
PNG compression and writing run in the background while the game plays.
To put two pictures on one screen, take both with `save = false`, show them
in two Images and save that screen with `screens = true`.

Use `photo_ready` and `photo` only to change what is shown. Their timing,
file names and errors can differ between runs. Keep both events out of
gameplay, saved state and world components such as `MeshRenderer.material`.
Here a shown screen has an Image named Preview and a Text named Status.

```lua
function on_start(self)
  zigame.on("photo_ready", function(p)
    zigame.ui.set_image("Preview", p.texture)
  end)
  zigame.on("photo", function(p)
    zigame.ui.set_text("Status", p.error or p.file)
  end)
end
function on_update(self)
  if zigame.input.pressed("fire") then zigame.photo.take({width=1080, height=1080}) end
end
```

The `photo_ready` event gives `texture`, `width` and `height` as soon as
the preview is available, even while the PNG is being written.
With `save = false` it is the only event, unless the picture fails.
The `photo` event gives the file name once the PNG is closed, or `error` if
the camera or disk failed or the previous file was still being written.
The last two pictures stay available during play. A third reuses the first
texture. If a preview was replaced while its file was being written, the
file event omits `texture`.

Files go in the system Pictures folder under the game name, with a UTC date,
time and number such as `2026-01-05_104203-001.png`. Scripts cannot choose a
path or overwrite a file. Tests, replays, agent runs and headless games use
`.zigame/test-out/photos/` inside their project and never open a folder.
They finish the write before the next step. Without a renderer the event
reports an error. In a browser game it always does: photos work on a desktop. A step repeated in rollback never takes the picture or
opens the folder again. It gives the same events again.

## Changing fur while a game runs

Add a `Fur` to a `MeshRenderer` with non-overlapping, padded UV islands.
See [Fur](RENDERING.md#fur) for the pictures and the scale. Here is a cutter
for `on_update(self, dt)` on the animal. Right and left buttons are
`Mouse2` and `Mouse1`. Distances, including the guard, are **metres**.

```lua
local p = zigame.input.mouse_pos()
local ray = zigame.camera.screen_to_ray(p.x, p.y)
local h = ray and zigame.fur.raycast(self, ray.origin, ray.direction)
if h and zigame.input.down("Mouse1") then
  zigame.fur.cut(self, h, {radius = 0.04, guard = 0.006}) end
```

| Call | Result |
| --- | --- |
| `zigame.fur.prepare(entity)` | Load the maps and mesh now. Returns width and height. Optional, useful during scene setup. Omitted pictures match the others, or 512 by 512 when all four are absent. |
| `zigame.fur.raycast(entity, origin, direction [, max_distance])` | Nearest coat or exposed skin in the current pose, or nil. Gives world `point`, `normal`, `distance`, the skin `root`, `uv.x`, `uv.y`, `region` (0 to 255, zero without a map), the `length` of the hair there in metres, how `wet` it is and how much `dirt` is in it (0 to 1), and the ray. Pass the whole result as `hit` below. Other parts of this mesh can block the ray. Check scenery separately. |
| `zigame.fur.cut(entity, hit [, options])` | A cut follows the skin and leaves `guard` metres of hair (default 0.005). On a plain cut, `amount` trims up to that many metres per stroke, tapering from the centre to zero at `radius` and stopping at `guard`. Supply `center` or `normal` to cut with a flat circular blade. Supply `center` and `finish` for a capsule between two world points. Add `depth` and it is a straight blade, as of scissors: it stands on that line, `depth` metres into the coat against `normal`, and every hair that crosses it ends at it, `guard` being the least that stays. Returns `changed` texels, `removed` summed metres over those texels, length-weighted sRGB `color` and up to six world `points` for tufts. |
| `zigame.fur.brush(entity, hit, options)` | Turn the comb toward world `direction` along the skin and smooth the locks. |
| `zigame.fur.dye(entity, hit, options)` | Paint at projected hair ends. Set `color = {1, 0.2, 0.5}` (sRGB, 0 to 1). With a `stencil`, the colour multiplies the picture. |
| `zigame.fur.wet(entity, hit [, options])` | Add wetness at the roots, or at the ends with a `stencil`. The hair falls flat and turns dark and shiny. Negative strength dries it. |
| `zigame.fur.dirt(entity, hit [, options])` | Add dirt, up to mud that hides the coat's colour: at the roots, or at the ends with a `stencil`. Negative strength takes it off again. |
| `zigame.fur.grow(entity, hit [, options])` | Grow towards the original length at each root. |
| `zigame.fur.snapshot(entity)` | Copy the edits into a binary Lua string for undo. The empty string is the original coat. Keep it in a local variable outside the update function. |
| `zigame.fur.restore(entity, snapshot)` | Restore a copy on a matching mesh and map set. Returns true, and false in a rollback match: no script changes fur there, and a stroke changes 0 texels (docs/NETWORKING.md → "Rollback"). |

Each stroke takes a fresh hit and an options table. `radius` defaults to 0.04.
Except for cuts, strokes return the number of changed texels and take
`strength` (default 1, from −1 to 1 for `wet` and `dirt`, 0 to 1 otherwise).
The round brush has soft edges.

For `dye`, `wet` and `dirt`, `stencil = "assets/stamp.png"` projects an RGB or
RGBA picture along the ray onto the hair ends. The square is centred on
`hit.point` and measures twice `radius` across. Set `turn` in radians to rotate
it about its centre (positive counterclockwise, default 0). Alpha multiplies
`strength` across the whole square, including its corners. RGB pictures are
opaque. Only dye uses the picture's colour. For example, a half-opaque pixel
with `strength = -0.4` removes 0.2 of the water or dirt. On a coat that had none
of it before, the same stroke with `strength = -1` takes off all that it laid on,
while the coat hasn't moved. On one that was wet or dirty already some of it can
stay, and hairs beside the picture can lose some. A `stencil` that isn't a path is
an error.

A stamp tests visibility along the bent hair. It can reach a hair that
leans out from under another surface, even when the root or tip is hidden.
The tip always picks the picture pixel. Bare surfaces can block a stamp too.

A cut can only shorten hair. A plain clip leaves the same length at each visible root within
`radius` of the hit root, rounded up to the next step of `Fur.length / 255`.
With `fade` (metres, default 0) the hair rises from the guard back to its own length over that
far past `radius`, so a clipped patch has a soft border and no step.
An explicitly positioned blade checks where it crosses each bent hair.
Its default centre is the hit root raised by the guard along the normal.
The guard sets a minimum length. Overlap strokes for a continuous path.
Short hair stands up: under four centimetres it leans less the shorter it is cut, so a short
coat is plush and does not lie flat like the long one. `grow` lays it down again.

All six tools can stay within a layer. Set `depth_near`, `depth_far` or both
to limit the stroke in metres along `hit.direction`, measured from `hit.point`.
Negative values are closer to the viewer. Both limits include their endpoints.
Dye and stencils measure the hair end. Other strokes measure the root. For example,
`{depth_near = -0.02, depth_far = 0.03}` reaches from 2 cm in front of the
hit to 3 cm behind it. The limits only narrow the stroke's usual reach.

All six tools take an optional `region`. Pass a number or a list of numbers
from the read-only `Fur.region_map`. The label belongs to the root even when
the tip hangs over another part. Zero selects unassigned roots. An empty
list changes nothing. Omit the option to reach every part in range.
To keep the whole drag on one part, remember the **first** hit's label.

```lua
-- On contact, keep the region in the script's state.
if zigame.input.pressed("Mouse1") then self.state.part = h and h.region end
if h and zigame.input.down("Mouse1") and self.state.part then
  zigame.fur.cut(self, h, {region = self.state.part, guard = 0.014})
end
-- A tool can also cover more than one part.
-- zigame.fur.dye(self, h, {region = {40, 80}, color = {1, 0.5, 0.4}})
```

For a named save put `Persist` with a unique `key` on the animal. Use
`zigame.save.write("slot1")` and `zigame.save.read("slot1")` as usual.
Edits travel with that animal and do not overwrite the source PNGs. Keep the
mesh and map layout stable across saves. The normal save size limit applies.

## Cloth

A `Cloth` garment (docs/CLOTH.md) runs real-time XPBD simulation with zero-interpenetration body, self, and layered garment collision. Live runtime queries and try-on interactions go through `zigame.cloth.*`:

| Call | Returns |
| --- | --- |
| `zigame.cloth.stats(cloth)` | `{particles, triangles, substeps, body_contacts, self_contacts, layer_contacts, max_body_penetration, max_chord_penetration, max_self_penetration, mean_fold_angle, last_tick_ms, ticks}`, or `nil` |
| `zigame.cloth.set_wind(cloth, {x, y, z} [, turbulence])` | sets ambient wind and optional spatial gust turbulence (clamped to 0..50, the field's range); `true` if applied |
| `zigame.cloth.impulse(cloth, center, radius, {x, y, z})` | applies a radial velocity impulse to dynamic particles; count affected |
| `zigame.cloth.grab(cloth, pos, radius, target [, strength])` | pulls dynamic particles within `radius` toward `target` (for interactive try-on adjustment); count affected |
| `zigame.cloth.pin(cloth, index, {x, y, z})` | locks simulation particle `index` at a world position; `bool` (`false` for an index no particle has, past 32 bits too) |
| `zigame.cloth.unpin(cloth, index)` | releases a pinned particle back to dynamic simulation; `bool` (`false` for an index no particle has) |
| `zigame.cloth.reset(cloth)` | snaps the garment back to its rest pose at the entity's transform; `bool` |
| `zigame.cloth.particle(cloth, index)` | `{x, y, z, vx, vy, vz, pinned}` for particle `index`, or `nil` (also for an index no particle has) |

In a rollback match cloth is for the eye alone: `stats` and `particle` answer `nil`, `impulse` and `grab` answer 0 (docs/NETWORKING.md → "The save").

A vector, radius, strength or turbulence that is NaN or infinite is an error for the script ("needs finite numbers"): one NaN reaching the solver fills every particle with NaN on the next tick. Each call reads all its arguments before it takes the garment ("The sandbox"). In a read-only line (a watch, the agent's `eval`) the six calls that change a garment raise, and `stats` / `particle` answer `nil` for a garment not built yet rather than build it.

## Fighting

`zigame.fight.*` reads and drives a fight: a `FightStage` and its two `Fighter`s
(docs/FIGHTING.md; in a project, the recipe `.zigame/recipes/fighting.md` and the moves file's
format in `.zigame/fighting/moves.md`). The fight runs **before** the scripts of the same frame, so
`on_update` sees this frame's fight, and what it presses is read on the next.

| Call | Returns |
| --- | --- |
| `zigame.fight.state(fighter)` | a table, or `nil` when the entity has no `Fighter`: `health`, `max_health`, `meter`, `max_meter`; `state` (`"idle"`, `"walk_forward"`, `"walk_back"`, `"crouch"`, `"jump"`, `"landing"`, `"attack"`, `"hitstun"`, `"blockstun"`, `"thrown"`, `"knockdown"`, `"ko"`); `move` (the move's name, `""` outside one) and `frame` (of the move or the state); `facing` (1 right, -1 left); `hitstun`, `blockstun`, `stun` (frames left); `combo` (hits taken in this one); `grounded`; `throw_invuln`; `x`, `y`, `vx`, `vy` (metres from the stage's origin, metres a frame). On a stage also `rounds` (it has won), `round`, `round_state` (the stage's `phase`), `match_over`, `time_left` |
| `zigame.fight.stage(stage)` | a table, or `nil`: `phase` (`"intro"`, `"fight"`, `"round_over"`, `"match_over"`), `round`, `wins_a`, `wins_b`, `time_left` (seconds), `hitstop` and `shake` (frames left), `match_over`, `training`, `advantage`, `fighter_a`, `fighter_b` (handles) |
| `zigame.fight.projectiles(stage)` | a list, one `{owner, side, x, y, vx, vy, width, height, remaining, hits_left}` for each projectile in flight, in world metres: the fight draws none, so a script places a model on each |
| `zigame.fight.set_input(fighter, input)` | presses for that fighter on the next frame only, in place of its player: call it every `on_update`. `dir` is a number-pad direction the way it faces (6 forward, 4 back, 2 down, 8 up), or `left`, `right`, `up`, `down` as booleans on the stage; `buttons` is a list of letters or action names (`{"L"}`, `{"light"}`), of 1-based numbers, or a bit mask. A button left out for a frame is let go, which a second press of it needs. `bool` |
| `zigame.fight.rematch(stage)` | starts the match again: rounds, wins, meter, projectiles; `bool` |

Input counts only in the `"fight"` phase. A read-only line (a watch, the agent's `eval`) has the
first three, and reads them as `fight.state(...)` too.

The fight's own events come through `zigame.on`: `fight_hit`, `fight_block`, `fight_throw`,
`fight_tech` (a throw broken), `fight_ko`, `round_start`, `round_end`, `match_end`. The payload
has `kind`, `attacker`, `defender`, `stage`, `move`, `damage`, `hitstop`, `counter_hit` and where,
`x`, `y` (from the stage's origin); on a round's and the match's end the `attacker` is the one
who won it.

A model is turned to face its opponent, never mirrored: one that holds its guard to one side
shows its back to the camera from the other. `.zigame/fighting/facing.lua` on the model plays
a mirrored copy of each clip while it faces left, and `.zigame/fighting/cpu.lua` is an opponent.

## HUD text

Text on screen is component data too, so it needs no binding either: give the entity a
`Label` and write to it.

```lua
local score = 0
local elapsed = 0

function on_start(self)
  self:set("Label", { text = "Score: 0" })
end

function on_update(self, dt)
  elapsed = elapsed + dt
  if elapsed >= 1 then
    elapsed = elapsed - 1
    score = score + 1
    self:set("Label", { text = "Score: " .. score })
  end
end
```

`size` and `offset` are pixels at 1080p and are scaled by the height of whatever the
game is drawn into, so one HUD reads the same in the editor preview, in a screenshot and
in the standalone window. `anchor` picks one of nine points of the screen and pins that
same point of the text to it, so a `"bottom_right"` label grows up and to the left and
stays in frame:

```lua
self:set("Label", {
  text = "01:23",
  anchor = "bottom_right",
  offset = { -24, -24 },   -- +x right, +y down, whatever the anchor
  font = "mono",           -- steady digits for counters and timers
  color = { r = 1, g = 0.77, b = 0.36 },
})
```

One label is one line: there is no wrapping and no newline escape. Several lines are
several entities, which is also how each gets its own anchor. `visible = false` hides a
label without removing it. The full reference is `docs/HUD.md`.

`world = true` makes it a **name tag** instead: the label is placed over the entity's own
position (plus `world_offset`, a metre up by default) and follows it. When the entity
leaves the picture its tag waits at the edge, half of it cut; `keep_inside = true` keeps
the whole line in the picture, and `hide_offscreen = true` draws nothing.

```lua
self:set("Label", { text = "Boss", world = true, world_offset = { 0, 2.2, 0 }, keep_inside = true })
```

## Screens

Menus, a pause screen, a HUD with bars and buttons are `ui/<name>.json` files — scenes of
their own, listed by the scene's `Screens` component (docs/UI.md). Nothing about them
needs a script: a button carries reaction rows and the engine shows, hides and navigates
them. A script hears every press all the same, by the button's name, with no row on the button:

```lua
zigame.on("ui_click", function(event)
  if event.widget == "Play" then zigame.vars.set("running", true) end
end)
```

When a script needs to reach a screen, it is four calls and two questions:

```lua
zigame.ui.show("pause")            -- put a screen up            -> true when it went up
zigame.ui.hide("pause")            -- take one down; no name = the front one
zigame.ui.toggle("pause")          -- up if it is down, down if it is up
zigame.ui.shown("pause")           -- is it up?
zigame.ui.focus("pause")           -- the name of the focused widget, or nil
```

| | |
| --- | --- |
| `zigame.on("ui_click", function(event) if event.widget == "Play" then ... end end)` | a button of a screen was pressed, and a script knows which: how a button starts the game, calls a function or tells a script anything. No reaction row is needed, and an `emit_event` row on a screen reaches no script. `ui_change`, `ui_submit`, `ui_select`… come the same way ("Events") |
| `zigame.ui.show(screen)` | put a screen of `ui/` up; `true` when it went up |
| `zigame.ui.hide([screen])` | take one down, the front one with no name |
| `zigame.ui.toggle(screen)` | up if it is down, down if it is up |
| `zigame.ui.shown(screen)` | whether it is up |
| `zigame.ui.focus(screen)` | the name of the focused widget, or `nil` |
| `zigame.ui.set_focus([screen,] widget)` | move the focus to a widget of a shown screen; a `TextField` is typed in at once |
| `zigame.ui.set_text([screen,] widget, text)` / `zigame.ui.get_text([screen,] widget)` | write or read a widget's words on a shown screen; of a `TextField`, what stands in it |
| `zigame.ui.set_visible([screen,] widget, on)` | show or hide one widget |
| `zigame.ui.set_image([screen,] widget, texture)` | change an `Image`'s picture |
| `zigame.ui.set_bar([screen,] widget, value [, max])` | set how full a `Bar` is: these numbers from now on, not what its `source` says, nor its `max_source` when you give a `max` |
| `zigame.ui.value([screen,] widget)` | what a `Slider`, `Toggle`, `Tabs`, `Dropdown` or `TextField` holds: a number, words, or true and false (docs/UI.md → "Values") |
| `zigame.ui.set_value([screen,] widget, value)` | make it hold that, and what it is bound to; no `ui_change` is said. `false` when there is no such widget or it cannot |
| `zigame.ui.ask(question [, options], function(yes) … end)` | ask the player and be told once: `true` or `false`. In `options`: `title`, `yes` and `no` (the words of the buttons), `focus = "yes"` (it begins on No), `pauses = false` (the game goes on behind it). A question and a title that are a `@key` are that line of `strings.json`, with the game's values in it. A handle for `zigame.cancel`, or `nil` when it is not asked, as in a network match (docs/UI.md → "Menus and questions") |
| `zigame.ui.carried()` | what the player drags now, as `event.drag` of `ui_drop` has it, or `nil` |
| `zigame.ui.words(key [, values])` | the line of `strings.json` with that key, in the language the player reads and with its values in it: `zigame.ui.words("bought", { name = "Rope" })`. A name the script gives no value for is the game's variable of that name. In a match it is this machine's language, so keep the key in a variable and not the words |
| `zigame.ui.language()` | the language in force: its tag and what it calls itself, `"de", "Deutsch"` (docs/UI.md → "In more than one language") |
| `zigame.ui.set_language(tag)` | the player's choice of it, kept with their options; `""` is what their machine asks for. `false` when the game does not speak it |
| `zigame.ui.play([screen,] widget)` | begin the movements of a widget's `Motion` that wait for a script (`"on": "call"`, docs/UI.md → "Movement"); `false` when it has none |
| `zigame.ui.window(screen, name)` | where a window the player arranges is now: `{ x, y, w, h, locked }` in pixels at 1080p, or `nil` when the screen is not up or has no such `Window` (docs/UI.md → "Windows a player arranges") |
| `zigame.ui.set_window(screen, name [, place])` | put it somewhere: `{ x, y, w, h, locked }`, where what is left out stays; no place at all is back where its file has it, also for a screen that is not up. Kept for the player as if they had done it; `false` when there is no such window |
| `zigame.ui.fade(alpha [, seconds [, color]])` | fade the whole screen to a colour (1) and back (0) |

### Lists

A `List` on a screen draws the rows of a table by name (docs/UI.md → "Lists"). A script keeps
the table; the list shows what changed, and nothing has to be told to draw again.

```lua
zigame.ui.set_items("bag", {
  { id = "sword", name = "Sword", price = 120, count = 1 },
  { id = "arrow", name = "Arrow", price = 1, count = 40 },
})
local place = zigame.ui.find_item("bag", "arrow")
zigame.ui.update_item("bag", place, { count = 39 })

zigame.on("ui_activate", function(event)
  if event.widget == "Goods" then zigame.log("used", event.item.name) end
end)
```

| | |
| --- | --- |
| `zigame.ui.set_items(table, rows)` | the whole table: a list of rows (numbers, words, true or false, by name), or of plain values, each a row's `{item}` |
| `zigame.ui.items(table)` / `zigame.ui.item(table, place)` / `zigame.ui.item_count(table)` | every row, one, how many: copies |
| `zigame.ui.find_item(table, value [, name])` | the place of the first row whose `id` (or the value called `name`) is that, or `nil`; `nil` for a `nil` value too |
| `zigame.ui.add_item(table, row [, place])` | a row more, at the end or before `place`; the place it got |
| `zigame.ui.update_item(table, place, values)` | set those values of a row, the others stay; `false` with no such row |
| `zigame.ui.remove_item(table, place)` / `zigame.ui.clear_items(table)` | take one away, or all |
| `zigame.ui.selected([screen,] list)` | the chosen row and its place, or `nil`; of several, the one chosen first |
| `zigame.ui.selected_places([screen,] list)` | the places of every chosen row |
| `zigame.ui.select([screen,] list, place)` | choose a row; `nil` for `place` lets go of all of them |
| `zigame.ui.scroll_to([screen,] list, place)` | bring a row into sight |

A place counts from 1 in the table's own order, whatever the list is sorted by. A table is not
saved and not part of the game's state: fill it again in `on_start` from what is. Everybody in a
networked match has their own.

They are the same ops the MCP tools, the CLI and a `show_screen` reaction row take, so
"the script showed it" and "the agent showed it" mean exactly the same thing. Everything
else about a screen is component data on its own entities — a `Text`'s line, a `Bar`'s
`source`, a `Button`'s label — so it is `self:set` once the screen is open, and usually a
`{variable}` binding rather than a script at all.

## Scenes

A persistent start scene with levels loaded under it (docs/PROJECT_FORMAT.md → "Several
scenes at once") needs no script: its `SubScenes` list brings the first level, and a
`SceneLoader` in `swap` mode is the door to the next. When a script does decide, it is two
requests and one question:

```lua
zigame.scene.load("scenes/level2.json", "additive") -- join the loaded scenes   -> true when queued
zigame.scene.load("scenes/level2.json", "swap")     -- …and unload the scene THIS entity is in
zigame.scene.load("scenes/title.json")              -- "replace" (the default): everything goes
zigame.scene.unload("scenes/level1.json")           -- take one loaded scene out
zigame.scene.loaded()                               -- { "scenes/game.json", "scenes/level1.json" }
zigame.scene.set_persistent(entity, true)           -- survive additive scene unloads
```

| | |
| --- | --- |
| `zigame.scene.load(path [, mode])` | load a scene after the frame: `"replace"` (the default), `"additive"`, or `"swap"` (and unload the scene this entity is in) |
| `zigame.scene.unload(path)` | take one loaded scene out |
| `zigame.scene.loaded()` | an array of the loaded scenes' paths, the base first |
| `zigame.scene.set_persistent(entity, on)` | keep an entity and its children when scenes are unloaded |

A load or an unload is a **request performed after the frame**, exactly like a
`load_scene` reaction row — a world cannot change under the script walking it — so the
entities of a scene loaded this frame are there on the next one. `additive`, `unload` and
`swap` keep the game playing; `replace` stops it, like every whole-world load. An unknown
mode is a script error naming the three it takes. `loaded()` lists the base first.

## Levels

A game's levels — the start scene's `Levels` list, the player's progress in each
(docs/PROJECT_FORMAT.md → "Levels and progression") — need no script: a `start_level`
row on Play, a `complete_level` row on the goal. When a script decides, it is three requests
and two questions:

```lua
zigame.levels.start()            -- continue: the first level not yet completed   -> true when queued
zigame.levels.start(2)           -- a level by its number, its name ("The Gap"), "next" or "current"
zigame.levels.complete()         -- the level being played is won: time and score kept, the next opens
zigame.levels.leave()            -- back to the menu
zigame.levels.current()          -- { number = 2, name = "The Gap", scene = "scenes/level2.json", time = 12.5 } or nil
zigame.levels.list()             -- { { number, name, scene, unlocked, completed, best_time, best_score }, ... }
```

| | |
| --- | --- |
| `zigame.levels.start([level])` | start a level by its number, its name, `"next"` or `"current"`; nothing continues at the first not yet completed |
| `zigame.levels.complete()` | the level being played is won: time and score kept, the next one opens |
| `zigame.levels.leave()` | back to the menu |
| `zigame.levels.current()` | `{number, name, scene, time}` of the level being played, or `nil` |
| `zigame.levels.list()` | every level in order: `{number, name, scene, unlocked, completed, best_time, best_score}` |

The three requests are **performed after the frame**, like the rows (a level start loads and
unloads scenes); a locked level is refused with a warning in the log. `time` is seconds of
play in the level, a pause not counted. `best_time` and `best_score` are nil until the
player has one. The `custom` events `level_started`, `level_completed` and `game_completed`
reach `zigame.on` with the level's number as the event's `value`.

## Time lines

A scene that plays by itself: cameras, moves, sounds, lines and events in one file
(docs/STORY.md). A script starts it and hears what it tells:

```lua
zigame.timeline.play("opening")                            -- timelines/opening.timeline.json
zigame.on("gate_open", function() print("it is open") end) -- an event of the file
zigame.on("timeline_end", function(event)
  print(event.value == 1 and "skipped" or "watched")
end)
```

| | |
| --- | --- |
| `zigame.timeline.play(who [, options])` | play it from the start, or on from where it was paused; one that plays is left alone. `options`: `from` (seconds, or a shot's name), `speed`, `loop`, `hold`. Answers its entity |
| `zigame.timeline.pause(who)`, `.resume(who)` | its clock stands still, and goes on |
| `zigame.timeline.stop(who)` | its camera, screens, sounds and actors go; what its keys set stays |
| `zigame.timeline.skip(who)` | the rest is played unseen: the world is what it would have been |
| `zigame.timeline.seek(who, moment)` | put its clock at a number of seconds, or at a shot by its name |
| `zigame.timeline.state(who)` | `"stopped"`, `"playing"`, `"paused"` or `"done"`, and the name of the shot that is on; nil when there is none |
| `zigame.timeline.playing(who)` | whether it is on, a paused one included |
| `zigame.timeline.time(who)`, `.length(who)` | seconds into it, and how long it is |

`who` is an entity with a `Timeline`, its name, or the name of its file (`"opening"`, or the
whole path). A file nobody plays yet gets an entity of its own.

## Conversations

What a conversation is, and its file, is docs/STORY.md → "Talk".

```lua
zigame.talk.start("gate")                                  -- talks/gate.talk.json
zigame.on("talk_choice", function(event)
  print("answer " .. event.value)                          -- which one, from 1
end)
```

| | |
| --- | --- |
| `zigame.talk.start(who [, { from = "ask" }])` | speak it, from the top or from the line with that `id`. One that is on goes on, unless `from` says where. Answers its entity |
| `zigame.talk.stop([who])` | end it where it is |
| `zigame.talk.hurry([who])` | on to the next question, or its end, everything on the way done |
| `zigame.talk.answer(who, number [, player])` | give a player's answer, by its number in `now().choices`; `nil` for the number says that they are done with a line. Answers whether it was taken |
| `zigame.talk.speaking([who])` | whether it is on; with no name, whether any is |
| `zigame.talk.now([who])` | what is said now, or nil: `entity`, `file`, `line` (from 1), `id`, `who`, `name`, `text`, `time` (seconds it has been on) and `choices`, an array of `{ number, text }` |

`who` is an entity with a `Talk`, its name or the name of its file; left out, it is the
conversation that is on. A mind may answer for a player who is not there, and a screen of your
own can be made from `now()` alone.

## Quests

What a quest is, and its file, is docs/STORY.md → "Quests". A quest is called by its file's name.

```lua
zigame.quest.start("harbour")                              -- quests/harbour.quest.json
zigame.on("quest_done", function(event)                    -- also quest_start, quest_step, quest_fail
  print(zigame.quest.get(event.value).title)
end)
```

| | |
| --- | --- |
| `zigame.quest.start(name [, { again = true }])` | start it. One that is on goes on, and one that is over stays so unless its file `repeats`; `again` takes it from its first step whatever it is |
| `zigame.quest.done(name [, step])`, `.fail(name [, step])` | the quest is done, or lost, whatever its file waits for; or one step of it, by its `id` or its number from 1. Answers whether it was taken: not for a quest or a step that is over, or for a step of a quest that is not on |
| `zigame.quest.state(name [, step])` | `"off"`, `"on"`, `"done"` or `"failed"` |
| `zigame.quest.track([name])` | the quest the tracker shows; nil shows none |
| `zigame.quest.get([name])` | a table of `name`, `state`, `title`, `text`, `tracked` and `steps` (each `id`, `text`, `state`, `hidden`, `optional`, and `count` and `to` while it counts), or nil. A number is a row of the scene's list, and nothing the tracked one |
| `zigame.quest.list()` | every quest of the scene, as `get` has them, without their steps |

What a script asks is done at the start of the next step of the game, and reads as done at once.
A quest that is to begin again right after its end is started when `quest_done` was heard.

In a match the host decides over time lines, conversations and quests, and everybody has them.
All of these can be asked on any machine; what they tell (`timeline_end`, `talk_end`,
`quest_done`, an event of a file) is told to the host's scripts (docs/NETWORKING.md → "Stories
in a match").

## The camera

Following, orbiting and framing are components (`FollowCamera`, `Camera`); a script asks the
active camera where things are on the picture, and shakes it:

| | |
| --- | --- |
| `zigame.camera.world_to_screen({x, y, z})` | `{x, y, on_screen, distance}`: where a position in the world is on the screen, in viewport pixels (an arrow to a goal), or `nil` |
| `zigame.camera.screen_to_ray(x, y)` | `{origin, direction}`: the ray under a pixel, for `zigame.physics.raycast` (click to pick) |
| `zigame.camera.viewport_size()` | `{width, height}` of the picture in pixels |
| `zigame.camera.shake(intensity [, seconds [, camera]])` | shake the active camera (or the one named), dying down over `seconds` (0.25) |

## Animation

Which clip plays is the `Animator`'s fields (`self:set("Animator", { clip = "Run" })`,
docs/RENDERING.md); these ask about it:

| | |
| --- | --- |
| `zigame.animation.clips(entity)` | an array of the model's clip names |
| `zigame.animation.bones(entity)` | an array of the model's bone names, in the file's order |
| `zigame.animation.duration(entity [, clip])` | a clip's length in seconds, or `nil` |
| `zigame.animation.is_finished(entity [, layer])` | whether a clip that does not loop reached its end, the `Animator`'s or a layer's (the `animation_finished` event says it once: `{entity, clip}`, and `layer`, its name, for a layer's) |
| `zigame.animation.set_layer(entity, layer, fields)` | change some fields of one `AnimationLayers` layer, named by its `name` or its number from 1: `{ clip = "Slash", weight = 1 }`; with `once = true` the clip plays a single time, from its start, and the layer goes back to what it played. A wrong layer, field, clip or bone is an error that names the nearest real one |
| `zigame.animation.layer(entity, layer)` | that layer's fields as they stand (`weight`, `clip`, `time`, `fade_left`…), or `nil` |
| `zigame.animation.set_param(entity, name, value)` | set a parameter of the entity's `AnimationStates` machine: a number, or `true`/`false` (an `int` rounds; a trigger is fired by `true`, dropped by `false`). A name the machine does not declare is an error that names the nearest one |
| `zigame.animation.fire(entity, trigger)` | fire a trigger: it waits until a transition takes it, then is spent. A parameter that is no trigger is an error |
| `zigame.animation.param(entity, name)` | the parameter's value on the entity, its own or the machine's default: a number, or a boolean for a `bool` or a trigger; `nil` without a machine |
| `zigame.animation.state(entity [, layer])` | the state that layer's machine is in and the seconds in it (`"Walk", 1.25`), the `Animator`'s without a layer; `nil` before its first step. A layer the machine plays nothing on is an error that names the nearest. The `animation_event` event is `{entity, name, state}`, and `layer` for a layer's |
| `zigame.animation.reach(entity, limb, point [, normal])` | send a `LimbIk` limb (its `name`, its bone's name, or its number from 1) to `point` in the world, its palm or sole turned to `normal`; it plants where it arrives. A new point steps there; the same point again changes nothing, so a script may say it every frame |
| `zigame.animation.find(entity, limb, point [, direction])` | the limb finds the surface near `point` by a ray (along `direction` through it, or from the limb's first joint through it) and goes there, turned to the surface, fingers closing until they touch. It lets go when that surface is gone and the ray finds no other |
| `zigame.animation.plant(entity, limb [, point, normal])` | hold `point` (or where the limb touches now) in the world, whatever the body does, until it is sent elsewhere or released |
| `zigame.animation.release(entity, limb)` | let go: the clip takes the limb back over its `fade` |
| `zigame.animation.turn_bone(entity, bone, turn [, {mode, move, weight, ease}])` | a bone turned by hand: `turn = {x, y, z}` degrees about the model's own axes from how it stands at rest (X its left, Y up, Z the way it faces), in the clip's place (`mode = "over"`) or on top of it (`"add"`), in `ease` seconds from where it is. The same again changes nothing, so it can be said every frame (docs/RENDERING.md → "Bones turned by hand") |
| `zigame.animation.release_bone(entity [, bone [, ease]])` | the clips have it back in `ease` seconds; every bone when none is named; whether there was one |
| `zigame.animation.match_limb(entity, limb, "fk"\|"ik" [, ease])` | a limb goes on as bones turned by hand, or as an end held where it is, from how it is drawn: neither change is seen. `ease` is the limb's `fade` when absent |
| `zigame.animation.shapes(entity)` | an array of the names of every blend shape (morph target) its model has, each once |
| `zigame.animation.set_shape(entity, shape, weight)` | wear `weight` of one shape: 0 nothing, 1 all of it. `shape` is a name of the model's, or a number counted from 0 where the file names none. A name it has not is an error that says the nearest one |
| `zigame.animation.set_shapes(entity, shapes [, {only, replace}])` | many at once: `{ Smile = 0.4, JawOpen = 0.1 }`. The others stay as they are, or with `only = true` go; with `replace = true` nothing the clips and the file wear is added. All of it or, after an error, none |
| `zigame.animation.shape(entity, shape)` | how much of it was set: 0 for one that never was |
| `zigame.animation.set_view_shape(entity, shape, weight)` | `set_shape` for this machine's picture alone, on top of all that ("Shapes for the picture only") |
| `zigame.animation.set_view_shapes(entity, shapes [, {only, replace}])` | `set_shapes`, the same way |
| `zigame.animation.set_limb(entity, limb, fields)` | change some fields of one limb: `{ weight = 0.5, fingers = "Index1, Middle1" }`. A wrong limb, field or bone is an error that names the nearest real one |
| `zigame.animation.look_at(entity, target [, weight])` | turn the `LimbIk`'s `look_bones` toward an entity or a point, by `weight` (1); `nil` looks where the clip does |
| `zigame.animation.limb(entity, limb)` | the limb's fields and what the last tick measured: `reach` (over 1 is out of reach), `gap` (metres from its goal), `drift` (metres the planted contact slid that tick), `palm` (degrees from the surface), `surface` (metres from it), `touching` (fingers), `contact`, `stepping`, `found`, `missing`; or `nil` |
| `zigame.animation.bone_transform(entity, bone)` | `{position, rotation}` of a named bone in the world, or `nil`; to fix a thing to a bone use `BoneAttachment` |

### A face

A model wears up to 255 of the shapes it was made with at once. Set the ones that change, all in one
call, as often as every tick:

```lua
local mood = 0
function on_update(self, dt)
  mood = math.min(1, mood + dt)
  zigame.animation.set_shapes(self, {
    Smile = 0.6 * mood,
    CheekRaise = 0.4 * mood,
    JawOpen = 0.1 + 0.1 * math.sin(zigame.time.elapsed() * 9),
  })
end
```

They go on top of what the clips do, so a face can speak by a clip and smile by a script. What was
set stays set until it is set again. It is a part of the game: it is saved, goes back with a
rollback, and the other machines of a match have it too.

### Shapes for the picture only

Some shapes are no part of the game but of how it is seen: a nose that is put right when the camera
looks from the side, a smile drawn for one angle. Every machine of a match has a camera of its own, so
set with `set_shapes` they would make the machines differ, and a match in lockstep or rollback would
stop. **What follows the camera, the window or the player's options goes through `set_view_shape` and
`set_view_shapes`:**

```lua
function on_update(self, dt)
  local window = zigame.camera.viewport_size()
  local view = zigame.camera.screen_to_ray(window.width / 2, window.height / 2) -- this machine's camera
  if view then zigame.animation.set_view_shape(self, "NoseFromTheSide", math.abs(view.direction.x)) end
end
```

They are drawn over what the game has the character wear, and nothing else knows of them: they are in
no save, digest or packet, and `zigame.animation.shape` does not tell them. What was set stays on
until it is set again, also when the script stops: 0 takes a shape off. A machine has one set for a
character: both halves of a split screen draw the same.

## Tilemaps

| | |
| --- | --- |
| `zigame.tilemap.get(entity, col, row)` | the tile at a cell of a `Tilemap`, or `nil` outside it |
| `zigame.tilemap.set(entity, col, row, tile)` | change one tile while playing (a wall broken, a door opened): drawn and solid at once |
| `zigame.tilemap.world_to_cell(entity, {x, y, z})` | `{col, row}` under a world point, or `nil` |
| `zigame.tilemap.cell_to_world(entity, col, row)` | the world position of a cell, or `nil` |

## Steam player

Desktop builds include the [Steam loader](NETWORKING.md#optional-steam-runtime)
by default. Only a trusted game with a Steam App ID can start it. The query
works in every build. In the browser the reason is `Steam is not available in a browser`.

| Call | Result |
| --- | --- |
| `zigame.steam.player()` | The local player as `{ready = true, id = "...", name = "..."}`, or `{ready = false, reason = "..."}` when offline. Keep the decimal ID as a string. |

## Playing over the network

Two players on one network connection, and what a script may ask; the models, the rows that host
and join without a script, and who may open a connection are docs/NETWORKING.md:

| | |
| --- | --- |
| `zigame.net.host([port [, opts]])` | open the game to others: `opts` is `{model = "state_sync", players = 2, max_players = 8}`; `false` where a game may not use the network |
| `zigame.net.join(address [, opts])` | join a host, `"192.168.1.20:4242"`; `false` where it may not |
| `zigame.net.leave()` | leave the match |
| `zigame.net.state()` | how the match stands: `"offline"`, `"joining"`, `"waiting"` for players, `"playing"`, `"refused"` or `"stopped"` |
| `zigame.net.note()` | the match's last words, for a player to read (which side has to update the game, who left), or `nil` |
| `zigame.net.is_networked()` / `zigame.net.is_host()` | whether there is a match, running or not, and whether this side decides (true offline) |
| `zigame.net.role()` | `"offline"`, `"host"` or `"client"` |
| `zigame.net.model()` | the match's netcode (`"state_sync"`…), or `nil` offline |
| `zigame.net.local_slot()` | this machine's player number |
| `zigame.net.peer_count()` / `zigame.net.players()` | how many play, and a row each: `{peer, slot, rtt_ms}` |
| `zigame.net.rtt()` | the round trip to the host, milliseconds |
| `zigame.net.send(slot, topic [, text])` | a reliable message to one player; they hear the `net_message` event (`{from_slot, peer, topic, data}`) |
| `zigame.net.broadcast(topic [, text])` | the same to everyone |
| `zigame.net.on_action(name, fn)` | what an action of this script's player does: `fn(action)` runs on their own machine at once and on the host for good; `return false, "why"` refuses it. A script no player owns answers for every player |
| `zigame.net.act(name [, target [, data]])` | start one: its number, or `nil` and why not. `data` is any value JSON can hold, 160 bytes at most |
| `zigame.net.tick()` | the match's tick, which `action.tick` counts in: what a cooldown is measured with |

`action` is `{name, number, slot, target, data, tick, late, seed, predicted, player}`. Whatever
the handler does goes back when the host refuses it, with what reaction rows make of its events, and
`action_confirmed` and `action_refused` (with its `reason`) tell the script which it was. Works the
same offline, so a game made for one player is ready for two. docs/NETWORKING.md → "Predicted
actions" has a worked example and the four rules that make a handler right on both sides. What an
action looks and sounds like is a cue ("Cues"): started inside the handler, it is taken back with the
rest.

`zigame check` reads a networked game's scripts for what they forgot: a write nobody is told of, a
player's script that changes the game outside `is_host()` and outside an action, a number of the
player's machine used as it is. A line that is meant says so with `-- net-ok` (docs/NETWORKING.md →
"What `zigame check` says").

## Packages

A package's behaviours are Lua files like any other, with one discipline that makes them
shareable: **every knob is a `zigame.fields` field**. The values then live in each scene
that uses the behaviour, a person tunes them in the drawer, and the package's files — which
`zigame check` holds to the hash they were pinned at — never change. The coin of the
platformer template (the `coins` package) is the worked example:

```lua
zigame.fields {
  pickup_range = { 1.0, min = 0.1, max = 10, desc = "metres, centre to centre: how forgiving the grab is" },
  spin_speed = { 160, min = 0, max = 1440, step = 10, desc = "degrees per second" },
  sound = { "", desc = "a wav or ogg in the project played on pickup; empty is a silent coin" },
}

function on_update(self, dt)
  local knobs = self.fields
  -- … spin by knobs.spin_speed, collect within knobs.pickup_range …
  if knobs.sound ~= "" then zigame.audio.play(knobs.sound) end
end
```

A package reads nothing of the project it lands in by assumption — the coin's `sound`
defaults to silence, and the template sets `assets/coin.wav` on its own coins. Write a
package the same way: a default that works anywhere, and a field for everything a project
would want to change.

## Project tools

A file in `tools/` gives the project's agent a tool of its own (docs/PROJECT_FORMAT.md →
"Project tools" has the rules: names, the schema subset, the approval, the checkpoint):

```lua
-- tools/waves.lua
register_tool {
  name = "spawn_wave",                                   -- over MCP: project_spawn_wave
  description = "Spawn a wave of enemies in a row along x.",
  schema = {                                             -- JSON Schema, a table or JSON text
    properties = {
      count = { type = "integer", minimum = 1, maximum = 20 },
      kind = { type = "string", enum = { "slime", "bat" } },
    },
    required = { "count" },
  },
  handler = function(args)
    for index = 1, args.count do
      local enemy = zigame.world.spawn((args.kind or "slime") .. "_" .. index)
      enemy:add("Transform", { position = { x = index * 2, y = 0.5, z = 0 } })
    end
    return { spawned = args.count }
  end,
}
```

- **`register_tool{…}`** takes exactly `name`, `description`, `schema` (optional) and
  `handler`; anything else, a name that is not 1–40 lower-case letters, digits and `_`, an
  empty description or a handler that is not a function is an error naming the rule, and
  the file registers nothing.
- **The top level only registers.** It runs with the libraries and `register_tool` but
  WITHOUT `zigame` — touching it is the error `zigame is not available while a tools file
  loads` — because the tools are read every time they are listed, and a list must never
  move the world. Locals at the top level are fine and are shared by the file's handlers.
- **`handler(args)`** gets the arguments as a table, already checked against the schema
  (numbers, strings, booleans, tables; a JSON `null` is simply absent), and runs in the
  game's own state with the scripts' whole API: `zigame.world`, `zigame.vars`,
  `zigame.physics`, `zigame.audio`, `zigame.ui`, `zigame.save` — with no `self` (a tool is
  not on an entity) and no timers (`zigame.after` refuses: a call owns none).
  It runs under the same instruction budget and memory cap as a script.
- **What it returns is the answer**, as JSON: `nil` is `null`; booleans, integers, finite
  numbers and UTF-8 strings are themselves; a table `1..n` is a list; any other table is an
  object with its keys sorted (so the same table always answers the same text; an empty
  table is `{}`); an entity handle is its id. A function, a coroutine, `nan`, a string that
  is not UTF-8 or a table that contains itself is refused with the reason.
- **An error is the answer too**: `error("no arena in this scene")` comes back as
  `tools/waves.lua:12: no arena in this scene`, and the game's scripts never see it.

## The sandbox

Scripts run in a restricted environment, on purpose:

- **Libraries opened:** `math`, `string`, `table`, `coroutine`, `utf8`, and the safe part of
  the base library (`assert`, `error`, `pcall`, `xpcall`, `ipairs`, `pairs`, `next`,
  `select`, `tostring`, `tonumber`, `type`, `raw*`, `setmetatable`, `getmetatable`).
- **Not available:** `io`, `os`, `package`, `debug`, `require`, `dofile`, `loadfile`, `load`,
  `loadstring`, `collectgarbage`, `_G`. A script cannot touch the file system, the network,
  the process, or load compiled bytecode. (The one door to the network is a match:
  `zigame.net.host` / `join`, only in the person's own play of a trusted project, or in
  the agent's run once the person allows that request; docs/NETWORKING.md.)
- **`zigame` is read-only:** assigning to it (or to `zigame.world`, `zigame.input`) is an
  error, so one script cannot reshape the API for the others.
- **Instruction budget:** ~5 million VM instructions per call (per `on_update`, per timer,
  per coroutine resume). Past that the call is aborted with
  `script exceeded N instructions in one tick` — an infinite loop costs one frame, not the
  editor. **Over budget stays over** until the next call starts: the hook then runs on every
  instruction, so a `pcall` that catches the error buys one instruction, not a fresh budget
  (`while true do pcall(f) end` used to run forever). The two library functions that loop
  in C, where no instruction is counted — `string.rep` and `table.move` — refuse more than
  16,777,216 repeats or elements (`limits.bounded_libraries`); `string.rep("", 1 << 62)`
  passed Lua's own size check and spun for 2^62 steps, and a `zigame.fields` default of
  `(""):rep(1e18)` hung the editor when it opened the project. Pattern
  matching (`string.find`/`match`/`gsub`) still runs in C unbounded: keep patterns simple.
- **Memory cap:** 64 MB of live Lua memory. Exhaustion becomes a normal Lua error
  (`not enough memory`), not a crash. An action started then is refused (`out of memory`), and a
  cue is played but no `cue` listener hears of it.
- Both limits are configurable by the host (`ScriptRuntime.Options`).
- **A number becomes an integer field only when it fits:** `self:set("Camera", { priority =
  1e19 })` on a field with no declared range is an error for the script — it used to be a
  panic in `@intFromFloat` — and an `entity` default in `zigame.fields` is clamped.
 A binding that takes a number as a count, index or mask reads a NaN,
  an infinity or a value no 64-bit integer holds as no value (`bindings.intPart`):
  `zigame.fight.set_input(f, { dir = 1e10 })` is no direction, not a crash, and
  `zigame.tilemap.world_to_cell` answers nil for a point no cell holds (huge, infinite or
  NaN) — it is on the read-only list, so a watch reached it. `zigame.camera.shake` ignores a
  NaN or infinite intensity or duration (`CameraComponent.triggerShake`).
- **A binding reads its arguments before it holds the world.** Reading a table field runs its
  `__index`, which is the script's own code and may spawn, add or remove components; a
  binding takes its component or instance pointer after the last such read, and from there
  reads only raw. `fight.set_input` with an `__index` that added 64 Fighters wrote into the
  freed store, and the crowd queries (`flow_at`, `in_radius`, `nearest`, …) read a simulation
  that a point whose `__index` removed the Crowd had freed. A string read
  out of a table is copied before the binding reads on (`tableString`): once popped it is
  Lua's to collect, and `net.host` handed the session a freed model name.
- **A binding copies what it reads before it builds its answer.** Every table, string or
  handle it pushes is a Lua allocation, and an allocation may run a `__gc` finalizer — the
  script's own code again. `entity:children()` held the children slice while it made one
  handle per child, and a finalizer that reparented entities moved it; the result builders
  (`children`, `ragdoll.state`, `fight.state`/`stage`/`projectiles`, `cloth.stats`/`particle`,
  `crowd.stats` and the crowd queries' rows) copy first.
- **Script files are `.lua` files in the project, reached through no link:** a `Script`'s
  file and `zigame.require` read nothing else, and refuse a path with a symbolic link or
  junction on the way (`ScriptRuntime.readScript`, `project.linkOnTheWay`), in every project,
  trusted or not. `require(".env")` used to read the file, and Lua's syntax error quoted its
  words to the console; a cloned `scripts/x.lua -> ~/.ssh/id_ed25519` read the key.

## The console

The editor's log drawer has a console, and the agent has
the same Lua, read-only, through the `eval` tool; `zigame eval <dir> <expression>` is the
third door. A line runs in **this** state — the game's own — against the live
world:

```text
Enemy.Transform.position.y          -- an entity by name, a component, a field
vars.coins                          -- a game variable
entity("Start Flag").Transform      -- a name that is not an identifier
entity(12).name                     -- an entity by id
physics.is_grounded(Player)         -- the read-only physics questions
crowd.count(Swarm)                  -- the crowd's questions: count, in_radius, in_cone, count_in, raycast, unit, nearest, stats, flow_at
cloth.stats(Tights)                 -- read-only cloth telemetry: stats, particle (docs/CLOTH.md)
world.find_by_tag("enemy")          -- read-only world queries, time.*, planet.*, terrain.*
nav.distance(Guard, Player)         -- what is asked about the way: route, can_reach, nearest, best_spot, state, find_path
Player:position()                   -- the Transform shortcuts that read: position, rotation, scale
world.get_many(world.find_by_tag("enemy"), "Health", "current") -- one field of many entities
```

An unknown global is an entity by name, so `Player` is the entity called `Player` (nil when
there is none). A line is tried as an expression first and as a statement second, and the
answer is rendered compactly: `0.6`, `"Player"`, `(0, 0.6, 2)` for a vector, `{a = 1, b = 2}`
for a table, several results joined with commas.

**Read-only unless the person typed it.** Watches and the agent's `eval` see snapshots: a
component read is a copy, `Player.Transform = …`, `vars.coins = 3`, `Player:set(…)` and
defining a global are errors, `zigame` is not there, the shared libraries are read-only, and
`math.random` is gone — a watch that drew a number would shift every number the game draws
after it. **Read-only is the runtime's rule** (`ScriptRuntime.read_only`), not the shape of
the environment: every binding that changes the game — a handle's `set`/`add`/`remove`,
`zigame.world.spawn`/`destroy`, the timers, `emit`, `vars.set`/`add`, save, scene, ui,
audio, particles, the crowd's spawn/damage/kill, the cloth's wind/impulse/grab/pin/unpin/reset, rumble and
the physics pushes — raises during a read-only line, so an
entity handle found INSIDE a component (`Cam.FollowCamera.target`) or handed back by
`physics.raycast` cannot write either. Until 2026-09-26 only the handles the console made
itself were wrapped, and `eval` could write through the others. A line typed into the console can write: `Player.Transform = { position = { y = 5 } }`
(the fields you list, as `set` does; the component is added when missing), `vars.coins = 3`,
the handle methods, the whole `zigame` API, and globals of its own that last the session
(`speed = 2`). While the game plays, what it changes is a play-mode edit the Keep card offers
back at Stop; while stopped, it is one `edit:` checkpoint.

The same sandbox holds: the instruction budget stops `while true do end`, the memory cap
applies, and a console line owns no timers (`zigame.after` refuses). A console error is
reported as `console:1: …` and is never a script failure.

The console's writes are the person's. When the agent changes the game with Lua it uses its
own door, `run_lua` (next section); `eval` stays the read-only watch language.

## The agent's Lua

`run_lua` runs a **chunk** — statements, not one line — in the game's own state with a
script's API, and answers what the chunk returned plus every entity it touched. It is an MCP tool, `zigame lua <dir> "<chunk>"`
and the chat's `/lua`:

```lua
-- a row of coins along x, and everything that moves twice as fast
for index = 1, 5 do
  local coin = zigame.world.spawn("Coin " .. index)
  coin:add("Transform", { position = { x = index * 2, y = 1, z = 0 } })
  coin:add("MeshRenderer", { mesh = "sphere", material = "gold" })
end
local faster = 0
for _, enemy in ipairs(zigame.world.entities()) do
  if enemy:has("Mover") then
    enemy:set("Mover", { speed = enemy:get("Mover").speed * 2 })
    faster = faster + 1
  end
end
return { coins = 5, faster = faster }
```

The tool answers one JSON object:

```json
{"value": {"coins": 5, "faster": 2},
 "touched": [{"entity": 7, "name": "Enemy", "set": ["Mover"]},
             {"entity": 9, "name": "Coin 1", "spawned": true}]}
```

- **When to use it.** A change to many entities, or one worked out by a formula, is one chunk;
  a few fields of one entity are `set_component`, which is typed, validated field by field and
  auto-approved. `run_lua` is a mutating tool the hosted CLI asks about (it is not on the
  allowlist), so the person sees the chunk before it runs; "always allow" in the CLI is theirs.
- **The environment is a script's**, made fresh for every chunk: `zigame.world`, an entity's
  `:get`/`:set`/`:add`/`:remove`/`:has`, `zigame.vars`, `physics`, `audio`, `ui`, `save`,
  `scene`, the safe base library and `math`/`string`/`table`/`utf8`/`coroutine`. No `io`, `os`,
  `package`, `debug`, `load`, `require` or `dofile` (the same list as "The sandbox"). Two
  differences from a script, both about what a chunk may not leave behind: the five shared
  libraries are **read-only** (`string.format = nil` is `string is shared by every script`),
  and the chunk's **globals die with it** (the next chunk does not see `speed = 2`). It runs
  with no `self` and owns no timers (`zigame.after` refuses).
- **The budget is a script's**: ~5 million instructions per chunk, over-budget-stays-over (a
  `pcall` loop cannot buy a fresh budget), `string.rep`/`table.move` bounded, the 64 MB memory
  cap. `while true do end` answers `script exceeded 5000000 instructions in one tick` (the
  scripts' own words) and the game goes on.
- **The answer**: one value is its JSON, several are a list, none is `null`; an entity handle
  is its id (the conversions of "Project tools"). An answer past 256 KiB is refused with the
  reason: return a count or a few fields, not the world. A chunk up to 64 KiB is compiled; a
  lone expression is returned without `return`, as in the console.
- **What a ray finds.** While the game plays, or is paused, a ray, a cast and an overlap of a chunk
  find what a script's find in the tick: the ground of a `Planet` or a `TerrainVolume` and what grows
  solid on a landscape too, however far from the camera and from the first tick on. Asking changes
  nothing of the game. How high the ground is, `zigame.terrain.height` says without a ray.
- **A chunk that fails changes nothing.** The answer is the tool's error, `run_lua:3: attempt to
  index a nil value`, and everything the chunk did before that line is **taken back**, so the
  chunk, corrected and sent whole, makes each thing once. That is every entity it spawned,
  destroyed, reparented or changed, the bodies it pushed, what it broke with `break_now` (whole
  again, its joints on it: docs/PHYSICS.md → "A trial"), a crowd's units, a planet's digs, the
  screens and the tables of their lists, the events and scene changes still waiting, the time
  scale and `math.random`: the world goes back as bytes, a rollback's way
  (`ops/lua_take_back.zig`), so a running game goes on as if the chunk had never been sent, and
  a match with other machines stays in step. A screen the chunk hid is the same one again, with
  what the player had typed, chosen and scrolled on it. The JSON says how many changes went
  (`"taken_back": 3`) and names the calls whose effect had left the game and stays
  (`"not_taken_back": ["zigame.save.write"]`): saves, sounds, the network, rumble, a push on a
  cloth, a dig in a match whose host orders the digs, and what a chunk itself chose, scrolled,
  set, played or moved on a screen (`zigame.ui.select`, `scroll_to`, `set_value`, `play`,
  `set_window`, `set_language`). What could not be put back is named there in words, as
  `the bodies' speeds` after a chunk that broke a thing into more pieces than there are places
  for bodies. A table a `zigame.require` module keeps is not taken back either.
- `zigame.save.read` loads its save when the chunk has finished, as it waits for the end of the
  script phase in a game's own script: a chunk that fails has loaded nothing. While the game
  plays, what the save puts back is the running game's: it never reaches the scene Stop restores.
- `"keep_changes": true` keeps what the chunk did before the error, and `touched` says what. A
  person's own door, `/lua` and `zigame lua`, always keeps it; the command line does not commit
  a failed chunk, and its process ends with the change unsaved. A machine without the memory to
  take a chunk back keeps it too, whole, and the error says so.
- **A read-only turn refuses it** (Explain; `AgentSession.toolGate`), like every mutating tool.
- **Stopped**, the world is the scene: the change is made and the **next checkpoint carries
  it** — the turn's own at the end of the agent's reply, a `/lua` row's `edit:` one, or the
  command line's `edit: Lua: <first line>`. That commit's message body names every chunk whose
  change it holds, one line each: `run_lua: <first line of the chunk> (3 changes)`
  (`Session.lua_notes`; the history reads subjects only, so the body is for `git log`).
- **While the game plays**: the agent's chunk that changes a component of an
  entity that was there at Play changes it in the scene Stop restores too — what the agent was
  asked for is a change to the scene — and the turn's checkpoint commits it. An entity the
  chunk spawns or destroys, or one the game made after Play, stays in the running game; the
  answer's `playing` object counts both (`kept_in: "scene"`, `kept`, `running_only`). An id the
  game recycled is not taken for the scene's entity: the running entity is matched by id AND
  name. `ops/run_lua_ops.zig` (`applyToScene`) parses the play snapshot once and writes it once
  for the whole chunk, never once per change. `"running_only":
  true` keeps the whole chunk to the running game, for a test's set-up Stop should throw away.
  The person's `/lua` typed while playing follows the console's rule instead: play-mode edits
  the Keep card offers back at Stop (`kept_in: "keep_card"`).
- A chunk's write is not in a `.replay`, as a console write is not: a recording of a session
  the agent changed with Lua will not reproduce past that frame.

## When a script fails

Nothing a script does can take the engine down. An error is caught, recorded with the
entity, the file, the phase (`load`, `start`, `update`, `destroy`, `timer`, `event`), the
line and the Lua traceback, and written to the engine log. **The instance is then skipped**
until the file is reloaded — one error, not one per frame. Other scripts keep running.

Fix the file and save: the watcher reloads it, the failure clears, and `self.state` is still
there.

## What a script costs

Every call the runtime makes into a script — `on_update`, a timer, an event listener, a
coroutine's resume, and on its first frame the chunk and `on_start` — is timed and added to
**that instance's** cost for the frame (`ScriptRuntime.slowest` answers the costliest). A player's
action that the engine runs between two updates (docs/NETWORKING.md → "Predicted actions") counts in the next. The
editor's perf overlay and its budget warning read it: when the game stays over its frame
budget and scripts took the time, the warning names the entity whose script cost the most
across the slow frames, with the script's path (docs/TESTING.md → "The perf monitor"). A timer or a coroutine is billed to the script that
started it. Nothing about the cost is visible to the script itself.

The same calls are added up **by file** (`ScriptRuntime.costs`), over every entity that runs it:
200 coins with one script are one row. Up to 4,096 files have one; what the rest take is told as that.
`zigame perf` and `get_perf` name the dearest file, the entity in it that costs the most and **the line
the time goes to** (docs/TESTING.md → "Why is it slow?"). The line comes from Lua's line hook, which times every line while it is on; the lines inside a
function are its caller's until it returns to it, and a call into the engine (`zigame.world.set`,
`string.rep`) is the line's that made it. A script runs several times slower under it and computes the
same. A run that nobody sees has it on for a few frames, over the 16 dearest scripts
(`ScriptRuntime.lookForLines`), with room for about 3,000 lines in 768 files. A line there is no room for
is never told as another one: then the script has no line. In a game that goes on, only the script that leads is watched, until it
has done what it does in a frame, and those frames are in no cost (`lookForLinesOf`).

**How many entities Lua can move.** 20 script instances move 10,000 or 100,000 sprites
bouncing in a 1280x720 view, three ways, measured 2026-12-09 with `zigame bench`
(ReleaseFast, headless, a Ryzen AI Max+ 395): the median of three runs, each next to a run of
the build before Lua's patch (in brackets). The machine was busy with other builds (a load of
65-103), so read the milliseconds against each other: on 2026-12-08, at a load of 15-20 and
before `set` got cheaper, the first row cost 7.3 ms and 60 ms. The instruction counts do not
depend on the load.

| How each step writes | Scripts, 10,000 | Scripts, 100,000 | CPU instructions, whole frame, 10,000 |
|---|---|---|---|
| `b:set("Transform", t)` per sprite | 10.2 ms (11.4) | 126 ms (139) | 55 M (68 M; 85 M before `set` got cheaper) |
| `b:set_position(x, y)` per sprite | 7.1 ms (8.1) | 97 ms (107) | 35 M (48 M) |
| arrays, and one `zigame.world.set_many(ids, "Transform", "position", xs, ys)` per instance | 1.4 ms (1.9) | 20 ms (28) | 20 M (26 M) |

So: move one thing with `set_position` (no table is built or read), and many things that move
every step with `set_many`, which crosses into the engine once for the whole list ("Many
entities in one call"). What is left is Lua running the script's own loop. The instruction
budget (what stops `while true do end`) is counted inside Lua's own instruction loop, a
decrement per instruction: zigame's Lua carries a small patch for it (vendor/lua/PORTING.md).
Stock Lua's count hook sent every instruction through a function call. With the patch the
frames above run 20-27 % fewer instructions and 6-17 % fewer cycles (at 10,000 and 100,000),
2-4 % more instructions than a measurement build that set no hook at all.
For more than about 100,000 entities moving every step, write the system in native code
(docs/PROJECT_FORMAT.md → "Native code"): with the same 100,000 sprites moved there, the whole
step took 2.9 ms on 2026-12-08. The perf-check `sprites` scenario holds the `set` row at 10,000
and `sprites_batch` the `set_many` row (docs/TESTING.md).

**What a table costs.** A component read returns tables: `get("Transform")` is 11 blocks of Lua
memory, a vector 3, an entity handle 2. They come from memory the script runtime keeps and
reuses (`src/scripting/block_pool.zig`), so a running script asks the system for nothing, but
each one is still garbage the collector has to clear. `zigame bench` prints them as `script mem`
(blocks per frame; docs/TESTING.md → "What is counted, and what is not"). The habits that lower
it are the ones above: `set_position` over `set("Transform", t)`, one `get` kept in a local over
several in the same step, and the batch calls for many entities.

**Native code in the browser.** The browser build carries it too: `zigame build --web` links
`src/` into the page's module for a trusted project (docs/WEB.md → "Native code"), so a loop moved
to Zig runs in a web game as well, with the same digests. The project guide's `native` recipe walks
the move.

## Hot reload

Saving a script re-runs its chunk in a fresh environment for every entity using it, then
calls `on_reload(self)` if the file defines it. **`on_start` does not run again**: the
instance has already started. What survives: `self.state`, and every component value (that
lives in the ECS, not in Lua). What does not: the chunk's locals and the instance's globals,
its timers, its coroutines and its event subscriptions — re-register those from the chunk's
top level or in `on_reload`. So setup `on_start` keeps in a local is gone after a save (the
next use reads "attempt to index a nil value"): keep it in `self.state`, or build it again
in `on_reload`.

```lua
local signs -- a local: a hot reload starts it over as nil

function on_start(self)
  self.state.round = 1     -- survives a hot reload
  signs = find_signs()     -- does not: rebuilt below
end

function on_reload(self)
  signs = find_signs()
end
```

## A name that changed

A function, a method, a callback, a component, a field or a word that gets another name keeps the
old one. A script that says it goes on working, and the log says once a run what it is called now,
with the script's line. `zigame check` lists every use, and `zigame upgrade` rewrites them
(docs/PROJECT_FORMAT.md → "When a name changes"). No name has changed since 1.0.0.

## A complete example

`scripts/coin.lua` — a coin that spins, pulses while the player is near, and collects itself
when the player is within a metre.

```lua
-- Tuning lives at the top level: it is re-read on every hot reload.
local pickup_range = 1.0
local spin_speed = 120

function on_start(self)
  self.state.collected = false
  self:add("Spinner", { axis = { 0, 1, 0 }, degrees_per_second = spin_speed })

  -- Cheap proximity check four times a second instead of every frame.
  self.state.watch = zigame.every(0.25, function()
    if self.state.collected then return end
    local player = zigame.world.find("Player")
    if not player then return end

    local here = self:get("Transform").position
    local there = player:get("Transform").position
    local dx, dy, dz = here.x - there.x, here.y - there.y, here.z - there.z
    local distance = math.sqrt(dx * dx + dy * dy + dz * dz)

    if distance < pickup_range then
      self.state.collected = true
      self.state.watch:cancel()
      zigame.emit("coin:collected", { id = self.id, value = 10 })
      zigame.log("collected by", tostring(player))
      zigame.world.destroy(self)
    elseif distance < pickup_range * 4 then
      -- Near: spin faster the closer the player gets.
      self:set("Spinner", { degrees_per_second = spin_speed * (2 - distance / (pickup_range * 4)) })
    else
      self:set("Spinner", { degrees_per_second = spin_speed })
    end
  end)
end

function on_destroy(self)
  if not self.state.collected then zigame.log("coin removed before it was collected") end
end
```

The scene needs an entity named `Player` with a `Transform`, and the coin needs a `Transform`
plus `Script { path = "scripts/coin.lua" }`. A `score.lua` on any entity can listen for
`coin:collected` (see [Events](#events)).

## Testing a script

A script is verified the same way a person plays: press something, step, look at what
happened. The whole harness is [TESTING.md](TESTING.md); this is the part that touches Lua.

**A play test is Lua too.** Put it in `tests/` and run `zigame test .` (or `zigame check .`,
which runs them, or ask the agent — it is the `run_tests` tool). Every template ships one.

```lua
-- tests/coin.lua
test("a coin collects itself when the player reaches it", function(t)
  t.load("scenes/main.json")
  t.press("right", 0.5)          -- press an ACTION for half a second, and step through it
  t.step(30)
  t.expect_event("script_event", 60)                 -- the coin emitted something
  t.expect(t.component("Score", "Label"):find("Coins: 1") ~= nil, "one coin")
end)
```

The `t` table is a different API from the `zigame` one your game scripts use: it drives the
engine from **outside** the world (load, inject input, step, assert), while `zigame.*` runs
**inside** it. A test file has no `self` and no `on_update`. The full list of `t.*` calls is
in [TESTING.md](TESTING.md#the-dsl).

**Randomness is seeded.** `math.random` starts from `project.json`'s `seed` (default `1`) at
every state creation, so two runs of the same input draw the same numbers and a `.replay`
reproduces exactly. Change `seed` to shuffle a playtest — and remember that changing it
changes every state digest.

**`zigame.emit` is traced.** Every emitted event becomes a `script_event` row with the frame
it happened on, so `zigame events .`, the `events` tool and `t.events{ kind = "script_event" }`
all show it. That is usually the fastest way to answer "did my reaction fire at all?" —
faster than adding a `zigame.log`.

**A failing script is an event, not a hang.** The instruction hook (5 M VM instructions per
call) turns an infinite loop into an ordinary Lua error inside the enclosing `pcall`: it
becomes a `script_error` row with the file and line, `check` lists it, the instance is
skipped from then on, and the engine keeps running. The memory cap works the same way. So
`t.events{ kind = "script_error" }` returning an empty array is a real assertion — several
templates make it one.

**When a value goes NaN**, the engine names it for you: a `nan_guard` event says which
entity, component, field and lane went non-finite (`Transform.position.y is not a number`),
which is almost always a divide by a zero-length vector in a script.

## A table's metamethods run inside `self:set`

When a script passes a table with a metatable to `self:set`/`self:add`, its `__index` (and any
`__gc` a Lua allocation triggers) runs while the engine reads it. The engine therefore applies the
table to a COPY of the component and writes the copy back afterwards, so a metamethod that spawns
or adds components cannot corrupt the one being edited (a use-after-free the tests pin since
3dab065). Nothing changes for ordinary tables.
