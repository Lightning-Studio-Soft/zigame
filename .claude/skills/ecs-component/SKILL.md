---
name: ecs-component
description: Add a built-in ECS component to the zigame engine — component struct, `describe`-built metadata (FieldDescriptors + ComponentMeta), unit tests, round-trip coverage, and registration in registerBuiltins(). Use when adding a new engine component that the inspector/serialization/schema/MCP should know about.
---

# Add a built-in ECS component

The Component Registry is the engine's spine — the inspector, the scene serializer, the
JSON Schema export, the MCP tools and (future) Lua all read the same metadata, so a
component is **data plus descriptors**; nothing else needs code. Read
`src/components/spinner.zig` (self-contained, with a system) and
`src/components/transform.zig` (metadata for a struct that lives elsewhere) as templates,
`src/ecs/component_meta.zig` for the metadata types, and `docs/PROJECT_FORMAT.md` for the
JSON conventions.

## What a component needs

- **A plain-data struct** with defaults for every field (`T{}` must be valid — `describe`
  captures it as the component's default bytes). Alignment ≤ 16. Storage conventions the
  generic code relies on:
  - numbers: `f32`/`f64` (`.float`), any 8/16/32/64-bit int (`.int`), `bool`;
  - vectors and colors: `math.Vec` (`@Vector(4, f32)`) for `.vec2/.vec3/.vec4/.color`;
  - strings: a `[N]u8` buffer plus a `u8` length field (`mesh: [32]u8`, `mesh_len: u8`),
    NUL-terminated; the longest value is `N - 1` bytes;
  - enums: `enum(u8)` with tags `0..n-1` in declaration order; variant names are the JSON
    values (`"perspective"`), so keep them lowercase;
  - entity references: `Entity` (`u32`).
- **`fields: [N]FieldDescriptor`** — one per exposed field, **no offsets or sizes**:
  `.{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0, .max = 10, .tooltip = "..." }`.
  `.name` must equal the struct field name (a mismatch is a compile error). Strings name
  their length field: `.len_field = "mesh_len"`. **Every field needs a `tooltip` and every
  component a `description`** — they are the drawer's tooltip, the schema's `description`
  and the generated table in `docs/PROJECT_FORMAT.md`, and `components/docs_tests.zig`
  fails when one is missing.
- **A field added to a component that has shipped sets `.omit_default = true`**: a scene
  leaves it out while it holds its default, so an old scene opened and saved is
  byte-identical (no "Your changes" commit the person never made). The 1.0.0 fixture test
  in `serialization_tests.zig` fails until it does (docs/PROJECT_FORMAT.md → "Fields at
  their defaults").
- **A group of fields most entities leave alone names a section**: `.section = "Clear coat"` on
  each, next to one another. The drawer folds them under one heading until one is set
  (docs/EDITOR.md); nothing else reads it.
- **Runtime state is a field WITHOUT a descriptor.** A `Trigger`'s "who is inside", a
  `Timer`'s `elapsed`, a `Label`'s substituted line: leave them out of `fields` and they
  never reach the scene file, the schema or the state digest, while still living in the
  component. Say so in a doc comment — `/// Runtime only (never serialised)`. `self:get`
  cannot see such a field either: when a script needs it (a hinge's angle, a car's
  speed), add one read-only call — `zigame.physics.ground`, `.joint` and `.vehicle` in
  `scripting/bindings.zig` are the worked examples. A system that WRITES runtime state
  back from an engine (physics' `writeBack`) is the only writer; audio never writes the
  world at all (the occlusion amount lives in the mixer).
- **Per-entity runtime state the RENDERER reads** (a particle pool, foot IK's targets) is a
  **hidden side-table component**: an unregistered type stored through the comptime API
  (`world.setComponent(entity, particles.Pool, …)`, `animation.foot_ik.Targets`). The
  registry, the schema, the digest and the scene file never see it, and Stop and a scene
  load drop it with the world. It must own nothing that needs freeing (the store copies
  bytes), and a big one is built in place (`particles/system.zig`'s `poolFor`).
- **A row table** when the component holds a small list (`Reactions`, `Variables`): a
  `rows: [N]Row = @splat(.{})` array plus a `u8` count, declared as a `RowsDescriptor`
  and built with `component_meta.describeWithRows(T, info, &fields, &rows)`. The row's own
  fields are ordinary descriptors resolved against the ROW type. Reactions are shared:
  `pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};` gives the component the
  same four columns every other behaviour has, and `reactions.run` finds it by name.
- **`meta = component_meta.describe(T, .{ .name = "Speed", .category = "...", .description = "..." }, &fields)`**
  — fills `offset`/`size`/`capacity`/`len_offset`/`enum_names`/`signed` and `default_bytes`.

## Steps

1. **Component file** — `src/components/<name>.zig`: the struct (or an import of it),
   `fields`, `meta`. A behaviour goes next to it as `pub fn tick(world: *World, dt: f32)`
   iterating `world.entitiesWith(T)` (see `spinner.zig`).

2. **Register** — in `src/components/mod.zig`: `pub const <name>_mod = @import(...)`, the
   type and `<name>_meta` re-exports, and append the meta to `builtin_metas` (its position
   is the order components appear in scene files; append, never reorder).

   A **behaviour** component ticks from `components/behaviours.zig` instead of on its own:
   `pub fn tick(ctx: *reactions.Context, dt: f32)` emits onto `ctx.bus` and lets the
   reaction rows do the rest, and anything it destroys is removed in a `reap` pass AFTER
   the rows have run (or a `death` row cannot read the entity it is about).

3. **Tests** — `src/components/<name>_tests.zig` pulled in from `mod.zig`'s `test` block:
   defaults, the system's behaviour, and the descriptor count. Then add the component with
   non-default values to `populate()` in `src/scene/serialization_tests.zig` so the
   generic round trip covers it, and bump the registry count in
   `components_tests.zig` (`registerBuiltins succeeds`). A behaviour also wants a test
   through `behaviours.tick` (the phase it really runs in) and, if it is part of a phase
   gate, a step in `src/ops/gate<n>_tests.zig` driven through `ops`.

4. **Docs** — the built-in table in `docs/PROJECT_FORMAT.md` is **generated**: run
   `zig-out/bin/zigame docs components --out docs/PROJECT_FORMAT.md` (a test fails when it
   has drifted). Add the component's row to the Lua table in `docs/SCRIPTING.md` by hand.
   If it needs validation beyond types/ranges (a referenced file must exist, a variable
   must be declared), add a check in `src/project/validate.zig` with a test.

5. **Verify** (repo root, pinned compiler):
   ```bash
   tools/zig fmt src/
   tools/zig build test       # core tests — components live here, no C deps, fast
   ```
   `tools/zig build test:all` if a GPU/scene layer consumes the component.

## A behaviour component (Phase 10 onwards)

Most new components are behaviours: they do something every frame and say what
happened. Five extra rules, all of them already worked examples in
`src/components/`:

- **It ticks from `behaviours.zig`, not on its own**:
  `pub fn tick(ctx: *reactions.Context, dt: f32) void`. `ctx` carries the world,
  the registry, the event bus, and optional hooks for sound, input and the scene
  request. Add the call to `behaviours.tick` **in the documented order** and say
  in the file's doc comment why it belongs where you put it (motion before
  volumes, damage before the switches that react to it, the camera last).
- **It emits rather than acting at a distance.** `ctx.bus.emitAbout(kind, entity,
  other, number)` for a vocabulary event, `ctx.bus.emitNamed(.custom, "landed",
  …)` for a named one. Reaction rows on the entity the event is ABOUT run when
  the bus is drained, later in the same frame; a new `Kind` variant goes at the
  END of the enum (the value is serialised by name, but the order is the drawer's
  dropdown).
- **`reactions.rows_descriptor` is shared.** `pub const rows =
  [_]RowsDescriptor{reactions.rows_descriptor};` plus
  `component_meta.describeWithRows(...)` gives the component the same four
  columns every other behaviour has, and the generic runner finds it by name. A
  component may carry a second row table of its own (`Mover.points`,
  `SpriteAnimator.clips`) — both go in the same array.
- **Volumes go through `components/volume.zig`** (`Box`, `boxOf`, `gather`,
  `matchesTag`), so "what is standing in this box" means one thing across
  `Trigger`, `Hitbox`, `Checkpoint`, `Switch` and `SceneLoader`. Copying an
  entity goes through `components/clone.zig`, which is allocation-free per
  component and generic over the registry.
- **Destroying is a `reap` pass, not a `destroyEntity` mid-tick.** Mark the
  runtime flag (`spent`, `dead`, `taken`), let the rows run, and remove in a reap
  called from `behaviours.tick` after `reactions.run` — or a `death` row cannot
  read the entity it is about.

A behaviour's test file uses `components/behaviour_test_support.zig`: a world, a
registry, a bus, an action set (`actions.press(name)` and `actions.hold(name,
value)` — a stick is a value, not a bool), a recorder of every drained event,
a toy simulation for `CharacterBody` (`fixture.simulate = true`, so a controller
can be tested without starting Jolt), and `run(frames)` / `runSeconds(s)` over
the whole phase. Write the test against the PHASE, not against your `tick`, or
the ordering contract goes untested.

- **Input is a hook, not an import.** A behaviour asks `ctx.actionDown("fire")`
  or `ctx.actionValue("Horizontal")`; the session answers from the project's
  input map (`runtime/action_map.zig`). Never name a KEY in a component — a key
  cannot be rebound and a controller cannot press one.
- **What a player does is an action** (docs/NETWORKING.md → "Predicted actions").
  Before a behaviour does something for a player it asks `ctx.asks(entity)`: true,
  and it starts `ctx.act("@name", entity, target, json)` instead, whose handler is
  a row in `ops/action_handlers.zig` and runs the same function on both machines.
  Where `ctx.showsOnly(entity)` it does nothing: another machine runs that rule.
  `components/shooter.zig` is the example, eight lines of it.
- **Physics is a hook too** (`ctx.moveCharacter` / `ctx.jumpCharacter`), because
  the components tier must not depend on the physics layer. A session with no
  simulation answers false, and the component is inert rather than broken.
- **Anything that touches a file waits for the end of the frame.** A scene load
  and a save are REQUESTS on the context (`ctx.requestScene`, `ctx.requestSave`)
  that the host performs after the tick — a world cannot be replaced while it is
  being walked.

## A UI widget (Phase 11 onwards)

A widget is a component like any other, plus four things (docs/UI.md, and
`src/components/panel.zig` is the shortest worked example):

- **It declares the eight placement fields verbatim** — `anchor`, `pivot`,
  `offset`, `size`, `width_mode`, `height_mode`, `safe_area`, `visible` — with
  its own defaults, and takes the shared descriptors with
  `pub const fields = ui_common.withCommon(&own_fields);`. Zig has no struct
  mixin, so the fields are copied and the DESCRIPTORS are not: a widget that
  misspells one is a compile error in `ui_common.boxOf`, which reads them by
  name.
- **A colour field is a string, not a `.color`.** It holds a theme role
  (`surface`, `accent`, `danger`, …), a `#rrggbb` literal, `none`, or nothing —
  which takes the widget's default role. That is what makes a whole game
  restyle from one sheet; a `.color` field would pin the value into every
  screen file.
- **A size of 0 and a radius of −1 mean "the theme's"**, so `theme.radiusOf` /
  `textSizeOf` / `paddingOf` are the only places those defaults live.
- **It is laid out by `src/ui/layout.zig`, which must learn it**: a `Kind`
  variant, a `kindOf` line, a `boxOf` line and a `describe` arm. Nothing else
  draws — `gpu/hud_dvui.zig` paints the `Node`s the layout produced, so a
  widget with no painter arm is laid out and invisible, which the fixture test
  in `src/ui/render_tests.zig` catches.

And one trap that is not about widgets at all: **`Bus.beginFrame` clears this
frame's queue** before swapping the next frame's in, so the order is always
*begin, emit, drain*. Emitting a `click` and then calling `beginFrame` throws it
away — the button presses and nothing happens (`ui/stack.zig` says so where it
would bite again).

## Notes

- Serialization, `applyComponentJson`, the JSON Schema, the agent guide's component list
  and `zigame check` are all generic over the descriptors: **do not** write per-component
  JSON code.
- `FieldDescriptor.min`/`max` are enforced on load and by `set_component`; a value outside
  them is an `InvalidValue` with a message naming the range — set them where a bad value
  would break rendering (e.g. `fov` 1..179).
- Keep components in the **core** layer (no C deps) so they stay in the fast
  `zig build test` target.
- **A component for ONE game is not a built-in**: it goes in that project's `src/root.zig`
  as native code (DECISIONS D30, docs/PROJECT_FORMAT.md → "Native code") — the SDK's
  `zigame.describe` takes the same descriptors with the same comptime checks, and the engine
  registers it after the built-ins, so every generic door above takes it. If you change the
  storage conventions here (a new `FieldType`, a new layout rule), change `src/native/sdk.zig`
  and `module.zig`'s checks with them: a comptime assert holds the two `FieldType` lists equal,
  and `native_tests.zig` compares an SDK descriptor with `describe`'s for every field type.
- Report which files changed and the test result.
