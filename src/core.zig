/// zigame-core: ECS, math, components, serialization, the ops layer, scripting.
/// No prebuilt or system C dependencies (Lua is compiled from source by Zig), so
/// it is usable anywhere: headless servers, tools, tests.

// ─── Math ────────────────────────────────────────────────────────────────────

pub const math = @import("math/vec.zig");
pub const Transform = @import("math/transform.zig").Transform;
/// Quaternion ↔ Euler degrees, for showing a rotation to a person
/// (the inspector's rotation lanes).
pub const euler = @import("math/euler.zig");

// ─── The engine's version ────────────────────────────────────────────────────

/// Written once: `version.engine`, `version.tag`, `version.caption`.
pub const version = @import("version.zig");

// ─── ECS ─────────────────────────────────────────────────────────────────────

pub const ecs = struct {
    pub const sparse_set = @import("ecs/sparse_set.zig");
    pub const world_mod = @import("ecs/world.zig");
    pub const component_meta_mod = @import("ecs/component_meta.zig");
    pub const component_registry_mod = @import("ecs/component_registry.zig");
    pub const erased_store_mod = @import("ecs/erased_store.zig");
    /// Generic field reads/writes through descriptors (the runtime spine).
    pub const field_access = @import("ecs/field_access.zig");
    /// A World as bytes and back, for a rollback every frame (docs/NETWORKING.md).
    pub const world_snapshot = @import("ecs/world_snapshot.zig");
    /// What a stretch of code did to a World, and how to take it back.
    pub const world_journal = @import("ecs/world_journal.zig");

    pub const SparseSet = sparse_set.SparseSet;
    pub const Entity = sparse_set.Entity;
    pub const null_entity = sparse_set.null_entity;
    pub const EntityAllocator = sparse_set.EntityAllocator;
    pub const World = world_mod.World;
    pub const Name = world_mod.Name;
    pub const Parent = world_mod.Parent;
    pub const Children = world_mod.Children;
    pub const ErasedStore = erased_store_mod.ErasedStore;
    pub const ComponentMeta = component_meta_mod.ComponentMeta;
    pub const FieldDescriptor = component_meta_mod.FieldDescriptor;
    pub const FieldType = component_meta_mod.FieldType;
    pub const typeId = component_meta_mod.typeId;
    pub const describe = component_meta_mod.describe;
    pub const ComponentRegistry = component_registry_mod.ComponentRegistry;
    pub const RowsDescriptor = component_meta_mod.RowsDescriptor;
    pub const DynamicFields = component_meta_mod.DynamicFields;
};

// ─── Components ──────────────────────────────────────────────────────────────

pub const components = @import("components/mod.zig");

/// The Spinner built-in and its `tick(world, dt)` system.
pub const spinner = components.spinner_mod;

/// glTF skinned-animation evaluation and the `Animator.time` tick system (docs/RENDERING.md → "Animation").
pub const animation = @import("animation/animation.zig");

/// The `ParticleEmitter` CPU simulation and its `tick`/`burst` system (docs/RENDERING.md → "Particles").
pub const particles = @import("particles/particles.zig");
/// Effects, each one a file: emitters, beams, lights, decals, sounds, shake and
/// screen effects on one time line (docs/EFFECTS.md).
pub const effects = @import("effects/effects.zig");

/// The fighting kit (roadmap Phase 24, docs/FIGHTING.md): motion inputs, frame
/// data from `*.moves.json`, the integer two-fighter match, training mode.
pub const fighting = @import("fighting/fighting.zig");
/// The crowd (docs/SCALE.md): units as SoA rows outside the
/// ECS, a flow field, a spatial hash and the deterministic job system that
/// ticks them on worker threads.
pub const crowd = @import("crowd/crowd.zig");
/// Deterministic 2D/XZ grid A* pathfinder built from static colliders and tilemaps.
pub const nav = @import("nav/grid_nav.zig");
/// 3D navigation: walkable ground found from the level, paths, links and agents (docs/NAVIGATION.md).
pub const navmesh = @import("nav/navmesh.zig");
/// Real-time XPBD cloth simulation for any garment with zero-interpenetration body & self collision.
pub const cloth = @import("cloth/cloth.zig");
/// The ripples on water one sees into, and who wades in it (docs/RENDERING.md → "Wading").
pub const water = @import("water/water.zig");
/// Scenes that play on a time line, talk and quests (docs/STORY.md).
pub const story = @import("story/story.zig");

// ─── Scripting ───────────────────────────────────────────────────────────────

/// Lua 5.4 behaviour: one sandboxed `ScriptRuntime` per World, every binding
/// generated from the Component Registry. The Lua API: docs/SCRIPTING.md.
pub const scripting = @import("scripting/scripting.zig");

// ─── Audio ───────────────────────────────────────────────────────────────────

/// Sound: miniaudio's high-level engine behind `AudioEngine`, driven by
/// the `AudioSource` / `AudioListener` components. The reference: docs/AUDIO.md.
pub const audio = @import("audio/audio.zig");

/// Sounds and music made for the game (docs/AUDIO.md → "Making sounds and
/// music"): the sfxr-style generator, the composer, their recipes. Pure.
pub const sound_design = @import("sound_design/sound_design.zig");

// ─── Serialization ───────────────────────────────────────────────────────────

/// The ops contract: the vocabulary every capability adapter (UI, CLI, MCP) shares.
pub const ops_api = @import("ops/api.zig");

/// The agent host: the contract, CLI discovery, the Claude Code stream parser
/// and adapter (`agent.ClaudeHost`).
pub const agent = @import("agent/agent.zig");
/// The agent-host contract: how the editor talks to an external coding-agent CLI.
pub const agent_api = agent.api;

/// Typed scene JSON generated from the registry: world ⇄ JSON ⇄ file.
pub const serialization = @import("scene/serialization.zig");

/// Prefabs: an instance entry in a scene expands into the prefab's
/// entities on load and collapses back to its overrides on save.
pub const prefab = @import("scene/prefab.zig");

/// Locals in the file, worlds in the frame (docs/RENDERING.md → "Hierarchy"):
/// the one pass that composes every entity's `Transform` with its ancestors',
/// and the stateless single-entity door every consumer shares.
pub const world_matrices = @import("scene/world_matrices.zig");

/// JSON Schema (draft 2020-12) for components and scene files, from the registry.
pub const schema = @import("schema/schema.zig");

// ─── Project ─────────────────────────────────────────────────────────────────

/// The plain-file project format: manifest, templates, validation, agent files.
pub const project = struct {
    pub const project_mod = @import("project/project.zig");
    pub const manifest_mod = @import("project/manifest.zig");
    pub const validate_mod = @import("project/validate.zig");
    /// `check` over the screens, the theme and the strings table (docs/UI.md).
    pub const ui_validate = @import("project/ui_validate.zig");
    pub const templates = @import("project/templates.zig");
    pub const agent_files = @import("project/agent_files.zig");
    /// Polling file watcher (hot reload of scenes; assets through `onAssetChanged`).
    pub const watcher_mod = @import("project/watcher.zig");
    /// The project's fonts, held for the process so a HUD overlay can find them.
    pub const fonts = @import("project/fonts.zig");
    /// The display fonts zigame ships; a project names one and gets a copy.
    pub const bundled_fonts = @import("project/bundled_fonts.zig");

    pub const Project = project_mod.Project;
    pub const CreateOptions = project_mod.CreateOptions;
    pub const Watcher = watcher_mod.Watcher;
    pub const Manifest = manifest_mod.Manifest;
    pub const validateProject = validate_mod.validateProject;
    pub const freeDiagnostics = validate_mod.freeDiagnostics;
};
pub const Project = project.Project;

// ─── Ops, CLI parsing, images ────────────────────────────────────────────────

/// The ops layer: the contract, the `std.log` ring buffer the `logs` op reads,
/// and the mailbox that lets worker threads call ops on the owner thread.
pub const ops = struct {
    pub const api = ops_api;
    pub const session = @import("ops/ops.zig");
    pub const log_buffer = @import("ops/log_buffer.zig");
    pub const mailbox = @import("ops/mailbox.zig");
    pub const Session = session.Session;
    pub const Renderer = session.Renderer;
    pub const Mailbox = mailbox.Mailbox;
};

/// The testing and debugging harness (docs/TESTING.md): the state digest, the
/// event trace, injected input, `.replay` files, the frame-time split, the
/// guards and the `tests/*.lua` runner. Core tier, so `zig build test` covers it.
pub const harness = @import("harness/harness.zig");

/// Checkpoint history: the git plumbing behind the checkpoint
/// strip, rollback with its confirmation plan, named versions, forks and compare.
/// The reference: docs/HISTORY.md.
pub const history = @import("history/history.zig");

/// `zigame` command-line parsing (pure; the runner lives in the engine module).
pub const cli_args = @import("cli/args.zig");

/// **The web game** (docs/WEB.md): one project playing in a browser tab,
/// driven a frame at a time by the page. `src/web/host.zig` is the
/// `wasm32-wasi` module root that exports it; the logic lives here.
pub const web = @import("web/web.zig");

/// How a host turns held keys into what scripts read (`zigame.input`): the key
/// names and the derived axes, pure so the mapping is testable without SDL
/// (the SDL adapter and the standalone runner live in the engine module).
pub const input_map = @import("runtime/input_map.zig");

/// **Saved games** (docs/PROJECT_FORMAT.md -> "Saves"): the file format, where
/// a slot lives, and the `Persist` marker the writer looks for. Core tier: a
/// save is JSON over the registry, exactly like a scene.
pub const save = struct {
    pub const format = @import("save/save.zig");
    pub const paths = @import("save/paths.zig");
    /// The player's progress beside the saves: levels completed with their
    /// bests, and the options they chose (docs/PROJECT_FORMAT.md -> "Levels
    /// and progression").
    pub const progress = @import("save/progress.zig");
};

/// **Screens and widgets** (docs/UI.md): the theme, the strings table, the
/// bindings, the layout pass, the focus walk, the stack of shown screens and
/// the layout lint over them. Core tier and pure — a screen's geometry is
/// arithmetic, and only the painting needs a device.
pub const ui = @import("ui/mod.zig");

/// **Shared behaviours** (docs/PROJECT_FORMAT.md ->
/// "Packages"): `packages/<name>/` of Lua behaviours and prefabs pulled by git
/// URL and pinned by content hash, and the ones this engine carries.
pub const packages = @import("packages/packages.zig");

/// **Networking** (docs/NETWORKING.md): transports (a
/// simulated network, UDP), channels, sessions, lockstep and rollback — the
/// core tier, driven by a clock the caller advances.
pub const net = @import("net/net.zig");

/// Dependency-free image codecs (PNG and JPEG textures, PNG screenshots, Radiance HDR skies).
pub const image = struct {
    pub const png = @import("image/png.zig");
    /// Grey at its own depth: a `Terrain`'s 16-bit height map.
    pub const png_gray = @import("image/png_gray.zig");
    pub const jpeg = @import("image/jpeg.zig");
    /// A picture written as a JPEG: the frames of a recording's video, and the
    /// sheets of smoke and fire inside the engine.
    pub const jpeg_encode = @import("image/jpeg_encode.zig");
    /// Either of the two, by its bytes: what every texture goes through.
    pub const picture = @import("image/picture.zig");
    /// Whether two pictures show the same thing, whichever GPU drew them.
    pub const compare = @import("image/compare.zig");
    /// Radiance `.hdr` (RGBE): the panorama an `Environment` HDRI sky reads.
    pub const hdr = @import("image/hdr.zig");
    /// A picture resampled to the pixels it is shown at (thumbnails).
    pub const resample = @import("image/resample.zig");
};

/// The video file the engine writes itself: a recording as an AVI.
pub const video = struct {
    pub const avi = @import("video/avi.zig");
};

/// The scene's sky, image-based lighting, sun presets and fog, minus the GPU
/// (docs/RENDERING.md -> "Environment").
pub const environment = @import("environment/environment.zig");

/// Debug draw: the colliders,
/// triggers, probes, frustum, ranges, paths and contacts built as overlay
/// lines, minus the GPU.
pub const debug_draw = @import("debug_draw/debug_draw.zig");

/// A project's `src/` compiled into a library the registry and the fixed step
/// take like built-ins (docs/PROJECT_FORMAT.md -> "Native code").
pub const native = @import("native/native.zig");

/// Asset import without GPU deps: glTF 2.0 / GLB → primitives, asset path
/// conventions, and the fixture builders (the GPU cache lives in the engine module).
pub const assets = struct {
    pub const gltf = @import("assets/gltf.zig");
    /// Draco, meshopt, KTX2 and WebP undone at import (docs/ASSETS.md → "Compressed models").
    pub const compressed = @import("assets/compressed/compressed.zig");
    pub const asset_path = @import("assets/asset_path.zig");
    pub const fixtures = @import("assets/fixtures.zig");
    /// The stylized-rendering fixtures (docs/RENDERING.md -> "Toon shading").
    pub const toon_fixtures = @import("assets/toon_fixtures.zig");
    /// Bringing an outside file into `assets/` (docs/ASSETS.md): kind, content
    /// validation, dedupe by content hash, the name that does not overwrite.
    pub const import = @import("assets/import.zig");
    /// `assets/<file>.import.json` — the per-file import settings sidecar.
    pub const import_settings = @import("assets/import_settings.zig");
    /// Which scenes, materials and scripts name a file (the where-used count).
    pub const usage = @import("assets/usage.zig");
    /// `credits.json` + `CREDITS.md`: where an asset came from, on what terms.
    pub const credits = @import("assets/credits.zig");
    /// A kit's ZIP archive read from memory, every name and size checked.
    pub const zip_reader = @import("assets/zip_reader.zig");
    /// Many files, a folder or a ZIP into `assets/` in one call.
    pub const import_kit = @import("assets/import_kit.zig");
    /// `assets/materials/*.json` — a `Material` component in a file.
    pub const material_file = @import("assets/material_file.zig");
    /// The `Tilemap.map` text format (no C deps; the GPU-side cache lives in
    /// the engine module, `assets/cache.zig`'s `AssetCache.tilemap`).
    pub const tilemap = @import("assets/tilemap.zig");
    /// A glTF model's measured box, where the editor's hit tests can read it.
    pub const model_bounds = @import("assets/model_bounds.zig");
    /// Every CPU step of loading an asset (read, decode, mip chain, parse) —
    /// what the renderer's cache runs inline or on the loader thread.
    pub const decode = @import("assets/decode.zig");
    /// The background loader: one worker thread running decode jobs.
    pub const loader = @import("assets/loader.zig");
    /// An `Environment` sky's CPU half (the HDRI decode, the IBL build) and
    /// its background build on a worker of its own.
    pub const sky_build = @import("assets/sky_build.zig");
    /// A mesh's triangles and vertices in the order the GPU draws fastest.
    pub const mesh_order = @import("assets/mesh_order.zig");
    /// A mesh with fewer triangles, and how far each level strays.
    pub const mesh_simplify = @import("assets/mesh_simplify.zig");
    /// A loaded mesh's detail levels.
    pub const mesh_levels = @import("assets/mesh_levels.zig");
    /// What was made of the project's files, kept between runs.
    pub const cooked = @import("assets/cooked.zig");
    /// A picture's mip levels in one file, each readable alone.
    pub const level_file = @import("assets/level_file.zig");
    /// A material's pictures as blocks the GPU samples directly.
    pub const texture_cook = @import("assets/texture_cook.zig");
    pub const block_encode = @import("image/block_encode.zig");
    /// A loaded model arranged that way, everything its vertices carry with it.
    pub const mesh_prepare = @import("assets/mesh_prepare.zig");
    /// A texture's mip chain, built on the CPU.
    pub const mip_chain = @import("assets/mip_chain.zig");
    /// One of a picture's small levels, for whoever asks what is in it.
    pub const small_picture = @import("assets/small_picture.zig");
    /// Streaming a big tile map: the chunks a camera sees, the ones to keep.
    pub const tilemap_chunks = @import("assets/tilemap_chunks.zig");
    /// A skinned model's clips baked to vertex animation (docs/SCALE.md ->
    /// "Vertex animation"): what a crowd of a million draws.
    pub const vat = @import("assets/vat.zig");
};

// ─── Tests ───────────────────────────────────────────────────────────────────

test {
    _ = @import("creature/check.zig");
    const std = @import("std");
    std.testing.refAllDecls(@This());
    // `refAllDecls` is not recursive: a file reached only through one of the
    // namespace structs above (`ops.session`, `project.project_mod`, ...) is never
    // analysed, so its `test { _ = @import("x_tests.zig"); }` block silently
    // contributes nothing (found 2026-09-03: the whole ops-layer suite was
    // missing from every run). Reference every member of those namespaces too.
    inline for (.{ ecs, project, ops, image, assets, harness, history, save, ui, net }) |namespace| {
        inline for (@typeInfo(namespace).@"struct".decl_names) |name| {
            _ = @field(namespace, name);
        }
    }
    // Hierarchy math and the reparent/duplicate plans.
    // Only the editor calls it today, and the editor is not
    // in this tier, so name it here or its tests never run.
    _ = @import("scene/hierarchy.zig");
    _ = @import("scene/world_matrices.zig");
    // A name that changed (docs/PROJECT_FORMAT.md -> "When a name changes").
    _ = @import("ecs/old_name.zig");
    _ = @import("scene/old_names.zig");
    // A file whose format changed (docs/PROJECT_FORMAT.md -> "Every file's number").
    _ = @import("project/formats.zig");
    _ = @import("project/old_ways.zig");
    _ = @import("project/behaviour.zig");
    _ = @import("util/json_rewrite.zig");
    // The procedural worlds (Phase 27, docs/PROCGEN.md): the graph, the field,
    // the edit log, the chunk mesher and world, the registry and the gate —
    // CPU-only, so the fast tier runs them; the ops over them come through
    // `ops.zig`'s own test block.
    _ = @import("procgen/planet.zig");
    // Lanes: a lane's folder, branch, record and register,
    // on scratch repositories.
    _ = @import("lanes/lane.zig");
    _ = @import("lanes/forward.zig");
    _ = @import("lanes/picture_ring.zig");
    _ = @import("lanes/picture_pace.zig");
    _ = @import("lanes/hooks.zig");
    _ = @import("lanes/codex_lanes.zig");
    _ = @import("mcp/lane_route.zig");
    // The Tracy seam: off in every test binary, and its test says so.
    _ = @import("util/trace.zig");
    // The deterministic job system (docs/SCALE.md): the crowd ticks on it, and
    // its own tests run on real threads.
    _ = @import("util/jobs.zig");
    _ = @import("util/row_ranges.zig");
    // The headless run's real-time pacing: pure, on a fake clock, and only
    // `zigame run` (not in this tier) calls it.
    _ = @import("runtime/frame_pacer.zig");
    _ = @import("runtime/frame_clock.zig");
    // The window frame's steps, on a session timed by a virtual clock.
    _ = @import("runtime/frame_steps.zig");
    _ = @import("scene/smooth_motion.zig");
    // Opt-in crash reports (docs/PRIVACY.md): pure std, and only the binary's
    // panic handler (`src/main.zig`, not in this tier) calls it.
    _ = @import("util/crash_report.zig");
    _ = @import("util/fatal_signal.zig");
    // The startup timeline `zigame run` prints: pure, and only the window host
    // (not in this tier) marks it.
    _ = @import("runtime/startup.zig");
    // The updater window's words and pixels (docs/PACKAGING.md -> "The
    // updater window"): pure, and only the window (not in this tier) shows them.
    _ = @import("updater/model.zig");
    _ = @import("updater/raster.zig");
    // The swapchain format rule: pure, and only the window hosts (not in this
    // tier) call it — docs/RENDERING.md -> "The swapchain".
    _ = @import("gpu/surface_format.zig");
    // The reference FXAA 3.11 the renderer's pass is held to: pure std, and
    // only a GPU test (not in this tier) compares a frame with it.
    _ = @import("gpu/fxaa_reference.zig");
    // TAA's camera jitter: pure maths over the camera interface.
    _ = @import("gpu/taa_jitter.zig");
    // The render scale that holds a frame rate: numbers only.
    _ = @import("gpu/scale_hold.zig");
    _ = @import("gpu/quality_hold.zig");
    // Frustum culling's boxes and planes: pure, and only the world renderer
    // (not in this tier) calls it — docs/RENDERING.md -> "Culling".
    _ = @import("gpu/culling.zig");
    // The sprites' draw order: pure, and only the world renderer calls it.
    _ = @import("gpu/sprite_order.zig");
    _ = @import("gpu/sprite_basis.zig");
    // The inverted hull's position-smoothed normals (pure).
    _ = @import("gpu/outline_normals.zig");
    // Where each particle emitter goes among the sorted translucent meshes:
    // pure — docs/RENDERING.md -> "Transparency".
    _ = @import("gpu/transparency.zig");
    // Which effects stand behind one of those: pure as well.
    _ = @import("gpu/effects_behind.zig");
    // The CPU occlusion buffer behind occlusion culling: pure.
    _ = @import("gpu/occlusion.zig");
    // Which meshes the game camera fades because they stand between it and
    // its FollowCamera's target, and the easing: pure, and only the world
    // renderer (not in this tier) calls it — docs/RENDERING.md -> "Fading
    // what is in the way".
    _ = @import("gpu/occluder_fade.zig");
    // Which detail level each mesh shows: pure, and only the world renderer
    // calls it — docs/ASSETS.md -> "Detail levels".
    _ = @import("gpu/detail_choice.zig");
    // The trees rays are traced through, and a mesh packed for them: pure, and
    // only the traced scene (not in this tier) uses them.
    _ = @import("gpu/trace_bvh.zig");
    _ = @import("gpu/trace_mesh.zig");
    // How much of its glow a thing throws on others: pure, and `zigame check` asks it too.
    _ = @import("gpu/glow_groups.zig");
    _ = @import("gpu/glow_share.zig");
    // How many lamps have a shadow at once: pure, and `zigame check` asks it too.
    _ = @import("gpu/lamp_count.zig");
    _ = @import("gpu/painted_glows.zig");
    // A kept texture, level by level: pure, and only the texture cook reads it.
    _ = @import("assets/level_file.zig");
    _ = @import("assets/scatter_levels.zig");
    // Which levels of which textures are held: pure, for the texture stream.
    // The heights a normal map adds up to, and what the levels of one for close
    // up leave out: pure, and only a load asks for them.
    _ = @import("image/relief.zig");
    _ = @import("assets/detail_map.zig");
    _ = @import("assets/uv_density.zig");
    _ = @import("assets/texture_plan.zig");
    _ = @import("assets/texture_need.zig");
    // The MCP stub implements the SAME `api.Ops.VTable` as the Session, and it
    // is otherwise only compiled by `test:all` — so a new op used to land here
    // green and break the slow target hours later (2026-09-05, `spawn_now`).
    // It imports nothing outside this tier, so it is compiled here instead and
    // the fast target catches the omission on the spot.
    _ = @import("mcp/stub_ops.zig");
    // `write_publish_workflow` through the tool: reached otherwise only
    // through `mcp/tools.zig`'s body, which a filter never scans.
    _ = @import("mcp/publish_workflow_tool_tests.zig");
    // The asset tools (a kit, a download, a credit) through `tools.call`.
    _ = @import("mcp/asset_tools_tests.zig");
    // Lanes through the agent's door and the terminal's.
    _ = @import("mcp/lane_tools_tests.zig");
    // merge_lane through the agent's door and the terminal's (docs/HISTORY.md → "Merging").
    _ = @import("mcp/merge_lane_tool_tests.zig");
    // Lean answers (round 16): the seven largest answers held to a budget.
    _ = @import("mcp/lean_answers_tests.zig");
    // The person's edits told on the agent's next answer, through `tools.call`.
    _ = @import("mcp/edit_trail_note_tests.zig");
    // The MCP server serves its connections side by side, each with a
    // deadline: an approval card or a stalled client never freezes another
    // call. No C, so
    // it runs in the fast target as well as through `server.zig` in `test:all`.
    _ = @import("mcp/server_concurrency_tests.zig");
    // A launch binds the port the project's `.mcp.json` names and leaves the
    // committed files alone (docs/PROJECT_FORMAT.md -> "The MCP port").
    _ = @import("mcp/project_port.zig");
    // A project's debug-draw layers, kept in its own `.zigame/`:
    // the file the editor reads at open and writes on change.
    _ = @import("project/debug_draw_file.zig");
    // One engine version, and every reader of it held to it.
    _ = @import("version_tests.zig");
    // What each release promised, and that this engine still has it.
    _ = @import("surface/surface.zig");
    // **Files this binary reached only through a function body.** Their tests
    // ran unfiltered — some named test's body happened to touch them — but
    // `-Dtest-filter=<their name>` analyses no such body, so the filter found
    // nothing and a green "87 passed" meant "nothing compiled" (2026-09-24:
    // physics, the two settings models, the entity remap, the six mesh
    // generators and the editor's layout lint). Naming each file here makes
    // its `test {}` block eager, so a filter finds its tests like any other.
    // docs/TESTING.md → "A test file a filter cannot find".
    _ = @import("physics/physics.zig");
    _ = @import("project/audio_settings.zig");
    _ = @import("project/physics_settings.zig");
    // The frame budget (`project.json` -> `perf`), read by the perf monitor.
    _ = @import("project/perf_settings.zig");
    // Where a refused `project.json` is wrong (`zigame check`, every open error).
    _ = @import("project/manifest.zig");
    _ = @import("scene/entity_remap.zig");
    // The scene tree's filter grammar (`@tag`, `%layer`, …), shared with the
    // `select` op's `filter`.
    _ = @import("scene/entity_filter.zig");
    _ = @import("scene/prefab.zig");
    _ = @import("scene/footprint.zig");
    // Several scenes in one World: reached from the Session's bodies.
    _ = @import("scene/scene_set.zig");
    _ = @import("project/scene_files.zig");
    _ = @import("scene/mesh/cone.zig");
    _ = @import("scene/mesh/cube.zig");
    _ = @import("scene/mesh/primitive.zig");
    _ = @import("scene/mesh/cylinder.zig");
    _ = @import("scene/mesh/plane.zig");
    _ = @import("scene/mesh/sphere.zig");
    _ = @import("scene/mesh/torus.zig");
    _ = @import("editor/ui_lint.zig");
    // The chat's transcript draws only what is in view: the walk, pure.
    _ = @import("editor/transcript_window.zig");
    // …and the inspect drawer's property panel draws only the cards in view.
    _ = @import("editor/panel_cards.zig");
    // The editor's frame by phase and pane, in its five-second log line.
    _ = @import("editor/frame_phases.zig");
    _ = @import("environment/environment.zig");
    _ = @import("project/environment_check.zig");
    _ = @import("project/glow_check.zig");
    _ = @import("project/weather_check.zig");
    // `check` for Lod and the other scene-feature render components.
    _ = @import("project/render_check.zig");
    // `check` for a model's skins against the joint cap one draw can pose.
    _ = @import("project/skin_check.zig");
    // `check` for the clips, trees and bones an `AnimationLayers` names.
    _ = @import("project/layer_check.zig");
    // `check` for an animation state machine: its file, states, conditions, clips and layers.
    _ = @import("project/states_check.zig");
    _ = @import("project/limb_check.zig");
    _ = @import("project/nav_check.zig");
    // `check` for the time lines and conversations a scene names.
    _ = @import("project/story_check.zig");
    // …and for the input actions its switches and films wait for.
    _ = @import("project/action_check.zig");
    // `check` for effect files and the `Effect`s that play them.
    _ = @import("project/effects_check.zig");
    _ = @import("util/nearest_name.zig");
    // Where a text too long for its place is cut.
    _ = @import("util/letters.zig");
    // `check` for fights: movesets, fighters, stages, the clips a model lacks
    // (reached otherwise only through validate.zig's body, so its tests never ran).
    _ = @import("project/fight_check.zig");
    // Phase 22's fixtures: the humanoid, the face-shadow map, the warm LUT;
    // the .cube reader; the custom material contract `check` holds a shader to.
    _ = @import("assets/toon_fixtures.zig");
    _ = @import("assets/cube_lut.zig");
    // What an FBX or an OBJ becomes on import (docs/ASSETS.md -> "FBX and OBJ"): the .glb
    // writer, its pictures and the hook. The C reader itself is the full tier's.
    _ = @import("assets/glb_writer.zig");
    _ = @import("assets/fbx_textures.zig");
    _ = @import("assets/model_convert.zig");
    _ = @import("project/packed_check.zig");
    // `check` for the physics bodies and the borrowed clips beside skinned models.
    _ = @import("project/body_check.zig");
    _ = @import("project/clip_check.zig");
    _ = @import("project/texture_check.zig");
    _ = @import("image/picture_head.zig");
    _ = @import("project/carried_files.zig");
    _ = @import("project/packed_files.zig");
    _ = @import("project/private_files.zig");
    _ = @import("project/history_keys_check.zig");
    _ = @import("project/download_check.zig");
    _ = @import("assets/gltf_lights.zig");
    _ = @import("assets/converted_import.zig");
    _ = @import("project/shader_check.zig");
    // The module such a shader is compiled in: text, and only the renderer (not in this tier) compiles it.
    _ = @import("gpu/custom_module.zig");
    _ = @import("gpu/software_surface.zig");
    _ = @import("gpu/shader_steps.zig");
    _ = @import("gpu/sun_asks.zig");
    _ = @import("gpu/wgsl.zig");
    // The engine's own shaders: a line one graphics driver is known to lose.
    _ = @import("gpu/shader_write_scan_tests.zig");
    // And one that is wrong before a camera without perspective.
    _ = @import("gpu/eye_scan_tests.zig");
    _ = @import("gpu/shader_loop_scan_tests.zig");
    _ = @import("gpu/shader_files.zig");
    _ = @import("ops/environment_ops.zig");
    // The art styles as data (docs/RENDERING.md -> "Art styles"): the
    // catalogue, the rules for what takes a surface and a line, the swatch.
    _ = @import("project/art_styles.zig");
    // The web page's touch controls, read from `web.touch` and the input map.
    _ = @import("project/touch_layout.zig");
    _ = @import("debug_draw/debug_draw.zig");
    // The fuzz harness over every parser of a stranger's file (docs/TESTING.md
    // -> "Fuzzing"): corpus mode runs here on every `zig build test`.
    _ = @import("fuzz/fuzz.zig");
    // Bounds checks on file-supplied lengths that hold at a 32-bit `usize`.
    _ = @import("util/span.zig");
    // The memory a physics world that can go back is made in.
    _ = @import("util/state_block.zig");
    // A folder for one run, and what a stopped program left of one.
    _ = @import("util/scratch_dir.zig");
    // A program by name from PATH only, never from a project folder.
    _ = @import("util/program_path.zig");
    _ = @import("util/system_proxy.zig");
    _ = @import("util/disk_room.zig");
    _ = @import("util/child_run.zig");
    _ = @import("util/secret_words.zig");
    _ = @import("util/ctrl_c.zig");
    _ = @import("util/held_file.zig");
    _ = @import("util/shell_word.zig");
    _ = @import("util/exit_code.zig");
    // A Mac's Finder starts a program with room for 256 open files.
    _ = @import("util/open_file_limit.zig");
    // A list or a setting that two zigames write at the same moment.
    _ = @import("util/whole_file.zig");
    // An HTTP body that stops in the middle is an error, not the program's end.
    _ = @import("util/http_fetch.zig");
    // A child of the shared blocking Io inherits the process's environment.
    _ = @import("util/blocking_io_tests.zig");
    // A test's git reads none of the person's own settings.
    _ = @import("util/git_process_tests.zig");
    // A test repository made once per test binary, laid down again with no git.
    _ = @import("util/repo_template_tests.zig");
    // A copy that cannot be written fails with why; std's copyFile panicked.
    _ = @import("util/copy_file_tests.zig");
    // A walk through folders that stops early closes the ones it was in.
    _ = @import("util/folder_walk.zig");
    // A file that can't be made beside the one it replaces closes the folder.
    _ = @import("util/staged_file.zig");
    // A lock that two zigames make at the same moment is there for both.
    _ = @import("util/shared_file.zig");
    _ = @import("util/patient_lock.zig");
    // A test that makes allocations fail counts the same ones on every run.
    _ = @import("util/steady_memory_tests.zig");
    // libc's environ is detached before SDL can shrink the array std counted.
    _ = @import("util/libc_environ.zig");
    // The JSON depth every reader of a stranger's JSON checks before re-encoding it.
    _ = @import("util/json_depth.zig");
    // Native code: reached otherwise only through the Session's bodies.
    _ = @import("native/native.zig");
    // Packages and project tools: named so a filter finds their tests.
    _ = @import("packages/packages.zig");
    _ = @import("ops/package_ops.zig");
    _ = @import("ops/project_tool_ops.zig");
    _ = @import("mcp/project_tools_tool_tests.zig");
    _ = @import("cli/package_commands.zig");
    // The agent's Lua (D24 as amended): the tool and the command line, in
    // the fast tier (the op's own tests come through `ops/ops.zig`).
    _ = @import("mcp/run_lua_tool_tests.zig");
    // The crowd tools (Phase 25) through the agent's handler, same reason.
    _ = @import("mcp/crowd_tool_tests.zig");
    _ = @import("mcp/copies_tools_tests.zig");
    _ = @import("cli/lua_command.zig");
    _ = @import("cli/features_command.zig");
    _ = @import("cli/planet_command.zig");
    _ = @import("cli/copies_command.zig");
    // The command line's trust question.
    _ = @import("cli/trust_prompt.zig");
    _ = @import("cli/trust_open.zig");
    // The first-open trust card's reading of a project, and the per-user list
    // of trusted folders (docs/PRIVACY.md -> "Trusting a project").
    _ = @import("project/trust.zig");
    _ = @import("editor/trusted_projects.zig");
    // What the person always allows, per user and project (docs/PRIVACY.md -> "What you always allow").
    _ = @import("project/permissions.zig");
    // An upgrade tried on a copy: the comparison, the chain, the files.
    _ = @import("project/upgrade.zig");
    _ = @import("project/features.zig");
    _ = @import("project/facts.zig");
    _ = @import("project/offers.zig");
    _ = @import("project/features_page.zig");
    _ = @import("knowhow/knowhow.zig");
    _ = @import("ops/how_to_ops.zig");
    _ = @import("ops/permission_ops.zig");
    _ = @import("cli/permissions_command.zig");
    // The accounts' door in a terminal, and its words. Named so a filter finds them.
    _ = @import("cli/agent_accounts_command.zig");
    _ = @import("cli/agent_setup_words.zig");
    _ = @import("cli/behaviour_commands.zig");
    _ = @import("cli/saves_commands.zig");
    // Lanes' command-line door: kept copies (`lanes keep`, rm past the
    // limit). Named so a filter finds it.
    _ = @import("cli/lanes_commands.zig");
    // The art pipeline (Phase 23): Blender found, installed, driven; the
    // ops over it and the command line's door. Named so a filter finds them.
    _ = @import("blender/blender.zig");
    _ = @import("util/free_memory.zig");
    _ = @import("ops/blender_ops.zig");
    _ = @import("ops/art_ops.zig");
    _ = @import("cli/blender_command.zig");
    // What the editor writes into projects stays out of a browser build.
    _ = @import("web/download_tests.zig");
    // And a page has every WebGPU function that the engine calls.
    _ = @import("web/bridge_tests.zig");
    // `ask_person`: the agent's questions on the question card — the op and
    // the tool through the agent's handler.
    // Named so a filter finds them.
    _ = @import("ops/question_ops.zig");
    _ = @import("mcp/ask_person_tool_tests.zig");
    // A game's network request in the agent's run asks the person
    // (`allow_game_network`, docs/NETWORKING.md). Named so a filter finds them.
    _ = @import("mcp/allow_game_network_tool_tests.zig");
    // Files whose `test {}` block was reached only through a declaration no
    // test block names, so a filter found none of their tests, and CI's
    // shards are lists of filters (`tools/graph plan` refuses to split the
    // tier while one is left).
    _ = @import("animation/mirrored.zig");
    _ = @import("components/player_slot.zig");
    // A player's own controls and options, and what the game does for them.
    _ = @import("ops/prompt_ops.zig");
    _ = @import("project/access_check.zig");
    _ = @import("project/input_check.zig");
    _ = @import("project/subtitle_check.zig");
    _ = @import("project/subtitles.zig");
    _ = @import("runtime/action_context.zig");
    _ = @import("runtime/action_extras.zig");
    _ = @import("runtime/action_memory.zig");
    _ = @import("runtime/action_shape.zig");
    _ = @import("runtime/color_vision.zig");
    _ = @import("runtime/color_pairs.zig");
    _ = @import("runtime/control_rows.zig");
    _ = @import("runtime/gyro.zig");
    _ = @import("runtime/one_hand.zig");
    _ = @import("runtime/pad_light.zig");
    _ = @import("runtime/pad_settings.zig");
    _ = @import("runtime/rumble_patterns.zig");
    _ = @import("runtime/subtitles.zig");
    _ = @import("runtime/trigger_feel.zig");
    _ = @import("runtime/voice.zig");
    _ = @import("ui/subtitle_box.zig");
    _ = @import("ecs/entity_ref.zig");
    _ = @import("ecs/sparse_index.zig");
    _ = @import("editor/list_find.zig");
    _ = @import("net/client_actions.zig");
    _ = @import("net/host_actions.zig");
    _ = @import("net/shelf.zig");
    _ = @import("net/client_cues.zig");
    _ = @import("net/client_roster.zig");
    _ = @import("net/cues.zig");
    _ = @import("net/description.zig");
    _ = @import("net/done_once.zig");
    _ = @import("net/host_cues.zig");
    _ = @import("net/host_roster.zig");
    _ = @import("net/judge.zig");
    _ = @import("net/pose_shapes.zig");
    _ = @import("net/rooms.zig");
    _ = @import("net/roster.zig");
    _ = @import("net/shot_log.zig");
    _ = @import("net/sight.zig");
    _ = @import("net/sight_turns.zig");
    _ = @import("net/told_view.zig");
    _ = @import("project/cue_check.zig");
    _ = @import("project/net_check.zig");
    _ = @import("project/net_script_check.zig");
    _ = @import("project/lua_words.zig");
    _ = @import("ops/action_handlers.zig");
    _ = @import("ops/action_ops.zig");
    _ = @import("ops/action_undo.zig");
    _ = @import("cues/cue_file.zig");
    _ = @import("ops/cue_ops.zig");
    _ = @import("ops/fair_hits.zig");
    _ = @import("editor/recent.zig");
    _ = @import("gpu/hud.zig");
    _ = @import("history/git.zig");
    _ = @import("history/instance_merge.zig");
    _ = @import("history/left_out.zig");
    _ = @import("history/written_over.zig");
    _ = @import("history/cut_off.zig");
    _ = @import("history/beginning.zig");
    _ = @import("history/picture_files.zig");
    _ = @import("image/jpeg_encode.zig");
    _ = @import("video/avi.zig");
    _ = @import("components/water.zig");
    _ = @import("scripting/water_bindings_tests.zig");
    _ = @import("math/exact_inverse.zig");
    _ = @import("math/matrix_parts.zig");
    _ = @import("math/steady.zig");
    _ = @import("mcp/jsonrpc.zig");
    _ = @import("mcp/lane_session_tools.zig");
    _ = @import("mcp/play_look_tool.zig");
    _ = @import("mcp/screen_tools_tests.zig");
    _ = @import("mcp/server.zig");
    _ = @import("mcp/tools.zig");
    _ = @import("components/draggable.zig");
    _ = @import("components/window.zig");
    _ = @import("components/motion.zig");
    _ = @import("components/model_view.zig");
    _ = @import("assets/posed_bounds.zig");
    _ = @import("ops/agent_model_ops.zig");
    _ = @import("ops/carry_ops.zig");
    _ = @import("ops/film_ops.zig");
    _ = @import("ops/gpu_times.zig");
    _ = @import("ops/ground_chunks.zig");
    _ = @import("ops/budget_readings.zig");
    _ = @import("ops/open_scenes.zig");
    _ = @import("ops/play_look_report.zig");
    _ = @import("ops/held_ground_ops.zig");
    _ = @import("ops/hillside_tests.zig");
    _ = @import("ops/solid_growth_ops.zig");
    _ = @import("ops/voxel_ground_ops.zig");
    _ = @import("physics/counted_heap_tests.zig");
    _ = @import("physics/ground_question.zig");
    _ = @import("procgen/chunk_join.zig");
    _ = @import("procgen/chunk_thin.zig");
    _ = @import("procgen/edit_squares.zig");
    _ = @import("ops/stage_spawn.zig");
    _ = @import("ops/hands_ops.zig");
    _ = @import("ops/keyboard_ops.zig");
    _ = @import("ops/ask_ops.zig");
    _ = @import("ops/typing_ops.zig");
    _ = @import("ops/ui_ops.zig");
    _ = @import("ops/value_ops.zig");
    _ = @import("ops/window_ops.zig");
    _ = @import("ops/motion_ops.zig");
    _ = @import("ops/language_ops.zig");
    _ = @import("ops/screen_check.zig");
    _ = @import("ops/named_hands.zig");
    _ = @import("project/named_looks.zig");
    _ = @import("harness/screen_tests.zig");
    _ = @import("cli/screen_check_text.zig");
    _ = @import("ops/quest_ops.zig");
    _ = @import("ops/talk_ops.zig");
    _ = @import("procgen/noise.zig");
    _ = @import("procgen/terrain.zig");
    _ = @import("project/doc_examples_tests.zig");
    _ = @import("procgen/terrain_window.zig");
    _ = @import("procgen/window_ground.zig");
    _ = @import("project/pose_check.zig");
    _ = @import("project/shape_check.zig");
    _ = @import("project/cloth_check.zig");
    _ = @import("project/procgen_check.zig");
    _ = @import("project/ragdoll_check.zig");
    _ = @import("project/screen_files.zig");
    _ = @import("project/ui_validate_drags.zig");
    _ = @import("project/ui_validate_rich.zig");
    _ = @import("project/ui_validate_menus.zig");
    _ = @import("project/ui_validate_models.zig");
    _ = @import("project/ui_validate_motions.zig");
    _ = @import("project/ui_validate_languages.zig");
    _ = @import("project/ui_validate_lists.zig");
    _ = @import("project/ui_validate_tips.zig");
    _ = @import("project/ui_validate_windows.zig");
    _ = @import("project/ui_validate_values.zig");
    _ = @import("project/story_files.zig");
    _ = @import("project/story_players.zig");
    _ = @import("fur/longest.zig");
    _ = @import("fur/undercoat.zig");
    _ = @import("fur/edit_journal.zig");
    _ = @import("fur/pack.zig");
    _ = @import("fur/paint_tests.zig");
    _ = @import("fur/rewind_tests.zig");
    _ = @import("scene/mesh/mesh.zig");
    _ = @import("scripting/ui_bindings.zig");
    _ = @import("scripting/quest_bindings.zig");
    _ = @import("scripting/shape_bindings.zig");
    _ = @import("scripting/story_bindings.zig");
    _ = @import("scripting/talk_bindings.zig");
    _ = @import("terrain/height_map.zig");
    _ = @import("terrain/height_files.zig");
    _ = @import("terrain/height_tiles.zig");
    _ = @import("terrain/landscape.zig");
    _ = @import("terrain/opening.zig");
    _ = @import("terrain/ground_rules.zig");
    _ = @import("terrain/scatter.zig");
    _ = @import("effects/six_way.zig");
    _ = @import("cli/effect_args.zig");
    _ = @import("ops/effect_ops.zig");
    _ = @import("ops/effect_file_ops.zig");
    _ = @import("scripting/effects_lua.zig");
    _ = nav;
    _ = navmesh;
    _ = cloth;
    _ = water;
    _ = story;
}
