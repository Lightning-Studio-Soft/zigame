//! The ops implementation: `Session` owns the open project, the
//! component registry, the live `World` and the play state, and implements every
//! capability of `api.Ops` over them. The editor UI, the `zigame` CLI and the MCP
//! server are adapters over `Session.ops()` (owner thread) or
//! `Session.threadSafeOps()` (any thread, through the mailbox pumped each frame).
//!
//! Play mode snapshots the world to scene JSON in memory; Stop restores it; Pause
//! freezes ticking; `step(n)` ticks n frames of 1/60 s while paused. Screenshots
//! go through an injected `Renderer` (the GPU lives outside the core layer), so a
//! Session without one answers `error.NotSupported`.
//!
//! Every failure maps to an `api.Error` and leaves the detail in the log
//! (`@import("../util/log.zig").scoped(.ops)`), which the `logs` op and the log drawer show.
const std = @import("std");
const api = @import("api.zig");
const log_buffer = @import("log_buffer.zig");
const mailbox_mod = @import("mailbox.zig");
const play_changes_mod = @import("play_changes.zig");
const edit_trail_mod = @import("edit_trail.zig");
const edit_trail_ops = @import("edit_trail_ops.zig");
const time_controls = @import("time_controls.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const png = @import("../image/png.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const ComponentMeta = @import("../ecs/component_meta.zig").ComponentMeta;
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const scene_set_mod = @import("../scene/scene_set.zig");
const scene_ops = @import("scene_ops.zig");
const scene_guard = @import("scene_guard.zig");
const publish_ops = @import("publish_ops.zig");
const native_ops = @import("native_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const height_terrain_ops = @import("height_terrain_ops.zig");
const environment_atmosphere = @import("../environment/atmosphere.zig");
const capture_ops = @import("capture_ops.zig");
const path_trace_background = @import("path_trace_background.zig");
const path_trace_ops = @import("path_trace_ops.zig");
const fighting_ops = @import("fighting_ops.zig");
const vat_ops = @import("vat_ops.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const trust_ops = @import("trust_ops.zig");
const native_mod = @import("../native/native.zig");
const package_ops = @import("package_ops.zig");
const project_tool_ops = @import("project_tool_ops.zig");
const permission_ops = @import("permission_ops.zig");
const how_to_ops = @import("how_to_ops.zig");
const knowhow = @import("../knowhow/knowhow.zig");
const run_lua_ops = @import("run_lua_ops.zig");
const blender_ops = @import("blender_ops.zig");
const blender_background = @import("blender_background.zig");
const lane_background = @import("lane_background.zig");
const history_background = @import("history_background.zig");
const checkpoint_pictures = @import("checkpoint_pictures.zig");
const replay_watch = @import("replay_watch.zig");
const tests_background = @import("tests_background.zig");
const merge_background = @import("merge_background.zig");
const replay_background = @import("replay_background.zig");
const asset_ops = @import("asset_ops.zig");
const tripo_ops = @import("tripo_ops.zig");
const engine_update_ops = @import("engine_update_ops.zig");
const engine_versions_ops = @import("engine_versions_ops.zig");
const upgrade_ops = @import("upgrade_ops.zig");
const behaviour_ops = @import("behaviour_ops.zig");
const sample_save_ops = @import("sample_save_ops.zig");
/// Lanes: copies of the project and their workers.
pub const lane_ops = @import("lane_ops.zig");
pub const merge_lane_ops = @import("merge_lane_ops.zig");
const tripo_background = @import("tripo_background.zig");
const sound_design_ops = @import("sound_design_ops.zig");
const action_ops = @import("action_ops.zig");
const cue_ops = @import("cue_ops.zig");
const aim_ops = @import("aim_ops.zig");
const place_ops = @import("place_ops.zig");
const copies_ops = @import("copies_ops.zig");
const remove_file_ops = @import("remove_file_ops.zig");
const entity_batch_ops = @import("entity_batch_ops.zig");
const spawner_ops = @import("spawner_ops.zig");
const texture_ops = @import("texture_ops.zig");
const timeline_ops = @import("timeline_ops.zig");
const timeline_strip_ops = @import("timeline_strip_ops.zig");
const open_scenes = @import("open_scenes.zig");
const effect_file_ops = @import("effect_file_ops.zig");
const sound_recipe = @import("../sound_design/recipe.zig");
const credits_mod = @import("../assets/credits.zig");
const art_ops = @import("art_ops.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const player_ops = @import("player_ops.zig");
const pad_ops = @import("pad_ops.zig");
const settings_page_ops = @import("settings_page_ops.zig");
const device_ops = @import("device_ops.zig");
const lost_pad_ops = @import("lost_pad_ops.zig");
const access_check = @import("../project/access_check.zig");
const read_aloud_ops = @import("read_aloud_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const subtitle_file_ops = @import("subtitle_file_ops.zig");
const color_ops = @import("color_ops.zig");
const art_style_ops = @import("art_style_ops.zig");
const eval_ops = @import("eval_ops.zig");
const script_ops = @import("script_ops.zig");
const tick_ops = @import("tick_ops.zig");
const run_tests_ops = @import("run_tests_ops.zig");
const harness_ops = @import("harness_ops.zig");
const save_ops = @import("save_ops.zig");
const settings_ops = @import("settings_ops.zig");
const bundled_font_ops = @import("bundled_font_ops.zig");
const screen_check = @import("screen_check.zig");
const screen_ops = @import("screen_ops.zig");
const ui_ops = @import("ui_ops.zig");
const question_ops = @import("question_ops.zig");
const carry_ops = @import("carry_ops.zig");
const window_ops = @import("window_ops.zig");
const motion_ops = @import("motion_ops.zig");
const language_ops = @import("language_ops.zig");
const input_ops = @import("input_ops.zig");
const typing_ops = @import("typing_ops.zig");
const audio_ops = @import("audio_ops.zig");
const physics_ops = @import("physics_ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const entity_ops = @import("entity_ops.zig");
const transform_ops = @import("transform_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const play_ops = @import("play_ops.zig");
const play_look_ops = @import("play_look_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const history_ops = @import("history_ops.zig");
/// `art/`, the Blender sources' folder.
const art_ops_art_prefix = @import("../blender/art.zig").prefix;
const packages_mod = @import("../packages/packages.zig");
const project_mod = @import("../project/project.zig");
const newer_file = @import("../project/newer_file.zig");
const validate_mod = @import("../project/validate.zig");
const watcher_mod = @import("../project/watcher.zig");
const project_fonts = @import("../project/fonts.zig");
const editor_settings = @import("../project/editor_settings.zig");
const tag_colors = @import("../project/tag_colors.zig");
const entity_filter = @import("../scene/entity_filter.zig");
const scripting = @import("../scripting/scripting.zig");
const physics = @import("../physics/physics.zig");
const audio_mod = @import("../audio/audio.zig");
const animation = @import("../animation/animation.zig");
const reactions_mod = @import("../components/reactions.zig");
const variables_mod = @import("../components/variables.zig");
const particles = @import("../particles/particles.zig");
const fighting = @import("../fighting/fighting.zig");
const crowd_mod = @import("../crowd/crowd.zig");
const crowd_ops = @import("crowd_ops.zig");
const cloth_mod = @import("../cloth/cloth.zig");
const water_mod = @import("../water/water.zig");
const navmesh_mod = @import("../nav/navmesh.zig");
const cloth_ops = @import("cloth_ops.zig");
const effect_ops = @import("effect_ops.zig");
const animation_states_ops = @import("animation_states_ops.zig");
const animation_graph_ops = @import("animation_graph_ops.zig");
const limb_ik_ops = @import("limb_ik_ops.zig");
const nav_ops = @import("nav_ops.zig");
const nav_report_ops = @import("nav_report_ops.zig");
const story_ops = @import("story_ops.zig");
const film_ops = @import("film_ops.zig");
const body_ops = @import("body_ops.zig");
const ragdoll_ops = @import("ragdoll_ops.zig");
const pose_ops = @import("pose_ops.zig");
const shape_ops = @import("shape_ops.zig");
const clip_ops = @import("clip_ops.zig");
const schema_mod = @import("../schema/schema.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const footprint = @import("../scene/footprint.zig");
const gltf = @import("../assets/gltf.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const prefab_mod = @import("../scene/prefab.zig");
const import_mod = @import("../assets/import.zig");
const import_settings = @import("../assets/import_settings.zig");
const asset_usage = @import("../assets/usage.zig");
const asset_path_mod = @import("../assets/asset_path.zig");
const material_file_mod = @import("../assets/material_file.zig");
// The one thing `math/vec.zig` does not re-export and the world<->local round
// trip needs: an affine matrix inverse (same call `hierarchy.reparentPlan` makes).
const zm = @import("zmath");
const history_mod = @import("../history/history.zig");
const harness = @import("../harness/harness.zig");
const digest_mod = harness.digest;
const events_mod = harness.events;
const inject_mod = harness.input;
const input_frame_mod = @import("../net/input_frame.zig");
const bench_mod = harness.bench;
const guards_mod = harness.guards;
const golden_mod = harness.golden;
const test_runner = harness.test_runner;
const perf_mod = harness.perf;
const effects_mod = @import("../effects/effects.zig");
const perf_ops = @import("perf_ops.zig");
const frame_report_ops = @import("frame_report_ops.zig");
const memory_report_ops = @import("memory_report_ops.zig");
const frame_history_ops = @import("frame_history_ops.zig");
const net_ops = @import("net_ops.zig");
const agent_model_ops = @import("agent_model_ops.zig");
const net_live = @import("../net/live.zig");
const bench_ops = @import("bench_ops.zig");
const signing = @import("../package/signing.zig");
const input_map = @import("../runtime/input_map.zig");
const action_memory_mod = @import("../runtime/action_memory.zig");
const action_map_mod = @import("../runtime/action_map.zig");
const haptics_mod = @import("../runtime/haptics.zig");
const voice_mod = @import("../runtime/voice.zig");
const local_players = @import("../runtime/local_players.zig");
const controller_ops = @import("controller_ops.zig");
const ui = @import("../ui/mod.zig");
const ui_validate = @import("../project/ui_validate.zig");
const behaviour = @import("../project/behaviour.zig");
const save_mod = @import("../save/save.zig");
const save_paths = @import("../save/paths.zig");
const manifest_engine_version = @import("../project/manifest.zig").engine_version;
const audio_buses = @import("../audio/buses.zig");

pub const Project = project_mod.Project;
pub const Mailbox = mailbox_mod.Mailbox;
pub const Watcher = watcher_mod.Watcher;
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

/// Screenshot backend: renders the session's world to RGBA8 pixels
/// (`width * height * 4` bytes allocated with `allocator`). The editor supplies
/// one over its live device, the CLI one over a headless device; unit tests
/// have none.
pub const Renderer = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        render: *const fn (ctx: *anyopaque, allocator: Allocator, world: *const World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8,
        /// Optional session-aware route: screenshots include shown UI worlds.
        renderSession: ?*const fn (ctx: *anyopaque, allocator: Allocator, session: *Session, camera: api.CameraChoice, width: u32, height: u32) anyerror![]u8 = null,
        /// Whether a picture of `world` would wait just now, for a shader that is still being made: for whoever can take
        /// it a little later. Null for backends that never wait.
        isMaking: ?*const fn (ctx: *anyopaque, world: *const World) bool = null,
        /// Drop the cached import of a project-relative asset path so the next
        /// render reloads it (hot reload); null for backends without a cache.
        invalidateAsset: ?*const fn (ctx: *anyopaque, path: []const u8) void = null,
        /// A model file is being made: until `invalidateAsset` names it, what
        /// draws it draws a plain box of this size (`AssetCache.expect`). Null
        /// for backends without a cache.
        expectAsset: ?*const fn (ctx: *anyopaque, path: []const u8, box: gltf.Bounds) void = null,
        /// Render a session from an explicit pose — a saved camera view
        /// (`ScreenshotRequest.bookmark`). Null: the backend cannot, and a
        /// bookmark screenshot answers `NotSupported`.
        renderPose: ?*const fn (ctx: *anyopaque, allocator: Allocator, session: *Session, pose: api.CameraPose, width: u32, height: u32) anyerror![]u8 = null,
        /// Draw one frame of the session from its game camera, as a player's
        /// window would (the world and its screens), into an offscreen target
        /// of this size, and WAIT for the GPU to finish it — no readback. What
        /// `bench` with `render_width` times (docs/TESTING.md → "Targets").
        /// Answers the renderer's counts; the caller times it. Null: the
        /// backend cannot, and such a bench answers `NotSupported`.
        renderFrame: ?*const fn (ctx: *anyopaque, session: *Session, width: u32, height: u32) anyerror!perf_mod.RenderStats = null,
        /// Run a box of smoke or fire and draw it frame by frame, for a sheet
        /// (`bake_effect`, docs/EFFECTS.md → "Baking a sheet"). Null: baking is
        /// for a terminal.
        bakeFlow: ?*const fn (ctx: *anyopaque, allocator: Allocator, flow: *const effects_mod.flow.Flow, how: *const effects_mod.bake.How) anyerror!effects_mod.bake.Sheet = null,

        /// What the last frame of `session` (`renderFrame`, or the host's own)
        /// was made of, for the frame report: its lights, its models by mesh
        /// and material, its textures (docs/TESTING.md → "Why is it slow?").
        /// Everything is `arena`'s. Null: the backend cannot say.
        describeFrame: ?*const fn (ctx: *anyopaque, arena: Allocator, session: *Session, width: u32, height: u32) anyerror!harness.frame_report.Picture = null,

        /// What the renderer keeps on the graphics card, by file and by use
        /// (docs/TESTING.md → "What holds the memory?"). Everything is
        /// `arena`'s. Null: the backend cannot say.
        describeMemory: ?*const fn (ctx: *anyopaque, arena: Allocator, session: *Session, width: u32, height: u32) anyerror![]const harness.memory_report.Held = null,

        /// Go on for about `nanoseconds` with the path-traced picture a render was
        /// asked to start (`Session.render_path_part`): true once its last render can
        /// show it. Null: the backend makes such a picture in one render only.
        followPaths: ?*const fn (ctx: *anyopaque, nanoseconds: u64) anyerror!bool = null,
        /// Nanoseconds pictures have waited so far for the driver to compile
        /// shaders: no time of the game's (`harness/test_runner.zig`). Null: the
        /// backend cannot say.
        compileNs: ?*const fn (ctx: *anyopaque) u64 = null,
    };

    pub fn render(self: Renderer, allocator: Allocator, world: *const World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        return self.vtable.render(self.ctx, allocator, world, camera, width, height, time);
    }

    /// Render a session's world and its screen stack when supported by the host.
    pub fn renderSession(self: Renderer, allocator: Allocator, session: *Session, camera: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        if (self.vtable.renderSession) |draw| return draw(self.ctx, allocator, session, camera, width, height);
        return self.render(allocator, &session.world, camera, width, height, session.sceneClock());
    }

    pub fn invalidateAsset(self: Renderer, path: []const u8) void {
        if (self.vtable.invalidateAsset) |invalidate| invalidate(self.ctx, path);
    }

    pub fn expectAsset(self: Renderer, path: []const u8, box: gltf.Bounds) void {
        if (self.vtable.expectAsset) |expect| expect(self.ctx, path, box);
    }

    /// Render `session` from `pose`, or `error.NotSupported` when this backend
    /// has no door for an explicit camera.
    pub fn renderPose(self: Renderer, allocator: Allocator, session: *Session, pose: api.CameraPose, width: u32, height: u32) anyerror![]u8 {
        const draw = self.vtable.renderPose orelse return error.NotSupported;
        return draw(self.ctx, allocator, session, pose, width, height);
    }

    /// One offscreen frame of `session`, waited for (`VTable.renderFrame`),
    /// or `error.NotSupported`.
    pub fn renderFrame(self: Renderer, session: *Session, width: u32, height: u32) anyerror!perf_mod.RenderStats {
        const draw = self.vtable.renderFrame orelse return error.NotSupported;
        return draw(self.ctx, session, width, height);
    }

    /// What the last frame of `session` was made of (`VTable.describeFrame`),
    /// or an empty picture where the backend cannot say.
    pub fn describeFrame(self: Renderer, arena: Allocator, session: *Session, width: u32, height: u32) anyerror!harness.frame_report.Picture {
        const describe = self.vtable.describeFrame orelse return .{};
        return describe(self.ctx, arena, session, width, height);
    }

    /// What it keeps on the graphics card (`VTable.describeMemory`), or
    /// nothing where the backend cannot say.
    pub fn describeMemory(self: Renderer, arena: Allocator, session: *Session, width: u32, height: u32) anyerror![]const harness.memory_report.Held {
        const describe = self.vtable.describeMemory orelse return &.{};
        return describe(self.ctx, arena, session, width, height);
    }

    /// Go on with a path-traced picture (`VTable.followPaths`), or `error.NotSupported`.
    pub fn followPaths(self: Renderer, nanoseconds: u64) anyerror!bool {
        const follow = self.vtable.followPaths orelse return error.NotSupported;
        return follow(self.ctx, nanoseconds);
    }
};

/// How dark the picture is and in which colour (`Session.sceneFade`).
pub const SceneLoaderFade = components.scene_loader_mod.Fade;

/// **The session's half of a scene transition**: fades the full-screen curtain
/// smoothly toward `target` over `seconds`, one frame's `dt` at a time.
pub const SceneFade = struct {
    level: f32 = 0,
    target: f32 = 0,
    seconds: f32 = 0,
    rate: f32 = 0,
    color: [4]f32 = .{ 0, 0, 0, 1 },

    pub fn start(seconds: f32, color: [4]f32) SceneFade {
        return .{
            .level = 1,
            .target = 0,
            .seconds = seconds,
            .rate = if (seconds > 0) 1.0 / seconds else 0,
            .color = color,
        };
    }

    /// Fade smoothly from current `level` toward `target` over `seconds` (instant when `seconds <= 0`).
    pub fn fadeTo(self: *SceneFade, target: f32, seconds: f32, color: ?[4]f32) void {
        const clamped = std.math.clamp(target, 0, 1);
        if (color) |rgba| self.color = rgba;
        self.target = clamped;
        if (seconds <= 0) {
            self.level = clamped;
            self.seconds = 0;
            self.rate = 0;
        } else {
            self.seconds = seconds;
            self.rate = @abs(clamped - self.level) / seconds;
        }
    }

    /// One stepped frame.
    pub fn step(self: *SceneFade, dt: f32) void {
        if (self.level == self.target) return;
        if (self.seconds <= 0) {
            self.level = self.target;
            return;
        }
        const speed = if (self.rate > 0) self.rate else 1.0 / self.seconds;
        const delta = dt * speed;
        if (self.level < self.target) {
            self.level = @min(self.target, self.level + delta);
        } else {
            self.level = @max(self.target, self.level - delta);
        }
    }

    pub fn current(self: *const SceneFade) SceneLoaderFade {
        return .{ .alpha = self.level, .color = self.color };
    }
};

/// The pose a saved camera view renders from: the same position, direction
/// and up the editor's fly camera takes from it (`camera_sheet.applyTo`).
pub fn poseOf(bookmark: editor_settings.Bookmark) api.CameraPose {
    return .{
        .position = bookmark.position,
        .forward = bookmark.forward(),
        .up = bookmark.up(),
        .orthographic = bookmark.projection == .orthographic,
        .ortho_size = bookmark.ortho_size,
    };
}

/// What last moved `Session.log_mark`, where the error count starts.
pub const LogMarkCause = enum { opened, play, reload };

pub const Session = struct {
    /// The session's allocator, and the one **everything the simulation
    /// touches** is built with: the ECS world, the Lua runtime (whose tables
    /// come out of chunks it keeps, `scripting/block_pool.zig`; their own count
    /// is `timings.script_blocks`), the physics world and the audio engine. It
    /// is `counting.allocator()`, which is what makes `timings.allocations` a
    /// real number (docs/TESTING.md → "What is counted").
    allocator: Allocator,
    /// Counts the allocations made through `allocator`; `tickSystems` folds the
    /// per-frame delta into `timings`. It lives in the Session because
    /// `allocator` points at it and a Session never moves.
    counting: bench_mod.CountingAllocator,
    /// The host's allocator, unwrapped. Two users, both deliberate: the file
    /// watcher, whose thread allocates while the owner thread is mid-tick (a
    /// plain `u64` counter cannot be shared, and a count that depended on
    /// another thread's timing would not be the deterministic number CI
    /// gates), and freeing the Session itself.
    host_allocator: Allocator,
    /// For git (`checkpoint`) and the mailbox's blocking primitives.
    io: std.Io,
    project: Project,
    /// Whether a font file replaced on disk changes the face the window draws
    /// with: this session's project is the window's (`OpenOptions.fonts`).
    fonts_held: project_fonts.Held = .replace,
    registry: ComponentRegistry,
    world: World,
    play_state: api.PlayState = .stopped,
    /// Scene JSON captured at Play; Stop restores it.
    snapshot: ?[]u8 = null,
    /// What the running game's variables started with (`play_ops.noteStartVariables`).
    start_variables: ?play_ops.StartVariables = null,
    /// And its quests (`play_ops.noteStartOfLevel`).
    start_quests: ?play_ops.StartQuests = null,
    /// Simulated seconds since Play (shader time; screenshots use it too).
    elapsed: f32 = 0,
    /// How far the scene's clock is before that: on a client of a state-sync match,
    /// whose clock is the host's (`net/scene_clock.zig`).
    clock_ahead: f32 = 0,
    /// **Plays begun since the session opened** (`play_ops.beginRun`). The
    /// editor tells a new run from the last by it, even when a Stop and a
    /// Play land in one frame (an agent's restart), so what the last run
    /// left up — the script view its error opened, "Paused on frame N" —
    /// goes with it.
    runs: u32 = 0,
    renderer: ?Renderer = null,
    /// **The animation state graph's painter** (docs/EDITOR.md → "The state
    /// graph"): draws a machine's graph for the `animation_graph` op. The
    /// editor and `zigame animation graph` install one over a GPU; none
    /// answers `NotSupported`.
    graph_painter: ?animation_graph_ops.Painter = null,
    /// The last events animation state machines told, for the graph: runtime
    /// state, never the world's, a save's or a digest's.
    animation_events: animation_graph_ops.EventLog = .{},
    /// Project-relative path of the scene the world came from (the default
    /// `saveScene` target for the CLI), or null before any load.
    scene_path: ?[]u8 = null,
    /// What this session read from and wrote to the scene files, and the one
    /// that did not load: no save replaces a file nobody read (`scene_guard.zig`).
    scene_files: scene_guard.Files = .{},
    /// **The prefab texts the live world's instances were expanded from**, and
    /// the prefabs parsed from them. Every scene load
    /// replaces it, a save diffs each instance against it, and a change under
    /// `prefabs/` on disk reaches the instances through `onPrefabChanged`.
    prefabs: prefab_mod.Library = undefined,
    /// Prefab files re-read from disk and applied to their instances so far.
    prefab_reloads: u32 = 0,
    mailbox: Mailbox,
    /// Polls `scenes/`, `assets/`, `scripts/` on a thread (hot reload); null when
    /// it could not start (logged), in which case edits on disk are not seen.
    watcher: ?*Watcher = null,
    /// **The procedural worlds** (docs/PROCGEN.md): one chunk world per
    /// `Planet` / `TerrainVolume`, streamed every `pump`, mirrored into the
    /// physics world, read by the renderer and the debug draw.
    procgen: procgen_ops.State = undefined,
    /// Scenes reloaded from disk so far (the status strip and tests read it).
    reloads: u32 = 0,
    /// Reloads that failed (the file was left as it was on disk, the world kept).
    reload_failures: u32 = 0,
    /// **Where the error count starts**:
    /// each Play and each scene reload moves it, so the status strip's "N
    /// errors", the list it opens and the errors the agent is shown are this
    /// run's; the log drawer keeps every line.
    /// A reload marks the log before it loads, so the new scene's own
    /// errors count.
    log_mark: log_buffer.Mark = .{},
    /// What last moved `log_mark`: the drawer's list says "since Play" or
    /// "since the scene reloaded".
    log_mark_cause: LogMarkCause = .opened,
    /// **Hot reload of the project's own files** — `project.json`,
    /// `strings.json`, `ui/*.json` (`hot_reload_ops.zig`): the settings held
    /// for Stop, and how many changes were applied and refused.
    hot_reload: hot_reload_ops.State = .{},
    /// The game's flow: the level being played, the player's progress and
    /// options (`gameflow_ops.zig`, docs/PROJECT_FORMAT.md -> "Levels and
    /// progression").
    gameflow: gameflow_ops.State = .{},
    /// The players' own controls and options, and the input map each plays
    /// with (`player_ops.zig`, docs/CONTROLS.md).
    players: player_ops.State = .{},
    /// What the players' controllers are being told (`pad_ops.zig`).
    pads: pad_ops.State = .{},
    /// What a settings page is in the middle of, and what each player has in
    /// their hands (`settings_page_ops.zig`, `device_ops.zig`).
    settings_page: settings_page_ops.State = .{},
    devices: device_ops.State = .{},
    /// What the person has selected, newest set replacing the last. The editor
    /// mirrors it into its own selection and `get_selection` reads it back;
    /// destroyed entities are pruned on read, never on destroy.
    selection: std.ArrayList(Entity) = .empty,
    /// The one an inspector focuses; always one of `selection` or null.
    selection_primary: ?Entity = null,
    /// Bumped by every `select`, whoever called it — how the editor tells an
    /// agent's selection it has not shown yet from its own it already wrote
    /// (`PreviewPane.syncSelection`, both directions, every play state).
    selection_revision: u64 = 0,
    /// **Which debug-draw layers are on**:
    /// what the editor's preview draws over the picture, and
    /// what a `screenshot` naming none of its own draws. View state, not the
    /// game's: `set_debug_draw` writes no file and makes no checkpoint, and
    /// Stop and a scene load leave it alone. The editor keeps the person's
    /// choice in its own `editor.json` and puts it back here on open.
    debug_draw: api.DebugDraw = .{},
    /// The runtime manifest `write_publish_workflow` builds from; null is the
    /// one this engine pins (`package/runtimes.zig`). Tests set it, since the
    /// engine's own pin is empty until a release is cut.
    runtime_manifest_override: ?[]const u8 = null,
    /// What the render IN PROGRESS draws over the picture. `screenshot` sets
    /// it for its one call and clears it, so `probe_pixels`, a golden and
    /// `bench` — which render the same way — never measure debug lines.
    render_debug_draw: api.DebugDraw = .{},
    /// What the render IN PROGRESS is: a picture of this moment that stands
    /// alone (a screenshot, `probe_pixels`, a golden), the next picture of a film,
    /// which goes on from the one before it, or a photo, which is drawn with every
    /// pixel whatever the project's render scale (docs/RENDERING.md → "Render
    /// scale").
    picture: enum { moment, film, photo, player } = .moment,
    /// With `picture` a film's: **which film it is** (`capture_ops.Run`), a number no
    /// other one has.
    film: u64 = 0,
    /// The player's own camera request and two most recent photos.
    photos: @import("photo_ops.zig").State = .{},
    /// **The view of what the picture costs that the editor's preview shows**
    /// (docs/RENDERING.md → "Views of what a picture costs"). For as long as
    /// somebody looks: no file has it, and closing the performance panel ends
    /// it.
    debug_view: api.DebugView = .none,
    /// The same for the render IN PROGRESS, and where its numbers go:
    /// `screenshot` sets both for its one call and clears them.
    render_view: api.DebugView = .none,
    render_view_seen: ?*api.DebugViewSeen = null,
    /// For the render IN PROGRESS, of an op that sets it for its one call and clears it: a window that is still getting
    /// its bounced light ready doesn't stand still for it. The picture then `takes` the light that the window shows, and
    /// `lacks` says that this is less than the scene asks for (docs/RENDERING.md → "Coming in behind the frames").
    window_light: struct { takes: bool = false, lacks: bool = false } = .{},
    /// How the render IN PROGRESS follows light's paths, for the one
    /// `screenshot` that asked (`ops/path_trace_ops.zig`).
    render_path_traced: ?api.PathTraced = null,
    /// Which part of that picture it makes.
    render_path_part: path_trace_ops.Part = .whole,
    /// **What a person tuned while the scene was playing**:
    /// the drawer and the gizmo record
    /// into it while `play_state != .stopped`, a fresh Play empties it, a load
    /// of another scene forgets it, and `list_play_changes` /
    /// `keep_play_changes` / `discard_play_changes` settle it. Fixed size, no
    /// allocation.
    play_changes: play_changes_mod.PlayEditLog = .{},
    /// **The person's edit trail in this copy** (docs/HISTORY.md → "The edit
    /// trail"): every edit the person made — the editor's edit paths and the
    /// files the watcher saw change while the agent was not acting — that the
    /// agent is told about on its next call (`mcp/tools.call`) and reads
    /// whole with `edit_trail`. Kept in `.zigame/edit-trail.jsonl`.
    edit_trail: edit_trail_mod.EditTrail = .{},
    /// Bumped by everything that changes what `history` would answer: a
    /// checkpoint, an undo, a redo, a rollback, a version, a fork, a switch, a
    /// restore — this session's own (`noteHistoryChanged`) and, through the
    /// watcher's view of the git refs, another process's (`onFileChanged`).
    /// The editor's checkpoint strip polls `historyRevision` and
    /// re-lists when the number moves, so nothing has to push it (docs/HISTORY.md
    /// -> "How it is wired"). Wraps rather than saturating: only inequality
    /// is ever read.
    history_changed: u32 = 0,
    /// Where the project's repository is, found by the first history call and
    /// kept (`history.Location`: two strings, no handle). Every later call
    /// checks it is still there with two file accesses instead of a
    /// `git rev-parse` (docs/HISTORY.md).
    history_location: ?history_mod.Location = null,
    /// Whether git has a user identity for this project (looked up on the first
    /// git call). Without one, checkpoints and undo commit as the engine —
    /// exactly as the project's first commit does — instead of failing.
    git_identity: GitIdentity = .unknown,
    /// `remove_file` committed a file's copy since the last checkpoint. The next
    /// one is made even if nothing else changed (the file is back as it was), so
    /// that Undo has a step to take the copy back with.
    kept_since_checkpoint: bool = false,
    /// **The machine a publish runs on** (`publish_ops.Host`): where
    /// butler and its login are looked for, the launcher each target ships,
    /// whether the Windows launcher is stamped. The defaults are this machine;
    /// a test hands in a sandboxed PATH/HOME and a stand-in launcher.
    publish_host: publish_ops.Host = .{},
    /// **The machine the art pipeline runs on** (`blender_ops.Host`):
    /// where Blender and its user folders are looked for, how a download
    /// reaches blender.org, what is installed. The defaults are this machine;
    /// a test hands in a sandbox with a fake Blender on its PATH.
    blender_host: blender_ops.Host = .{},
    /// **How `fetch_asset` reaches the network** (`asset_ops.Host`): a null
    /// fetcher is `update.HttpFetcher` — and, in a test build, a refusal, so
    /// a test that forgets its fake never downloads anything.
    asset_host: asset_ops.Host = .{},
    /// **Tripo on the person's own account** (`tripo_ops.Host`): where the
    /// key is and what time it is; the network is `asset_host.fetcher`.
    tripo_host: tripo_ops.Host = .{},
    /// **The editor's version check** (`engine_update_ops.Host`): its
    /// `editor.json` state, handed over by the shell every frame, the
    /// network and the clock. Null state (`zigame mcp`) answers "unknown".
    engine_update_host: engine_update_ops.Host = .{},
    /// **The zigame versions side by side** (`engine_versions_ops.Host`):
    /// where they are kept and the download under way, if any.
    engine_versions_host: engine_versions_ops.Host = .{},
    /// **An upgrade tried on a copy** (`upgrade_ops.Host`): where the copies
    /// are kept, how each side plays, and the try under way, if any.
    upgrade_host: upgrade_ops.Host = .{},
    /// **Lanes** (`lane_ops.Host`): who runs their workers (the editor
    /// and `zigame mcp` hand one in; null runs none) and the clock.
    lanes: lane_ops.Host = .{},
    /// **Merges off the frame** (`merge_background.Jobs`): the agent's
    /// `merge_lane` and the person's merge sheet, one at a time.
    merges: merge_background.Jobs = .{},
    /// **Recordings another version plays, off the frame**
    /// (`replay_background.Jobs`): the agent's `replay` and the person's.
    replays: replay_background.Jobs = .{},
    /// **Path-traced pictures between the frames** (`path_trace_background.Jobs`).
    path_pictures: path_trace_background.Jobs = .{},
    /// The project's own play tests (`run_tests_ops.State`): the executable a
    /// long suite may start helpers from, and where a run started.
    play_tests: run_tests_ops.State = .{},
    /// Set only on the editor's copy of a lane's world (`Mirror`).
    mirror: ?Mirror = null,
    /// The pictures of the checkpoints (`checkpoint_pictures.State`): who waits
    /// for one, and what the last one showed.
    pictures: checkpoint_pictures.State = .{},
    /// Tripo's network steps as background jobs (`tripo_background.Jobs`):
    /// the editor's chat pane steps them once a frame and draws their card;
    /// closed on `deinit`, a send under way recorded first.
    tripo_jobs: tripo_background.Jobs = .{},
    /// **Blender's jobs, side by side and off the frame**
    /// (`blender_background.Jobs`): the agent's calls and the exports of the
    /// `.blend` files saved under `art/`. Closing ends them all.
    blender_jobs: blender_background.Jobs = .{},
    /// The history that is begun off the frame (`history_background.Jobs`).
    history_start: history_background.Jobs = .{},
    /// Why the last `publish` could not sign, in the signing tool's own words:
    /// what the `/publish` sheet shows beside `error.SigningFailed`.
    publish_failure: publish_ops.Failure = .{},
    /// The Lua runtime for this world (docs/SCRIPTING.md); null when the Lua
    /// state could not be created (logged), in which case Script components are
    /// inert. It runs only while playing/stepping and is reset by Stop and by
    /// every scene load.
    scripts: ?*scripting.ScriptRuntime = null,
    /// Script failures since the last Stop or scene load, oldest first, capped at
    /// `max_script_errors` (the oldest are dropped). `check` reports them; the
    /// editor's error cards read them through `scriptErrors`.
    script_errors: std.ArrayList(scripting.ScriptError) = .empty,
    /// The project's native code — `src/` built by the pinned Zig, registered
    /// after the built-ins and ticked after the behaviours (`native_ops.zig`); null for a project that has none.
    native: ?*native_mod.Native = null,
    /// **Whether the person trusted this project's own code on this machine**
    /// (docs/PRIVACY.md → "Trusting a project", `trust_ops.zig`). False only
    /// in an editor on a folder whose trust card is unanswered or was answered
    /// "Open without trusting": its native code is neither built nor loaded
    /// and its project tools are neither listed nor run. `OpenOptions.trusted`
    /// sets it; `trustProject` is the card's "Trust this project".
    trusted: bool = true,
    /// The console's two Lua environments in `scripts`' state, built on the
    /// first `eval` (docs/SCRIPTING.md → "The console", `eval_ops.zig`).
    console_envs: scripting.console.Envs = .{},
    /// **The project's own tools** (`tools/*.lua`): what the files
    /// registered, read into `scripts`' state and re-read when one changes
    /// (`project_tool_ops.zig`, docs/PROJECT_FORMAT.md → "Project tools").
    project_tools: scripting.project_tools.ProjectTools = .{},
    /// What the engine knows about itself, indexed at the first `how_to`
    /// (`how_to_ops.zig`).
    knowhow: ?*knowhow.Engine = null,
    /// **What this session's agent writes is read in the editor's chat**, where a
    /// link can open a place (`features.show_link`), so `how_to` gives one. Off
    /// everywhere else: a terminal has no such place.
    links_open: bool = false,
    /// **What `run_lua` changed in the scene since the last checkpoint** —
    /// the lines that checkpoint's message body carries, so the commit that
    /// holds a chunk's change names it (`run_lua_ops.Notes`, D24 as amended).
    lua_notes: run_lua_ops.Notes = .{},
    /// Moves whenever the behaviours the project offers may have changed — a
    /// package added, updated or removed, a script created or deleted under
    /// `scripts/` or `packages/` — so a list of them (the drawer's) re-reads.
    behaviours_revision: u32 = 0,
    /// The 3D simulation (docs/PHYSICS.md); null when Jolt could not start
    /// (logged), in which case `RigidBody` components are inert. Like the script
    /// runtime it only advances while playing or stepping, and Stop and every
    /// scene load reset it — bodies are rebuilt from the restored scene on the
    /// next tick.
    physics: ?*physics.PhysicsWorld = null,
    /// The physics kit (docs/PHYSICS.md -> "The physics kit"): destruction,
    /// ropes and impact audio, ticked beside the simulation and reset with
    /// it; null only before `open` has made it.
    kit: ?physics.kit.Kit = null,
    /// The crowds (docs/SCALE.md): every `Crowd` component's
    /// units as rows in a side table keyed by entity, ticked on the job
    /// system after the scripts. Made in any play state (the stopped preview
    /// draws the starting units), reset with the physics on Stop and every
    /// scene load, part of `stateDigest`. `crowds.threads` before the first
    /// tick is the pool's size (a test's seam).
    crowds: crowd_mod.Crowds,
    /// Real-time XPBD cloth garments: every `Cloth` component's particle mesh
    /// and constraints in a side table keyed by entity, reset with physics and
    /// folded into `stateDigest` when any cloth exists.
    cloths: cloth_mod.Cloths,
    /// The ripples on every water one sees into that the camera is near, for the eye
    /// only: reset with physics, in no digest and no save (docs/RENDERING.md → "Wading").
    waters: water_mod.Waters,
    /// The walkable ground of the level and the agents on it
    /// (docs/NAVIGATION.md), reset with physics; empty until a scene has a
    /// `NavAgent` or something asks about the ground.
    nav: navmesh_mod.system.Navigation,
    /// The same ground for whoever only asks about it (`nav_ops.ask`).
    nav_asking: nav_ops.Asking = .{},
    /// The time lines (docs/STORY.md): their files, and what of them is on
    /// this machine's screen and in its speakers. Nothing of it is state: the
    /// `Timeline` components are.
    stories: story_ops.Stories = undefined,
    /// Every effect that plays (docs/EFFECTS.md): the project's effect files,
    /// what the `Effect` components, the scripts and the reaction rows started
    /// of them, stepped with the world and reset with it. Presentation: no
    /// part of `stateDigest`, never saved, never sent.
    effects: effects_mod.System,
    /// Bumped by every `play_from_here` that played, whichever door called
    /// it: the editor's preview follows it to the game's camera
    /// (`PreviewPane.followPlayFromHere`), so the agent's call shows what
    /// Ctrl+F5 shows.
    play_from_here_count: u64 = 0,
    /// The animation system's own models (docs/RENDERING.md → "Animation" →
    /// "The simulation's models"): what the tick needs to know about a clip —
    /// a blend tree's cycle, root motion's travel, foot IK's joints — loaded
    /// through the same import sidecar the renderer applies. Kept across Stop
    /// (the files did not change); a changed asset is forgotten.
    animation_library: animation.Library = undefined,
    /// The fights' movesets (`*.moves.json`, docs/FIGHTING.md), loaded on first
    /// use and kept across Stop; a changed file is forgotten.
    fight_library: fighting.system.Library = undefined,
    /// Sound (docs/AUDIO.md); null when miniaudio could not start
    /// (logged), in which case `AudioSource` components are inert. Unlike
    /// scripts and physics it is updated on **every** tick, playing or not, so
    /// the editor can audition a clip without pressing Play — and, like them,
    /// Stop and every scene load silence it.
    ///
    /// Whether it owns a real device is the HOST's decision (`openWith`'s
    /// `audio_host`, `audio/host_mode.zig`), not this file's: a game window
    /// plays sound, a headless host does not, and nothing in a test or on CI
    /// ever opens sound hardware.
    audio: ?*audio_mod.AudioEngine = null,
    /// The mode the host asked for, after a test build's floor — what a
    /// mixer rebuilt with no previous one to copy starts in.
    audio_mode: audio_mod.Mode = .no_device,

    /// **The event bus the behaviour components emit into** (docs/ARCHITECTURE.md
    /// → the tick order): `Timer`, `Lifetime`, `Trigger` and `Collectible` put
    /// events on it, the reaction rows drain it, and everything drained is
    /// copied into the event trace and handed to the Lua bus, so `zigame.on`,
    /// `zigame events` and `t.events{}` all see the same frame's events. Stop
    /// and every scene load clear it.
    bus: components.EventBus,
    /// The scene changes rows, `SceneLoader`s and scripts asked for this
    /// frame, performed AFTER the tick in the order asked (a world cannot be
    /// changed while it is being walked).
    pending_scenes: [reactions_mod.max_scene_requests]reactions_mod.SceneRequest = @splat(.{}),
    pending_scene_count: u8 = 0,
    /// Deferred `zigame.save.read(slot)` requested mid-script, performed after
    /// `scripts.update` finishes so a load never tears down the world mid-callback.
    pending_save_load: [save_mod.max_slot_len + 1]u8 = @splat(0),
    pending_save_load_len: u8 = 0,
    /// Where this session's saves go instead of the project's own (borrowed):
    /// a replay and a check of the sample saves play the game, and what the
    /// game saves meanwhile is nobody's save.
    save_folder: ?[]const u8 = null,

    // ─── Several scenes (docs/PROJECT_FORMAT.md) ────────────────────

    /// **The scenes loaded into `world`**: the base first (`scene_path`
    /// names it), then the ones loaded additively. `ops/scene_ops.zig` is
    /// where they are loaded, unloaded and saved.
    scene_set: scene_set_mod.SceneSet = .{},
    /// The set and every membership as they were at Play; Stop puts them
    /// back, so a level a door loaded while playing is gone again.
    scene_set_snapshot: ?scene_set_mod.Snapshot = null,
    /// `scene_path` at Play: an unload of the base while playing promotes
    /// another scene, and Stop must name the old one again.
    snapshot_scene_path: ?[]u8 = null,
    /// **The fade back in** after a `SceneLoader`'s change, stepped by the
    /// frame's `dt` (never the clock) so a replay fades identically. The fade
    /// OUT lives on the loader; `sceneFade` is where the two meet.
    scene_fade: SceneFade = .{},

    // ─── Screens (docs/UI.md) ───────────────────────────────────────────

    /// **The screens that are up**, each its own world loaded from
    /// `ui/<name>.json`. The scene's `Screens` component says which exist and
    /// which come up on start; every scene load and every Stop put the stack
    /// back to exactly that.
    screens: ui.Stack,
    /// The project's UI theme (`project.json` -> `theme`), re-read by
    /// `set_theme`. Every widget's empty colour and -1 radius follows it.
    theme: ui.Theme = .{},
    /// The project's `strings.json`, or an empty table when it has none; the lines of the
    /// language in force go before it.
    strings: ui.Table,
    /// The languages the game speaks (`ops/language_ops.zig`).
    language: language_ops.State,
    /// What the screens show and keep: the lists' tables, the fonts they are
    /// measured with (`ops/ui_ops.zig`).
    screen_state: ui_ops.State,
    /// A `quit_game` reaction row ran. `zigame run` closes its window; the
    /// editor stops play. Nothing here decides what closing means.
    quit_requested: bool = false,
    /// The window the screens are laid out for. A host that draws them sets it
    /// once per frame; a headless session keeps the default, which is what
    /// `screen_layout` measures against when it is asked for no size.
    ui_width: u32 = 1280,
    ui_height: u32 = 720,
    /// Relative mouse lock requested by a game script (`zigame.input.set_cursor_locked`).
    cursor_locked: bool = false,
    /// Hardware cursor visibility requested by a game script (`zigame.input.set_cursor_visible`).
    cursor_visible: bool = true,
    /// Moves on every `save_game` and `delete_save`, so a shown slot picker
    /// knows its rows are stale (`ui/save_slots.zig`, docs/UI.md -> "Saved
    /// games"). Starts at 1: a picker that has never been filled is stale too.
    saves_revision: u32 = 1,
    /// The four `ui_` directions as held, so a held d-pad or stick moves the
    /// focus once and then repeats instead of once per frame.
    ui_repeat: ui.navigation.Repeat = .{},
    /// Where the pointer was on the last stepped frame, so only a MOVING
    /// pointer takes the focus (`ui.stack.Input.pointer_moved`).
    ui_last_pointer: ?[2]f32 = null,
    /// The scene the game host last started (`startGame`, or a load of a
    /// different scene): a load of THIS one is a restart, not a new start.
    started_scene: [reactions_mod.max_scene_path + 1]u8 = @splat(0),
    started_scene_len: usize = 0,
    /// The input-free screens (the HUD) up at the last scene load.
    overlays_at_load: screen_ops.Names = .{},
    /// The screens that were up at Play, which Stop puts back.
    screens_at_play: screen_ops.Names = .{},

    // ─── The harness (docs/TESTING.md) ──────────────────────────────────

    /// Simulation frames stepped since the last Stop or scene load. Every
    /// event carries it, `get_state` returns it, and a replay is indexed by it.
    frame: u64 = 0,
    /// The event ring the `events` op, `zigame events`, the trace file and
    /// `t.events()` all read.
    event_log: events_mod.EventLog,
    /// Input queued by `inject_input` / a replay, applied on the next stepped
    /// frame (never when it is injected — that is what makes it reproducible).
    /// **Player slot 1's**; `player_injected` holds the other slots'.
    injected: inject_mod.InjectedInput = .{},
    /// The other player slots' queued input, 2 … `inject_mod.max_players`
    /// (docs/NETWORKING.md → "Players"): each is applied to that slot's own
    /// snapshot through the same map, on the same frame, as slot 1's.
    player_injected: [inject_mod.max_players - 1]inject_mod.InjectedInput = @splat(.{}),
    /// **The project's input map** (`project.json` -> `input`,
    /// docs/PROJECT_FORMAT.md): named actions and what presses them. Applied
    /// to the script snapshot once per stepped frame, so everything downstream
    /// — Lua, a `Shooter`, the `PlayerController`, an injected action — reads
    /// actions and never keys. Re-read by `set_input_map` and by every scene
    /// load; a bad `project.json` leaves the previous map in place and logs.
    input_map: action_map_mod.ActionMap = .{},
    /// The rows a map of many actions lends each player's snapshot
    /// (`input_ops.InputRows`); empty for an ordinary game.
    input_rows: input_ops.InputRows = .{},
    /// The input is a recording's that has the actions themselves
    /// (`harness.Replay.Header.actions`): they are what its rows set, and the
    /// map, the hands and the menus' latch have no say.
    replayed_actions: bool = false,
    /// What each player slot's actions remember between two frames: a hold's
    /// time, a combo's step, the contexts that were on. Empty, and never
    /// looked at, for a map with none of them (`ActionMap.remembers`).
    action_memory: [inject_mod.max_players]action_memory_mod.Memory = @splat(.{}),
    /// The project's random seed (`project.json` `seed`): Lua's `math.random`
    /// and anything else that draws randomness start from it, so two runs of
    /// the same replay produce identical numbers.
    seed: u64 = default_seed,
    /// Per-system frame times, always accumulating so the editor's perf line
    /// and `bench` read the same numbers.
    timings: bench_mod.SystemTimings = .{},
    /// **The perf monitor** (docs/TESTING.md → "The perf monitor"): the
    /// last frames the editor's overlay draws, the budget line
    /// (`project.json` `perf.budget_ms`) and the warnings a sustained breach
    /// raised, each naming the system and the entity behind it. Reset with
    /// the harness; `get_perf` reads it.
    perf: perf_mod.Monitor = .{},
    /// What `timings`, the monitor and the scripts' own timing read the time
    /// from: null is the real clock; a test injects a virtual one
    /// (`setPerfClock`) so a frame costs exactly what it says.
    perf_clock: ?bench_mod.Clock = null,
    /// The same without what other programs had the processor for, while a
    /// bench measures (`workClock`).
    work_clock: ?bench_mod.Clock = null,
    /// **The GPU this host renders on**, for a bench baseline's header
    /// (docs/TESTING.md): the adapter's name and its
    /// driver as the host's device reports them (`setHostGpu`). Empty is "not
    /// said" — a headless host that opened no device.
    host_gpu: harness.machine.Text = .{},
    host_gpu_driver: harness.machine.Text = .{},
    /// **A test's deliberate slowdown** (`bench_ops.Slowdown`): one system
    /// busy-waits this long every stepped frame, so a test can watch a
    /// baseline compare fail. Null — always, outside a test and a `zigame
    /// bench` run under `ZIGAME_TEST_SLOWDOWN` — costs one branch a system.
    test_slowdown: ?bench_ops.Slowdown = null,
    /// Where `get_signing` / `set_signing` read and write the person's
    /// signing setup (`package/signing.zig`): null is the per-user
    /// config directory; a test points it at a temp file so it never touches
    /// the real one. Borrowed: must outlive the session.
    signing_config: ?[]const u8 = null,
    /// Where the person's "Always allow" answers are read and forgotten
    /// (`ops/permission_ops.zig`): null is this user's own
    /// `permissions.json` (`project/permissions.filePath`, none in a test
    /// build); a test points it at a file of its own. Borrowed: must outlive
    /// the session.
    permissions_file: ?[]const u8 = null,
    /// The last render the host reported (`noteRender`): draw calls and
    /// triangles for the overlay and `get_perf`.
    render_stats: perf_mod.RenderStats = .{},
    /// What the GPU spent on each pass of the frames since Play, as the host
    /// handed it over with `noteRender` (docs/TESTING.md → "GPU time, pass by
    /// pass"). Empty while nobody times the passes.
    gpu_timings: harness.gpu_timings.Timings = .{},
    /// What is timed for itself inside a system's slice of a step: native
    /// code, the fights, the ground (docs/TESTING.md → "Why is it slow?").
    parts: harness.parts.Parts = .{},
    /// The same of a picture: a step of these is a picture (`noteRender`).
    picture_parts: harness.parts.Parts = .{},
    /// What the CPU painted the game's screens and labels in, of the picture
    /// drawn last (`gpu/screen_overlay.zig`).
    screens_drawn_ns: u64 = 0,
    /// The pictures no frame has had yet (`noteRender`).
    billed: perf_ops.Billed = .{},
    /// Whether the host had the last picture it drew timed.
    host_times_gpu: bool = false,
    /// The last ten minutes a person played (docs/TESTING.md → "The last ten
    /// minutes"), kept through a Stop and a scene load. Null: this host keeps
    /// none (`frame_history_ops.keep`).
    frame_history: ?*harness.frame_history.History = null,
    /// What was kept when somebody last asked what holds the memory, for what
    /// grew since (docs/TESTING.md → "What holds the memory?").
    memory_looks: memory_report_ops.Looks = .{},
    /// Moved by every return to frame 0 (`harness_ops.resetHarness`): what is
    /// from before a scene load or a Stop is told from what is after it.
    epoch: u32 = 0,
    /// The snapshot Play starts from instead of the scene, once
    /// `load_snapshot` set one (owned scene JSON).
    play_start_override: ?[]u8 = null,
    /// Where the world came from for the report line and snapshot headers.
    snapshot_source: ?[]u8 = null,
    /// Recording every injection into a `.replay`, when the host asked for one.
    recorder: ?*harness.Replay = null,
    /// A non-finite value has been reported since the last clean scan (so a
    /// broken script names the entity once instead of every half second).
    nan_reported: bool = false,

    // ─── Rumble (docs/PROJECT_FORMAT.md -> "Input map" -> "Rumble") ─────

    /// **The host's controllers**, for rumble. The editor and `zigame run`
    /// hand over their SDL pads (`runtime/sdl_keys.zig`); a headless session,
    /// a test and CI have none, and every request is then recorded in the
    /// trace and sent nowhere. Output only: nothing here is ever read back
    /// into the game, which is why no digest can depend on it.
    haptics: ?haptics_mod.Device = null,
    /// **Which controller drives which player here**
    /// (`runtime/local_players.zig`); the host's frame keeps it.
    controllers: local_players.Controllers = .{},
    /// Which of them the running game knows are plugged in
    /// (`controller_ops.tick`); null before its first step.
    controllers_heard: ?[local_players.max_controllers]bool = null,
    /// Who the running game knows is in, where people join as it runs
    /// (`input.drop_in`); null before its first look, and while a join screen
    /// says it instead.
    players_heard: ?[local_players.max_players]bool = null,
    /// Whose controller the game waits for (`lost_pad_ops.zig`).
    lost_pad: lost_pad_ops.State = .{},
    /// The words of the game's sounds, and which are up (`subtitle_ops.zig`).
    subtitles: subtitle_ops.State = .{},
    /// **The host's voice**, for a player who has the menus read aloud
    /// (`runtime/voice.zig`). Output only, like `haptics`: what is said is a
    /// row of the trace whether there is one or not.
    voice: ?voice_mod.Voice = null,
    /// What was last said of the screen that is up (`read_aloud_ops.zig`).
    read_aloud: read_aloud_ops.State = .{},
    /// **People hold this game's controllers**: the editor's preview,
    /// `zigame run`'s window, a packaged game, the browser. Only such a run
    /// puts the join screen up on its own as play begins (`join_ops`); a play
    /// test, a headless run and a replay are dealt their seats, or seated by
    /// what was recorded.
    local_people: bool = false,
    /// The join screen was up at the last step (`join_ops.tick`), so the step
    /// it goes tells the game (`players_joined`).
    join_was_open: bool = false,
    /// A rumble reached a controller since the last Stop or scene load, so
    /// the next one has something to silence.
    rumble_active: bool = false,

    // ─── Time controls (docs/TESTING.md -> "Time controls") ────────

    /// Simulated seconds per real second while playing (`set_time_controls`):
    /// how many fixed steps `advance` takes out of a real second, never how
    /// big one is. The session's, not the scene's: it survives Stop and
    /// scene loads and is never saved.
    time_scale: f32 = 1,
    /// Whether `time_scale` counts in a game's own window too (`windowScale`):
    /// `slow_motion_in_window` in `project/behaviour.zig`, set as a run begins.
    window_has_scale: bool = true,
    /// How the mouse turns the view (`input_map.Look`), for the host that collects it:
    /// `even_mouse_look` in `project/behaviour.zig`, set as a run begins.
    even_look: bool = true,
    /// Fixed steps owed to real time, in units of one step: what `advance`
    /// was given and has not simulated yet. Counting steps rather than
    /// seconds keeps 60 frames of 1/60 s at 0.25x exactly 15 steps — an f32
    /// `fixed_dt` is a hair over 1/60 and a seconds accumulator lands on 14.
    steps_owed: f64 = 0,
    /// **Draw the world between its last two steps** (docs/RENDERING.md ->
    /// "Smooth motion"): a window host — the editor's preview, `zigame run`,
    /// a packaged game — turns this on, and every step then records where
    /// things were when it began and ended (`motion`), which `presentation`
    /// hands the renderer. Off in every headless host (a test, a bench, a
    /// replay, a capture): they render the last step exactly, and pay
    /// nothing.
    present_smoothly: bool = false,
    /// The last step's motion (`scene/smooth_motion.zig`). Read by the
    /// renderer only, never by the simulation, the digest or a save.
    motion: smooth_motion.Motion,
    /// Pause on the frame a script fails or a value goes non-finite, and
    /// select the entity it happened on. Off in every headless host (a test,
    /// a bench, a replay, `zigame run`); the editor turns it on.
    pause_on_error: bool = false,
    /// Why the session is paused, while an error is the reason.
    error_pause: ?api.ErrorPause = null,
    /// Every pause-on-error trip so far, so a stepping loop can stop on the
    /// frame it happened (`step` is already paused, so the play state alone
    /// cannot say).
    error_trips: u32 = 0,
    /// The first error of the frame being ticked, consumed at its end.
    frame_error: ?api.ErrorPause = null,
    /// **The view the host's own editor camera shows**, reported every frame
    /// by the editor's preview: what `play_from_here` starts from when it is
    /// given no view. Null in a host with no editor camera.
    host_view: ?api.CameraPose = null,
    /// **Which camera the host's picture shows**, reported with `host_view`: a
    /// checkpoint made while the game plays is pictured from it. Null in a
    /// host with no window: the game's.
    host_camera: ?api.CameraChoice = null,
    /// **A recording being watched** (`replay_watch.start`): this play is
    /// stepped with its input. Null for every other play.
    watching: ?replay_watch.Watch = null,

    // ─── Networking (docs/NETWORKING.md) ────────────────────────────────

    /// **Where a tick's input comes from.** `.local` is the injectors and the
    /// host's keys through the project's map, one slot at a time (every
    /// session until now). `.network` is the input FRAMES a netcode driver
    /// set with `setNetworkInputs` — one per slot, applied identically on
    /// every machine — and nothing else, so the simulation is a function of
    /// the frames alone (docs/NETWORKING.md → "Input frames").
    input_source: InputSource = .local,
    /// The frames for the next tick, one per slot from 1, while `.network`.
    net_frames: [inject_mod.max_players]input_frame_mod.InputFrame = @splat(.{}),
    net_frame_count: u8 = 0,
    /// The actions that were down while a menu of this person's own was up in
    /// a network match, and are not let go yet, a bit each in the order their
    /// frames have (`input_ops.holdBack`).
    held_back: [input_frame_mod.max_pages]u64 = @splat(0),
    /// A rollback is re-simulating ticks it has already run once: the
    /// injectors do not count their presses down again (they did the first
    /// time), so a `press frames=3` is still three real ticks long.
    resimulating: bool = false,
    /// **What players start** — a dash, a shot, a door — counted and undone
    /// when it is refused (`action_ops.zig`, docs/NETWORKING.md → "Predicted
    /// actions").
    actions: action_ops.State = .{},
    /// **What moments look and sound like**, played by name (`cue_ops.zig`,
    /// docs/NETWORKING.md → "Cues").
    cues: cue_ops.State = .{},
    /// **This machine is a guest in a match its host decides** (state sync's
    /// client), set around the steps it runs: a time line goes by the host's
    /// clock, and what it tells the game the host tells (`net/state_sync_client.zig`).
    net_guest: bool = false,
    /// The players in a match right now, a bit each from slot 1, where somebody
    /// may come and go in it (state sync, at both ends); 0 is every slot.
    net_present: u32 = 0,
    /// **The live network session** this Session hosts or joined
    /// (`net/live.zig`; `netHost`, `netJoin`, `netLeave`). While one is on,
    /// `advance` runs the frames through it — the match's ticks, in step
    /// with the peers — and the ticks take their input from the frames.
    net_live: ?*net_live.Live = null,
    /// **A person plays this session in a window**: the editor's preview,
    /// `zigame run`'s or `zigame net`'s window, a packaged game. The one kind
    /// of session whose GAME (a `host_game` / `join_game` row, a script's
    /// `zigame.net.host` / `join`) may open the network, and only while the
    /// project is `trusted` and no play test borrows it, and in a run the
    /// agent started only on the person's yes (`agent_run`;
    /// `net_ops.gameNetwork`, docs/PRIVACY.md). Every headless host, test,
    /// agent server and scratch session leaves it off.
    interactive_play: bool = false,
    /// **The agent started this run**: the play began (Stopped to Playing,
    /// or a `step` from Stopped) inside a call the mailbox ran — the agent's
    /// `play` or `step` through the MCP server, in the editor's preview or
    /// `zigame mcp`. Its game's `host_game` / `join_game` or `zigame.net.host`
    /// / `join` then opens nothing until the person says yes
    /// (`net_ops.gameNetwork` answers `.ask`; `allow_game_network`). Set at
    /// every start of play, cleared by Stop.
    agent_run: bool = false,
    /// **The game's request waiting for the person** in the agent's run (the
    /// newest one; Stop withdraws it), which `allow_game_network` opens on
    /// their yes (docs/NETWORKING.md → "When the agent's run asks").
    net_ask: ?net_ops.GameRequest = null,
    /// Called once right after the physics step writes back, before anything
    /// else in the tick sees the bodies — how a state-sync client gives a prop
    /// it has just started predicting its velocity, the step its dynamic body
    /// was made in (`net/state_sync_client.zig`). Set for one tick at a time;
    /// null otherwise.
    after_physics: ?AfterPhysics = null,
    /// Asked by the animation: what the snapshots of a match put in its place
    /// does not go on by its clip as well (`net/state_sync_client.zig`). Set for
    /// one tick at a time; null otherwise.
    placed_elsewhere: ?animation.PlacedElsewhere = null,

    pub const InputSource = enum { local, network };

    /// A call into the tick between the physics step and the systems after it.
    pub const AfterPhysics = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, session: *Session) void,
    };

    pub const max_script_errors: usize = 64;

    /// The seed a project without one in `project.json` runs with. Fixed on
    /// purpose: determinism is the default, randomness is opt-in.
    pub const default_seed: u64 = 1;

    /// Events kept in the ring before the oldest are dropped.
    pub const event_capacity: usize = events_mod.default_capacity;

    /// How often the NaN guard walks the world, in frames. A full walk every
    /// frame would cost more than the bug it catches; every half second is
    /// soon enough to name the entity that went non-finite.
    pub const nan_scan_interval: u64 = 30;

    /// The fixed step `step` and headless `run` use.
    pub const fixed_dt: f32 = 1.0 / 60.0;

    /// How close to a whole step counts as one, so the float noise of 1/60
    /// cannot turn 60 real frames into 59 steps.
    pub const step_epsilon: f64 = 1e-6;

    pub const OpenError = project_mod.OpenError;

    /// What a host may say about the session it opens (`openWith`). Every
    /// field defaults to what plain `open` has always done.
    pub const OpenOptions = struct {
        /// What kind of host this is, for sound (docs/AUDIO.md → "Devices"):
        /// a `.window` host — `zigame run`'s window, a packaged game, the
        /// editor — opens the platform's device; `.headless` opens nothing.
        /// `ZIGAME_AUDIO` overrides either (`audio/host_mode.zig`).
        audio_host: audio_mod.host_mode.Host = .headless,
        /// A mode that skips the choice (a test's `null_backend`). A test
        /// build still never opens the platform's device, whatever this says.
        audio: ?audio_mod.Mode = null,
        /// What to do with the project's native code: build `src/`
        /// when it changed (every host a person starts), load only a
        /// packaged `.native/` library (a packaged game, which has no
        /// compiler), or nothing.
        native: native_mod.Mode = .build,
        /// Load exactly this built library and never compile, whatever
        /// `native` says: a session an OP opens (the `replay` runner) runs the
        /// build its parent has loaded, because building `src/` is a person's
        /// action and an agent's tool must not be a way round it (D30 (7)).
        native_library: ?[]const u8 = null,
        /// The person trusts the project's own code (`Session.trusted`).
        /// Every host is a person's own command and opens trusted, except
        /// the editor, which opens untrusted and asks its trust card first
        /// (`editor/project_runtime.zig`).
        trusted: bool = true,
        /// Whether the engine may write under the project
        /// (`Project.OpenOptions.side_files`); null is the process default.
        side_files: ?bool = null,
        /// What opening does to the process's fonts (`project/fonts.zig`):
        /// a host's session puts this project's there instead of the last
        /// one's; a second session opened beside it (the editor's copy of a
        /// lane's world, the replay runner) only adds what is missing, so
        /// the window the person is looking at keeps its faces.
        fonts: enum { replace, add } = .replace,
        /// Watch the folder for hot reload. The editor's copy of a lane's
        /// world does not: its world comes from the lane's worker.
        watch: bool = true,
    };

    /// **The editor's copy of a lane's world** (`editor/lane_views_edit.zig`):
    /// `ops()` answers `vtable`, whose edits run on this session and are also
    /// sent to the lane's worker, and a person's edit on the trail
    /// (`edit_trail_ops.recordPerson`) goes to `trail` instead of this
    /// session's own. Null on every other session.
    pub const Mirror = struct {
        ctx: *anyopaque,
        vtable: *const api.Ops.VTable,
        trail: *const fn (ctx: *anyopaque, edit: edit_trail_mod.PersonEdit) void,
    };

    /// Open the project at `dir` with an empty world, as a headless host
    /// (`openWith` with the default options). Heap-allocated because the
    /// mailbox and the returned `Ops` point back at it; release with `deinit`.
    pub fn open(allocator: Allocator, io: std.Io, dir: []const u8) OpenError!*Session {
        return openWith(allocator, io, dir, .{});
    }

    /// `open`, with what the host says about itself: a host that shows a
    /// window passes `.audio_host = .window` and the game makes sound.
    pub fn openWith(allocator: Allocator, io: std.Io, dir: []const u8, options: OpenOptions) OpenError!*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        var project = try if (options.side_files) |side| Project.openWith(allocator, dir, .{ .side_files = side }) else Project.open(allocator, dir);
        // The project's fonts become process state the HUD overlays read
        // (docs/ASSETS.md -> "Fonts"): an overlay is handed a World and a
        // target, never a project, so this is the one place that can do it.
        switch (options.fonts) {
            .replace => project_fonts.loadProject(allocator, &project),
            .add => _ = project_fonts.refreshProject(allocator, &project, .keep),
        }
        errdefer project.deinit();
        var registry = ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        components.registerBuiltins(&registry) catch return error.OutOfMemory;
        const event_log = events_mod.EventLog.init(allocator, event_capacity) catch return error.OutOfMemory;
        errdefer allocator.free(event_log.records);
        self.* = .{
            // Both filled in below: the counting wrapper has to be at its final
            // address before an `Allocator` can point at it.
            .allocator = undefined,
            .counting = .{ .child = allocator },
            .host_allocator = allocator,
            .io = io,
            .project = project,
            .fonts_held = if (options.fonts == .replace) .replace else .keep,
            .registry = registry,
            .world = undefined,
            .bus = undefined,
            .mailbox = undefined,
            .crowds = undefined,
            .nav = undefined,
            .cloths = undefined,
            .waters = undefined,
            .effects = undefined,
            .event_log = event_log,
            .seed = project.manifest().seed orelse default_seed,
            .input_map = readInputMap(allocator, &project),
            .screens = ui.Stack.init(allocator),
            .screen_state = .init(allocator),
            .theme = readTheme(allocator, &project),
            .strings = readStrings(allocator, &project),
            .language = .init(allocator),
            // The host's allocator: what a step records for the picture is
            // not the systems' allocation (docs/TESTING.md -> "What is counted").
            .motion = smooth_motion.Motion.init(allocator),
        };
        self.allocator = self.counting.allocator();
        self.procgen = procgen_ops.State.init(self.allocator);
        self.animation_library = animation.Library.init(self.allocator);
        self.animation_library.setRoot(self.project.root);
        self.fight_library = fighting.system.Library.init(self.allocator);
        self.fight_library.setRoot(self.project.root);
        self.perf.budget_ms = perf_ops.budgetOf(&self.project);
        self.perf.memory_budget_bytes = perf_ops.memoryBudgetOf(&self.project);
        self.prefabs = self.newPrefabLibrary();
        // The injector resolves an ACTION against the project's own map, so
        // `inject_input {kind:"action"}` presses whatever the project bound.
        self.injected.map = &self.input_map;
        self.controllers.players = self.input_map.local_players;
        self.controllers.bindings = &self.input_map;
        for (&self.player_injected) |*injector| injector.map = &self.input_map;
        for (1..inject_mod.max_players + 1) |slot| input_ops.playerInjector(self, @intCast(slot)).?.allocator = self.allocator;
        self.world = World.init(self.allocator);
        self.bus = components.EventBus.init(self.allocator);
        // Every call from another thread is the agent's (`agentOps`).
        self.mailbox = Mailbox.init(io, self.agentOps());
        // Its path-traced pictures, replay (of another version's recording), merge_lane, run_tests,
        // lane_new and Blender calls run off the frame once a host steps them
        // (path_trace_background.zig hands on to replay_background.zig, it to merge_background.zig,
        // then tests_background.zig, lane_background.zig, history_background.zig and
        // blender_background.zig, which also stands first: a call waits there for the file Blender is
        // writing).
        self.mailbox.deferrer = blender_background.waitingDeferrer(self);
        log.info("project opened: {s} ({s})", .{ self.project.manifest().name, self.project.root });
        var engine_note: [192]u8 = undefined;
        if (scene_guard.newerEngineNote(self.project.manifest().engine, &engine_note)) |note| log.warn("this project was {s}", .{note});
        // The runtime borrows the world and registry at their final (heap) addresses.
        self.scripts = scripting.ScriptRuntime.init(self.allocator, &self.world, &self.registry, self.project.root, .{ .seed = self.seed }) catch |err| blk: {
            log.warn("Lua runtime not started ({s}); Script components will not run", .{@errorName(err)});
            break :blk null;
        };
        // Physics is optional in exactly the same way: a session that could not
        // start Jolt still opens, edits and renders — nothing simulates.
        //
        // Jolt's C++ heap is NOT on this allocator: `zphy.init`'s hooks are
        // process-global and belong to the physics module for the process
        // lifetime (`physics/jolt_world.zig` → "Global Jolt state"). What the
        // Session's counter sees from physics is the world's own Zig
        // bookkeeping (docs/TESTING.md → "What is counted").
        self.physics = physics.PhysicsWorld.createForProject(self.allocator, self.project.root) catch |err| blk: {
            log.warn("physics not started ({s}); RigidBody components will not simulate", .{@errorName(err)});
            break :blk null;
        };
        // The kit beside it: its impact sounds go through the one-shot op.
        self.kit = physics.kit.Kit.init(self.allocator);
        self.kit.?.sound = .{ .ctx = self, .call = playKitSound };
        // The crowds' side table; its worker pool is made on the first tick.
        self.crowds = crowd_mod.Crowds.init(self.allocator, io);
        // Real-time XPBD cloth garments side table.
        self.cloths = cloth_mod.Cloths.init(self.allocator, io);
        self.waters = .init(self.allocator);
        // The pool's threads make tiles and ways in memory of their own.
        self.nav = .init(self.allocator, self.host_allocator);
        self.stories = story_ops.Stories.init(self.allocator, self.project.root);
        self.effects = .init(self.allocator, self.project.root);
        self.effects.budget_ms = perf_ops.effectsBudgetOf(&self.project);
        // Audio is optional the same way. A device only when the host is one
        // a person listens to (`audioModeFor`), and a device that will not
        // open leaves the session silent rather than without a mixer.
        self.audio_mode = audioModeFor(options);
        self.audio = startAudio(self.allocator, .{
            .mode = self.audio_mode,
            .project_dir = self.project.root,
            .buses = readBuses(self.allocator, &self.project),
        });
        subtitle_ops.load(self);
        // Scripts reach the simulation and the mixer through `zigame.physics.*`
        // and `zigame.audio.*`.
        if (self.scripts) |scripts| {
            scripts.physics = self.physics;
            scripts.audio = self.audio;
            // `zigame.crowd.*` reaches the same rows the ops do (docs/SCALE.md).
            scripts.crowds = &self.crowds;
            // `zigame.cloth.*` reaches the live XPBD cloth simulations.
            scripts.cloths = &self.cloths;
            // `zigame.emit` and `zigame.vars.set` reach the behaviour bus, so a
            // reaction row can answer a script and the trace sees one event.
            scripts.bus = &self.bus;
            // ...and the registry asks the script runtime what fields a
            // `Script` carries beyond `path` and `enabled` (docs/SCRIPTING.md →
            // "Script fields"), which is what makes them serialise, validate,
            // hash and draw like any other field.
            self.registry.dynamic = scripts.fields.source();
            // Every `zigame.emit` becomes a trace row, so "the door opened but
            // nothing happened" is answerable without adding a print.
            scripts.emit_hook = .{ .ctx = self, .call = noteScriptEvent };
            scripts.photo_hook = .{ .ctx = self, .request = @import("photo_ops.zig").request };
            // …and `zigame.save.*` reaches the same ops the CLI, the MCP tools
            // and a `SaveTrigger` take (docs/PROJECT_FORMAT.md -> "Saves").
            scripts.save_hook = .{
                .ctx = self,
                .write = scriptSaveWrite,
                .read = scriptSaveRead,
                .remove = scriptSaveDelete,
                .count = scriptSaveCount,
                .slotAt = scriptSaveSlotAt,
            };
            // …and `zigame.input.rumble` reaches the same door the `rumble`
            // op and a reaction row take, so all three write one kind of row.
            scripts.rumble_hook = .{ .ctx = self, .call = scriptRumble, .unknown = pad_ops.unknownPattern };
            scripts.pad_hook = pad_ops.scriptHook(self);
            scripts.controllers_hook = controller_ops.scriptHook(self);
            scripts.contexts_hook = .{ .ctx = self, .at = input_ops.scriptContext, .set = input_ops.scriptSetContext };
            scripts.player_hook = player_ops.scriptHook(self);
            // …and `zigame.audio.play` writes the `audio_play` row the
            // `play_sound` op writes, so a play test counts a script's sounds.
            scripts.sound_hook = .{ .ctx = self, .call = scriptSound };
            scripts.subtitle_hook = subtitle_ops.scriptHook(self);
            // …and `zigame.planet.*` reaches the same worlds the ops edit
            // (docs/PROCGEN.md -> "From a script").
            scripts.planet_hook = .{
                .ctx = self,
                .edit = procgen_ops.scriptEdit,
                .density = procgen_ops.scriptDensity,
                .ground = procgen_ops.scriptGround,
                .up = procgen_ops.scriptUp,
                .structures = procgen_ops.scriptStructures,
                .editBox = procgen_ops.scriptEditBox,
                .biome = procgen_ops.scriptBiome,
                .normal = procgen_ops.scriptNormal,
            };
            // …and `zigame.terrain.*` the height map a terrain stands on.
            scripts.height_map_hook = .{ .ctx = self, .map = height_terrain_ops.scriptMap, .ground = procgen_ops.scriptWindowGround };
            scripts.break_now_hook = .{ .ctx = self, .call = script_ops.scriptBreakNow };
            // …and `zigame.nav.*` the level's walkable ground.
            scripts.nav_hook = .{ .ctx = self, .ask = nav_ops.scriptAsk, .eyes = nav_ops.scriptEyes, .walker = nav_ops.scriptWalker, .sent = nav_ops.scriptSent, .lay = nav_ops.scriptLay };
            scripts.fight_library = &self.fight_library;
            scripts.animation_library = &self.animation_library;
            scripts.viewport_hook = .{
                .ctx = self,
                .size = script_ops.scriptViewportSize,
                .setCursorLocked = script_ops.scriptSetCursorLocked,
                .setCursorVisible = script_ops.scriptSetCursorVisible,
            };
            scripts.net_hook = .{
                .ctx = self,
                .info = net_ops.scriptNetInfo,
                .peers = net_ops.scriptNetPeers,
                .send = net_ops.scriptNetSend,
                .host = net_ops.scriptNetHost,
                .join = net_ops.scriptNetJoin,
                .leave = net_ops.scriptNetLeave,
            };
            scripts.action_hook = .{ .ctx = self, .start = action_ops.scriptStart, .tick = action_ops.scriptTick };
            scripts.cue_hook = .{ .ctx = self, .play = cue_ops.scriptPlay };
            // …and `zigame.ui.*` reaches the same screens the ops, the
            // reaction rows and the pause key do (docs/UI.md).
            scripts.ui_tables = &self.screen_state.tables;
            scripts.ui_lists_hook = .{ .ctx = self, .selected = ui_ops.scriptSelected, .act = ui_ops.scriptAct, .value = ui_ops.scriptValue, .setValue = ui_ops.scriptSetValue, .ask = question_ops.scriptAsk, .carried = carry_ops.forScript, .window = window_ops.forScript, .setWindow = window_ops.fromScript, .play = motion_ops.fromScript, .language = language_ops.forScript, .setLanguage = language_ops.fromScript, .words = language_ops.wordsForScript };
            scripts.screen_hook = .{
                .ctx = self,
                .show = scriptScreenShow,
                .hide = scriptScreenHide,
                .isShown = scriptScreenIsShown,
                .focus = scriptScreenFocus,
                .setText = screen_ops.scriptUiSetText,
                .getText = screen_ops.scriptUiGetText,
                .setVisible = screen_ops.scriptUiSetVisible,
                .setImage = screen_ops.scriptUiSetImage,
                .setBar = screen_ops.scriptUiSetBar,
                .setFocus = screen_ops.scriptUiSetFocus,
                .fade = screen_ops.scriptUiFade,
            };
            // …and `zigame.scene.*` queues the same requests a `load_scene`
            // row does.
            scripts.scene_hook = .{
                .ctx = self,
                .request = scriptSceneRequest,
                .count = scriptSceneCount,
                .pathAt = scriptScenePathAt,
                .setPersistent = script_ops.scriptSceneSetPersistent,
            };
            scripts.world_hook = .{
                .ctx = self,
                .spawnPrefab = script_ops.scriptSpawnPrefab,
                .claimLike = script_ops.scriptClaimLike,
                .afterReparent = script_ops.scriptAfterReparent,
            };
            scripts.time_hook = .{
                .ctx = self,
                .elapsed = script_ops.scriptTimeElapsed,
                .scene = script_ops.scriptSceneClock,
                .frame = script_ops.scriptTimeFrame,
                .scale = script_ops.scriptTimeScale,
                .setScale = script_ops.scriptSetTimeScale,
                .quit = script_ops.scriptAppQuit,
            };
            // …and `zigame.levels.*` queues what a `start_level` row does.
            scripts.level_hook = gameflow_ops.scriptHook(self);
            // …and `zigame.timeline.*` the files the time lines are read from.
            scripts.story_hook = story_ops.scriptHook(self);
        }
        // Native code: `src/` built (or a packaged library loaded) and
        // registered after the built-ins, before any scene is read — but none
        // at all for a project the person has not trusted (`trust_ops.zig`):
        // no build, no prebuilt `.native/` library, nothing loaded.
        self.trusted = options.trusted;
        self.native = if (options.trusted) native_ops.open(self, options.native, options.native_library) else null;
        // ─── Hot reload: watch the project on disk (docs/PROJECT_FORMAT.md "Hot reload") ───
        // The watcher thread wakes the mailbox so a headless `pumpBlocking` host
        // applies a change without waiting for a request. It gets the UNWRAPPED
        // allocator because it allocates on its own schedule: counting it would
        // race the owner thread's counter and would make a number CI gates
        // exactly depend on when the filesystem answered.
        // (A single-threaded build — the web game, D28 — has no watcher at all.)
        // It reads the git refs too, so a checkpoint, a version or a fork made by
        // another process moves `historyRevision` (docs/HISTORY.md → "What the
        // editor polls").
        self.watcher = if (comptime !watcher_mod.available) null else if (!options.watch) null else Watcher.init(allocator, io, self.project.root, .{
            .wake = .{ .ctx = &self.mailbox, .call = wakeMailbox },
            .git = true,
        }) catch |err| blk: {
            log.warn("file watcher not started ({s}); edits on disk will not hot reload", .{@errorName(err)});
            break :blk null;
        };
        // The engine's own writes of project.json are announced to it, so
        // they never come back as a stranger's edit (`hot_reload_ops`).
        if (self.watcher != null) self.project.write_hook = hot_reload_ops.writeHook(self);
        // Every load checks every package against the hash project.json pins
        // it to: one line per package whose files moved.
        _ = package_ops.verifyOnOpen(self);
        // The person's edit trail in this copy, as the last session left it.
        edit_trail_ops.load(self);
        language_ops.open(self);
        return self;
    }

    /// Something the drawer's list of behaviours reads changed (a package, a
    /// script created or deleted): bump the revision it polls.
    pub fn noteBehavioursChanged(self: *Session) void {
        self.behaviours_revision +%= 1;
    }

    fn wakeMailbox(ctx: *anyopaque) void {
        const mailbox: *Mailbox = @ptrCast(@alignCast(ctx));
        mailbox.wake();
    }

    /// Write what the person changed since the last write of the trail's
    /// file, the watcher's changes still waiting judged now.
    pub fn keepEditTrail(self: *Session) void {
        self.edit_trail.settle(std.math.maxInt(i64));
        edit_trail_ops.save(self);
    }

    /// Release the watcher (joining its thread), the world, registry, project
    /// and the session itself.
    pub fn deinit(self: *Session) void {
        const allocator = self.allocator;
        self.photos.deinit();
        self.keepEditTrail();
        // A lane being made: its call fails, git finishes on its own.
        // A merge being written is waited for; one waiting fails.
        self.path_pictures.deinit(self);
        self.merges.deinit(self);
        // Another version that plays a recording is ended.
        self.replays.deinit(self);
        self.play_tests.jobs.deinit(self);
        self.lanes.jobs.deinit(self);
        // A history that is begun is stopped, and the project left without one.
        self.history_start.deinit(self);
        self.pictures.deinit(allocator);
        replay_watch.end(self);
        // Every Blender is ended, a call still waiting for one fails (a host
        // that never closed the mailbox).
        self.blender_jobs.deinit(self);
        // An engine still downloading is stopped; nothing half written stays.
        self.engine_versions_host.deinit();
        // A try still playing is stopped at its next command; its copy stays.
        self.upgrade_host.deinit();
        // A Tripo job being sent is waited for, so the task Tripo created is
        // recorded in its job.json (its credits are held).
        self.tripo_jobs.deinit(self);
        self.netLeave();
        if (self.watcher) |watcher| watcher.deinit();
        self.watcher = null;
        self.clearScriptErrors();
        self.script_errors.deinit(allocator);
        if (self.knowhow) |engine| engine.destroy();
        if (self.scripts) |scripts| {
            self.project_tools.deinit(scripts);
            scripts.deinit();
        }
        self.bus.deinit();
        self.cues.deinit(allocator);
        self.procgen.deinit();
        if (self.kit) |*kit| kit.deinit();
        if (self.physics) |simulation| simulation.destroy();
        self.nav.deinit();
        self.nav_asking.deinit(self.allocator);
        self.crowds.deinit();
        self.cloths.deinit();
        self.waters.deinit();
        self.stories.deinit();
        self.effects.deinit();
        if (self.audio) |sound| sound.destroy();
        if (self.snapshot) |snapshot| allocator.free(snapshot);
        self.dropSceneSetSnapshot();
        if (self.scene_path) |path| allocator.free(path);
        if (self.play_start_override) |json| allocator.free(json);
        if (self.snapshot_source) |path| allocator.free(path);
        self.selection.deinit(allocator);
        if (self.history_location) |*location| location.deinit(allocator);
        self.screens.deinit();
        subtitle_ops.deinit(self);
        self.strings.deinit();
        self.language.deinit();
        self.screen_state.deinit();
        self.event_log.deinit(allocator);
        self.motion.deinit();
        if (self.frame_history) |history| history.destroy(self.host_allocator);
        self.memory_looks.deinit(self.host_allocator);
        self.parts.deinit(self.host_allocator);
        self.picture_parts.deinit(self.host_allocator);
        self.input_map.deinit();
        self.input_rows.deinit(allocator);
        for (1..inject_mod.max_players + 1) |slot| input_ops.playerInjector(self, @intCast(slot)).?.deinit();
        self.players.deinit(allocator);
        for (&self.action_memory) |*memory| memory.deinit();
        self.world.deinit();
        self.prefabs.deinit();
        self.animation_library.deinit();
        self.fight_library.deinit();
        self.registry.deinit();
        // After the registry: its native entries point into this library's
        // memory, and nothing reads them once the registry is gone.
        if (self.native) |native| native.destroy();
        self.project.deinit();
        // The Session holds the counting wrapper `allocator` points at, so the
        // last free is made with the host's allocator directly.
        self.host_allocator.destroy(self);
    }

    /// The direct interface (owner thread only).
    pub fn ops(self: *Session) api.Ops {
        if (self.mirror) |copy| return .{ .ctx = self, .vtable = copy.vtable };
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The direct table, for a `Mirror` that wraps some of its entries.
    pub const direct_vtable: *const api.Ops.VTable = &vtable;
    /// Load a scene document's text as this session's world
    /// (`scene_file_ops.loadSceneText`): the editor's copy of a lane's world.
    pub const loadSceneText = scene_file_ops.loadSceneText;

    /// An interface any thread may call; the owner must `pump` for it to progress.
    pub fn threadSafeOps(self: *Session) api.Ops {
        return self.mailbox.ops();
    }

    /// **The agent's door**: the ops table the mailbox runs, i.e. what every
    /// other thread reaches — in the editor and `zigame mcp`, the MCP server
    /// the agent CLI calls. The same table as `ops()` except that an edit to
    /// an entity that was there at Play (`set_component`, `remove_component`,
    /// `rename`, `pose_bones`) made while the game plays also reaches the world Stop
    /// restores (`editSnapshot`): what the agent was asked for is a change to
    /// the scene, shown on the running game at once. And `remove_file` tells
    /// the agent's own work from the person's. The person's own edits
    /// (the drawer, the gizmo, the console, a typed `/` command) go through
    /// `ops()` and stay the running game's, offered back by the Keep card.
    /// Owner thread only, like `ops()`; other threads use `threadSafeOps`.
    pub fn agentOps(self: *Session) api.Ops {
        return .{ .ctx = self, .vtable = &agent_vtable };
    }

    /// Owner thread: the agent's turn was stopped, or the agent is gone. What
    /// Blender makes for it ends, and so do its calls that wait for a history to
    /// begin: a file it asked to remove would be gone minutes after Stop.
    pub fn stopAgentsWork(self: *Session) void {
        _ = self.blender_jobs.stop(self);
        self.history_start.stop(self);
    }

    /// Owner thread, once per frame: run the queued thread-safe calls, then
    /// apply what changed on disk (hot reload).
    pub fn pump(self: *Session) usize {
        // A host that pumps once a frame: git's work, Blender's, another version's and a
        // path-traced picture's run off it.
        path_trace_background.step(self, true);
        replay_background.step(self, true);
        merge_background.step(self, true);
        tests_background.step(self, true);
        lane_background.step(self, true);
        history_background.step(self, true);
        blender_background.step(self, true);
        // The watcher's changes from earlier frames first: by now the agent's
        // lines of the frame each was seen in are folded (docs/HISTORY.md →
        // "The edit trail").
        edit_trail_ops.settle(self);
        const ran = self.mailbox.pump();
        self.applyFileChanges();
        edit_trail_ops.saveIfDue(self);
        // The procedural worlds stream within their budget, every play state.
        procgen_ops.update(self);
        // A picture for a checkpoint made above, or one another process made.
        checkpoint_pictures.step(self);
        nav_ops.keepShown(self);
        return ran;
    }

    /// Owner thread, headless hosts: block until calls arrive (or the watcher
    /// wakes the mailbox), run them, then apply what changed on disk.
    pub fn pumpBlocking(self: *Session) usize {
        const ran = self.mailbox.pumpBlocking();
        path_trace_background.step(self, false);
        replay_background.step(self, false);
        merge_background.step(self, false);
        tests_background.step(self, false);
        lane_background.step(self, false);
        history_background.step(self, false);
        blender_background.step(self, false);
        edit_trail_ops.settle(self);
        self.applyFileChanges();
        edit_trail_ops.saveIfDue(self);
        procgen_ops.update(self);
        checkpoint_pictures.step(self);
        nav_ops.keepShown(self);
        return ran;
    }

    /// Install (or remove) the screenshot backend.
    pub fn setRenderer(self: *Session, renderer: ?Renderer) void {
        self.renderer = renderer;
    }

    /// **The recorder seam** (docs/TESTING.md → "Frame numbering"). Point the
    /// session at a `harness.Replay` and every injection — the person's keys
    /// fed through `inject_input`, and the agent's — is written to it with the
    /// session's own `frame` number. `zigame run --record` sets it; the
    /// editor's Record button is expected to set it too, which is what folds
    /// agent-injected input into a recording instead of losing it.
    ///
    /// The frames it writes are ABSOLUTE (`Session.frame`), and Stop resets
    /// that counter, so a recording started by a fresh Play is numbered from 0
    /// and replays against a world that really existed. Pass null to stop
    /// recording; the caller owns the `Replay` and must clear this before
    /// freeing it.
    pub fn setRecorder(self: *Session, recording: ?*harness.Replay) void {
        self.recorder = recording;
        if (recording) |begun| window_ops.record(self, begun);
        if (recording) |begun| language_ops.record(self, begun);
    }

    // ─── Result helpers ─────────────────────────────────────────────────

    /// Free a `listScenes` result.
    pub const freeSceneList = scene_ops.freeSceneList;
    /// Free a `renameScene` result.
    pub const freeRenameResult = scene_ops.freeRenameResult;

    /// Free a `logs` result.
    pub fn freeLogLines(allocator: Allocator, lines: []api.LogLine) void {
        for (lines) |line| {
            allocator.free(line.level);
            allocator.free(line.scope);
            allocator.free(line.text);
        }
        allocator.free(lines);
    }

    /// Free a `check` result.
    pub fn freeCheckResult(allocator: Allocator, result: api.CheckResult) void {
        validate_mod.freeDiagnostics(allocator, @constCast(result.diagnostics));
    }

    /// Free a `build_native` result.
    pub const freeNativeBuildResult = native_ops.freeResult;

    /// **Trust this project** (the editor's trust card): from now on its
    /// native code and project tools run, starting with what opening it would
    /// have done (`trust_ops.trust`).
    pub fn trustProject(self: *Session) void {
        trust_ops.trust(self);
    }

    // ─── Where the rest lives ───────────────────────────────────────────
    //
    // The Session's ops, methods and helpers live in the `ops/*_ops.zig`
    // files beside this one, each a function taking `*Session` (or the
    // vtable's `*anyopaque`); the vtable below points straight at them.
    // These names keep every `Session.x` and `session.x()` a caller used
    // before working; the private ones are what `openWith` hands the
    // scripts and this file calls itself.

    // The open scene's file: `scene_file_ops.zig`.
    pub const reloadScene = scene_file_ops.reloadScene;
    pub const loadDefaultScene = scene_file_ops.loadDefaultScene;
    pub const rememberScenePath = scene_file_ops.rememberScenePath;

    // The scene's entities and variables: `entity_ops.zig`.
    pub const freeEntitySummaries = entity_ops.freeEntitySummaries;
    pub const freeEntityDetail = entity_ops.freeEntityDetail;
    pub const freeVariables = entity_ops.freeVariables;
    pub const freeEntityList = entity_ops.freeEntityList;

    // Transform, selection and debug draw: `transform_ops.zig`.
    pub const max_selection = transform_ops.max_selection;
    pub const freeSelection = transform_ops.freeSelection;

    // Prefabs: `prefab_ops.zig`.
    const newPrefabLibrary = prefab_ops.newPrefabLibrary;
    pub const onPrefabChanged = prefab_ops.onPrefabChanged;
    pub const freePrefabSummaries = prefab_ops.freePrefabSummaries;
    pub const freeMadePrefab = prefab_ops.freeMadePrefab;
    pub const freeAppliedPrefab = prefab_ops.freeAppliedPrefab;

    // Git: checkpoints, undo and redo: `checkpoint_ops.zig`.
    pub const freeCheckpointResult = checkpoint_ops.freeCheckpointResult;
    pub const checkpoint_prefix = checkpoint_ops.checkpoint_prefix;
    pub const direct_edit_prefix = checkpoint_ops.direct_edit_prefix;
    pub const GitIdentity = checkpoint_ops.GitIdentity;
    const opCheckpoint = checkpoint_ops.opCheckpoint;
    pub const UndoResult = checkpoint_ops.UndoResult;
    pub const UndoError = checkpoint_ops.UndoError;
    pub const CommitDirection = checkpoint_ops.CommitDirection;
    pub const commitDirection = checkpoint_ops.commitDirection;
    pub const undoLastCheckpoint = checkpoint_ops.undoLastCheckpoint;
    pub const freeUndoResult = checkpoint_ops.freeUndoResult;
    pub const revert_prefix = checkpoint_ops.revert_prefix;
    pub const reapply_prefix = checkpoint_ops.reapply_prefix;
    pub const RedoResult = checkpoint_ops.RedoResult;
    pub const RedoError = checkpoint_ops.RedoError;
    pub const redoLastUndo = checkpoint_ops.redoLastUndo;
    pub const freeRedoResult = checkpoint_ops.freeRedoResult;

    // The history (docs/HISTORY.md): `history_ops.zig`.
    pub const historyRevision = history_ops.historyRevision;
    pub const noteHistoryChanged = history_ops.noteHistoryChanged;

    // Play, Stop, step and the time controls: `play_ops.zig`.
    const dropSceneSetSnapshot = play_ops.dropSceneSetSnapshot;
    pub const freePlayChanges = play_ops.freePlayChanges;
    pub const freeKeptPlayChanges = play_ops.freeKeptPlayChanges;

    // The frame: `tick_ops.zig`.
    pub const tick = tick_ops.tick;
    pub const advance = tick_ops.advance;
    pub const stepsDue = tick_ops.stepsDue;
    pub const playSkipped = story_ops.playSkipped;
    pub const stepScale = tick_ops.stepScale;
    pub const windowScale = tick_ops.windowScale;
    pub const presentationAt = tick_ops.presentationAt;
    pub const presentation = tick_ops.presentation;
    pub const shownElapsed = tick_ops.shownElapsed;
    pub const sceneClock = tick_ops.sceneClock;
    pub const shownNanoseconds = tick_ops.shownNanoseconds;
    pub const sceneFade = tick_ops.sceneFade;

    // The keyboard and a screen's text field: `typing_ops.zig`.
    pub const isTyping = typing_ops.isTyping;
    pub const isPadTyping = typing_ops.isPadTyping;
    pub const typeText = typing_ops.typeText;
    pub const keyTyped = typing_ops.keyTyped;
    pub const composeText = typing_ops.composeText;
    pub const caretRect = typing_ops.caretRect;
    pub const chosenText = typing_ops.chosenText;
    pub const useClipboard = typing_ops.useClipboard;

    // The players' input, the input map and rumble: `input_ops.zig`.
    pub const scriptInput = input_ops.scriptInput;
    pub const playerInput = input_ops.playerInput;
    pub const playerInjector = input_ops.playerInjector;
    pub const submitInjection = input_ops.submitInjection;
    pub const captureInputFrame = input_ops.captureInputFrame;
    pub const captureInputPages = input_ops.captureInputPages;
    pub const setNetworkInputs = input_ops.setNetworkInputs;
    pub const setNetworkFrames = input_ops.setNetworkFrames;
    pub const keepDevices = input_ops.keepDevices;
    pub const putDevicesBack = input_ops.putDevicesBack;
    pub const useLocalInput = input_ops.useLocalInput;
    pub const reloadInputMap = input_ops.reloadInputMap;
    const scriptRumble = input_ops.scriptRumble;
    pub const requestRumble = input_ops.requestRumble;
    pub const setHaptics = input_ops.setHaptics;
    pub const setVoice = read_aloud_ops.setVoice;
    pub const setEdges = ui_ops.setEdges;
    pub const freeInputMap = input_ops.freeInputMap;
    pub const freeInputContexts = input_ops.freeInputContexts;

    // Whose controller is whose: `controller_ops.zig`.
    pub const matchPlayer = controller_ops.matchPlayer;
    pub const localPlayers = controller_ops.localPlayers;
    pub const freeControllers = controller_ops.freeControllers;
    pub const refreshControllers = controller_ops.refresh;

    // A game's screens: `screen_ops.zig`.
    pub const resolveBindings = screen_ops.resolveBindings;
    const scriptScreenShow = screen_ops.scriptScreenShow;
    const scriptScreenHide = screen_ops.scriptScreenHide;
    const scriptScreenIsShown = screen_ops.scriptScreenIsShown;
    const scriptScreenFocus = screen_ops.scriptScreenFocus;
    pub const startGame = screen_ops.startGame;
    pub const resumeGameAfterLoad = screen_ops.resumeGameAfterLoad;
    pub const showStartScreens = screen_ops.showStartScreens;
    pub const showScreenNamed = screen_ops.showScreenNamed;
    pub const hideScreenNamed = screen_ops.hideScreenNamed;
    pub const layoutScreen = screen_ops.layoutScreen;
    pub const presentationNodes = screen_ops.presentationNodes;
    pub const hidesLabels = film_ops.hidesLabels;
    pub const freeScreens = screen_ops.freeScreens;
    pub const freeScreenLayout = screen_ops.freeScreenLayout;
    pub const freeScreenCheck = screen_check.free;

    // The scripts' and behaviours' hooks: `script_ops.zig`.
    pub const scriptErrors = script_ops.scriptErrors;
    const noteScriptEvent = script_ops.noteScriptEvent;
    const clearScriptErrors = script_ops.clearScriptErrors;
    const scriptSceneRequest = script_ops.scriptSceneRequest;
    const scriptSceneCount = script_ops.scriptSceneCount;
    const scriptScenePathAt = script_ops.scriptScenePathAt;

    // Sound: `audio_ops.zig`.
    const playKitSound = audio_ops.playKitSound;
    const scriptSound = audio_ops.scriptSound;
    pub const prepareAudio = audio_ops.prepareAudio;
    pub const installAudio = audio_ops.installAudio;
    pub const freeBuses = audio_ops.freeBuses;

    // Physics: `physics_ops.zig`.
    pub const installPhysics = physics_ops.installPhysics;

    // Saved games: `save_ops.zig`.
    const scriptSaveWrite = save_ops.scriptSaveWrite;
    const scriptSaveRead = save_ops.scriptSaveRead;
    const scriptSaveDelete = save_ops.scriptSaveDelete;
    const scriptSaveCount = save_ops.scriptSaveCount;
    const scriptSaveSlotAt = save_ops.scriptSaveSlotAt;
    pub const saveRoot = save_ops.saveRoot;
    pub const freeSaveList = save_ops.freeSaveList;

    // The harness (docs/TESTING.md): `harness_ops.zig`.
    pub const freeEventRecords = harness_ops.freeEventRecords;
    pub const freeStateResult = harness_ops.freeStateResult;
    pub const freeReplayResult = harness_ops.freeReplayResult;
    pub const freeSnapshotSummaries = harness_ops.freeSnapshotSummaries;
    pub const freeReplaySummaries = harness_ops.freeReplaySummaries;
    pub const stateDigest = harness_ops.stateDigest;
    pub const contentDigest = harness_ops.contentDigest;
    pub const findEntityByName = harness_ops.findEntityByName;
    pub const recordEvent = harness_ops.recordEvent;
    pub const snapshot_dir = harness_ops.snapshot_dir;
    pub const replay_dir = harness_ops.replay_dir;
    const beforeByBytes = harness_ops.beforeByBytes;

    // Play tests: `run_tests_ops.zig`.
    pub const freeTestRunResult = run_tests_ops.freeTestRunResult;
    pub const testHost = run_tests_ops.testHost;

    // The project's settings: `settings_ops.zig`.
    pub const settingsRevision = settings_ops.settingsRevision;
    pub const freeTagColors = settings_ops.freeTagColors;
    pub const freeStrings = settings_ops.freeStrings;
    pub const signingSetup = settings_ops.signingSetup;

    // Hot reload: `hot_reload_ops.zig`.
    pub const applyFileChanges = hot_reload_ops.applyFileChanges;
    pub const onAssetChanged = hot_reload_ops.onAssetChanged;
    pub const onScriptChanged = hot_reload_ops.onScriptChanged;

    // Screenshots and capture: `capture_ops.zig`.
    pub const defaultScreenshotPath = capture_ops.defaultScreenshotPath;
    pub const freeCaptureResult = capture_ops.freeCaptureResult;

    // One asset in (`import_asset`), the list, removal: `asset_ops.zig`.
    pub const world_plane_size = asset_ops.world_plane_size;
    pub const decal_lift = asset_ops.decal_lift;
    pub const hasOrthographicCamera = asset_ops.hasOrthographicCamera;
    pub const freeImportResult = asset_ops.freeImportResult;
    pub const freeAssetSummaries = asset_ops.freeAssetSummaries;

    // `eval` and the console's watch: `eval_ops.zig`.
    pub const freeEvalResult = eval_ops.freeEvalResult;
    pub const watch = eval_ops.watch;

    // Performance (docs/TESTING.md -> "The perf monitor"): `perf_ops.zig`.
    pub const perfClock = perf_ops.perfClock;
    pub const setPerfClock = perf_ops.setPerfClock;
    pub const workClock = perf_ops.workClock;
    pub const timingTrust = perf_ops.timingTrust;
    pub const setHostGpu = perf_ops.setHostGpu;
    pub const noteRender = perf_ops.noteRender;
    pub const beginHostFrame = perf_ops.beginHostFrame;
    pub const endHostFrame = perf_ops.endHostFrame;
    pub const endPreviewFrame = perf_ops.endPreviewFrame;
    pub const keepFrames = frame_history_ops.keep;
    pub const pictureBegins = frame_history_ops.pictureBegins;
    pub const freePerfResult = perf_ops.freePerfResult;

    // `bench`: `bench_ops.zig`.
    pub const freeBenchResult = bench_ops.freeBenchResult;

    // Crowds (docs/SCALE.md): `crowd_ops.zig`.
    pub const freeCrowdStats = crowd_ops.freeCrowdStats;
    pub const freeCrowdQuery = crowd_ops.freeCrowdQuery;
    // Cloths: `cloth_ops.zig`.
    pub const freeClothStats = cloth_ops.freeClothStats;
    // Animation state machines: `animation_states_ops.zig`.
    pub const freeAnimationStates = animation_states_ops.freeAnimationStates;
    pub const freeAnimationGraph = animation_graph_ops.freeAnimationGraph;

    // Limb IK: `limb_ik_ops.zig`.
    pub const freeLimbStats = limb_ik_ops.freeLimbStats;

    // Procedural worlds (docs/PROCGEN.md): `procgen_ops.zig`.
    pub const freePlanetStats = procgen_ops.freePlanetStats;
    pub const setProcgenFocus = procgen_ops.setProcgenFocus;
    pub const flushProcgen = procgen_ops.flushProcgen;

    // Networking (docs/NETWORKING.md): `net_ops.zig`.
    pub const freeNetSimulateResult = net_ops.freeNetSimulateResult;
    pub const freeNetStatus = net_ops.freeNetStatus;
    pub const freeGameNetworkAnswer = net_ops.freeGameNetworkAnswer;
    pub const netView = net_ops.netView;
    pub const netHost = net_ops.netHost;
    pub const netJoin = net_ops.netJoin;
    pub const netServe = net_ops.netServe;
    pub const netLeave = net_ops.netLeave;

    // The fighting kit: `fighting_ops.zig`.
    pub const freeFighterFrames = fighting_ops.freeFighterFrames;

    // Vertex animation: `vat_ops.zig`.
    pub const freeBakeVat = vat_ops.freeBakeVat;

    // ─── The vtable ─────────────────────────────────────────────────────

    /// `vtable` with the agent's edits, its Lua and its `remove_file` (`agentOps`).
    const agent_vtable: api.Ops.VTable = blk: {
        var table = vtable;
        table.setComponent = entity_ops.opAgentSetComponent;
        table.removeComponent = entity_ops.opAgentRemoveComponent;
        table.rename = entity_ops.opAgentRename;
        table.poseBones = pose_ops.opAgentPoseBones;
        table.blendShapes = shape_ops.opAgentBlendShapes;
        table.setEnvironment = entity_ops.opAgentSetEnvironment;
        table.editEntities = entity_batch_ops.opAgentEditEntities;
        table.runLua = run_lua_ops.opAgentRun;
        table.removeFile = remove_file_ops.opAgentRemoveFile;
        break :blk table;
    };

    const vtable = api.Ops.VTable{
        .listEntities = entity_ops.opListEntities,
        .getEntity = entity_ops.opGetEntity,
        .spawn = entity_ops.opSpawn,
        .setComponent = entity_ops.opSetComponent,
        .removeComponent = entity_ops.opRemoveComponent,
        .rename = entity_ops.opRename,
        .destroy = entity_ops.opDestroy,
        .loadScene = scene_file_ops.opLoadScene,
        .saveScene = scene_file_ops.opSaveScene,
        .sceneJson = scene_file_ops.opSceneJson,
        .loadSceneWith = scene_ops.opLoadSceneWith,
        .listScenes = scene_ops.opListScenes,
        .createScene = scene_ops.opCreateScene,
        .duplicateScene = scene_ops.opDuplicateScene,
        .renameScene = scene_ops.opRenameScene,
        .deleteScene = scene_ops.opDeleteScene,
        .setStartScene = scene_ops.opSetStartScene,
        .setActiveScene = scene_ops.opSetActiveScene,
        .screenshot = path_trace_ops.opScreenshot,
        .capture = capture_ops.opCapture,
        .playSound = audio_ops.opPlaySound,
        .playCue = cue_ops.opPlayCue,
        .setVariable = entity_ops.opSetVariable,
        .getVariables = entity_ops.opGetVariables,
        .spawnNow = entity_ops.opSpawnNow,
        .unpackSpawner = spawner_ops.opUnpackSpawner,
        .setBusVolume = audio_ops.opSetBusVolume,
        .getBuses = audio_ops.opGetBuses,
        .showScreen = screen_ops.opShowScreen,
        .hideScreen = screen_ops.opHideScreen,
        .getScreens = screen_ops.opGetScreens,
        .screenLayout = screen_ops.opScreenLayout,
        .screenCheck = screen_check.opScreenCheck,
        .getTheme = settings_ops.opGetTheme,
        .listFonts = bundled_font_ops.opListFonts,
        .getWindowSettings = settings_ops.opGetWindowSettings,
        .getPhysicsSettings = physics_ops.opGetPhysicsSettings,
        .getAudioSettings = audio_ops.opGetAudioSettings,
        .setAudioSettings = audio_ops.opSetAudioSettings,
        .getRenderingSettings = settings_ops.opGetRenderingSettings,
        .setRenderingSettings = settings_ops.opSetRenderingSettings,
        .getSnapSettings = settings_ops.opGetSnapSettings,
        .setSnapSettings = settings_ops.opSetSnapSettings,
        .getEnvironment = settings_ops.opGetEnvironment,
        .setEnvironment = settings_ops.opSetEnvironment,
        .getArtStyle = art_style_ops.opGetArtStyle,
        .editTrail = edit_trail_ops.opEditTrail,
        .setArtStyle = art_style_ops.opSetArtStyle,
        .listCameraBookmarks = settings_ops.opListCameraBookmarks,
        .setCameraBookmark = settings_ops.opSetCameraBookmark,
        .deleteCameraBookmark = settings_ops.opDeleteCameraBookmark,
        .listTagColors = settings_ops.opListTagColors,
        .setTagColor = settings_ops.opSetTagColor,
        .getMetadataSettings = settings_ops.opGetMetadataSettings,
        .setMetadataSettings = settings_ops.opSetMetadataSettings,
        .setWindowSettings = settings_ops.opSetWindowSettings,
        .setPhysicsSettings = physics_ops.opSetPhysicsSettings,
        .setTheme = settings_ops.opSetTheme,
        .getStrings = settings_ops.opGetStrings,
        .setString = settings_ops.opSetString,
        .getInputMap = input_ops.opGetInputMap,
        .getInputContexts = input_ops.opGetInputContexts,
        .setInputMap = input_ops.opSetInputMap,
        .saveGame = save_ops.opSaveGame,
        .loadGame = save_ops.opLoadGame,
        .listSaves = save_ops.opListSaves,
        .deleteSave = save_ops.opDeleteSave,
        .importAsset = asset_ops.opImportAsset,
        .listAssets = asset_ops.opListAssets,
        .removeAsset = asset_ops.opRemoveAsset,
        .removeFile = remove_file_ops.opRemoveFile,
        // A kit in one call, the web, credits (docs/ASSETS.md): `asset_ops.zig`.
        .importAssets = asset_ops.opImportAssets,
        .fetchAsset = asset_ops.opFetchAsset,
        .creditAsset = asset_ops.opCreditAsset,
        .tripoCheck = tripo_ops.opTripoCheck,
        .tripoGenerate = tripo_ops.opTripoGenerate,
        .tripoPoll = tripo_ops.opTripoPoll,
        .tripoDownload = tripo_ops.opTripoDownload,
        .tripoImport = tripo_ops.opTripoImport,
        .tripoClean = tripo_ops.opTripoClean,
        .tripoJobs = tripo_ops.opTripoJobs,
        // Sounds and music made for the game (docs/AUDIO.md): `sound_design_ops.zig`.
        .makeSound = sound_design_ops.opMakeSound,
        .makeMusic = sound_design_ops.opMakeMusic,
        // The authoring doors run 6 lacked (docs/GAME_QUALITY.md).
        .aim = aim_ops.opAim,
        .place = place_ops.opPlace,
        .copies = copies_ops.opCopies,
        .playLook = play_look_ops.opPlayLook,
        .getEntities = entity_batch_ops.opGetEntities,
        .editEntities = entity_batch_ops.opEditEntities,
        .makeTexture = texture_ops.opMakeTexture,
        .getTimeline = timeline_ops.opGetTimeline,
        .setTimeline = timeline_ops.opSetTimeline,
        .timelineStrip = timeline_strip_ops.opTimelineStrip,
        .playTimeline = timeline_ops.opPlayTimeline,
        .effects = effect_file_ops.opEffects,
        .makeEffect = effect_file_ops.opMakeEffect,
        .effectStrip = effect_file_ops.opEffectStrip,
        .bakeEffect = effect_file_ops.opBakeEffect,
        .laneNew = lane_ops.opLaneNew,
        .laneLs = lane_ops.opLaneLs,
        .laneStop = lane_ops.opLaneStop,
        .laneRm = lane_ops.opLaneRm,
        .mergeLane = merge_lane_ops.opMergeLane,
        .laneKeep = lane_ops.opLaneKeep,
        .setPlayState = play_ops.opSetPlayState,
        .getPlayState = play_ops.opGetPlayState,
        .step = play_ops.opStep,
        .setTimeControls = play_ops.opSetTimeControls,
        .playFromHere = play_ops.opPlayFromHere,
        .restartFromCheckpoint = play_ops.opRestartFromCheckpoint,
        .logs = opLogs,
        .check = opCheck,
        .checkpoint = checkpoint_ops.opCheckpoint,
        .listPlayChanges = play_ops.opListPlayChanges,
        .keepPlayChanges = play_ops.opKeepPlayChanges,
        .writePublishWorkflow = opWritePublishWorkflow,
        .writeAgentFiles = opWriteAgentFiles,
        // Native code: `native_ops.zig`.
        .buildNative = native_ops.opBuildNative,
        // The art pipeline: `blender_ops.zig` and `art_ops.zig`.
        .blenderStatus = blender_ops.opBlenderStatus,
        .setupBlender = blender_ops.opSetupBlender,
        .blenderRun = blender_ops.opBlenderRun,
        .blenderRender = blender_ops.opBlenderRender,
        .blenderExport = blender_ops.opBlenderExport,
        .blenderStages = blender_ops.opBlenderStages,
        .artCheck = art_ops.opArtCheck,
        .discardPlayChanges = play_ops.opDiscardPlayChanges,
        .schema = opSchema,
        .howTo = how_to_ops.opHowTo,
        .injectInput = harness_ops.opInjectInput,
        .rumble = input_ops.opRumble,
        .controllers = controller_ops.opControllers,
        .playerSettings = player_ops.opPlayerSettings,
        .subtitles = subtitle_file_ops.opSubtitles,
        .checkColorblind = color_ops.opCheckColorblind,
        .getState = harness_ops.opGetState,
        .events = harness_ops.opEvents,
        .probePixels = harness_ops.opProbePixels,
        .runTests = run_tests_ops.opRunTests,
        .bench = bench_ops.opBench,
        .snapshot = harness_ops.opSnapshot,
        .loadSnapshot = harness_ops.opLoadSnapshot,
        .replay = harness_ops.opReplay,
        .listSnapshots = harness_ops.opListSnapshots,
        .listReplays = harness_ops.opListReplays,
        .getTimings = harness_ops.opGetTimings,
        .netSimulate = net_ops.opNetSimulate,
        .netStatus = net_ops.opNetStatus,
        .judgedShots = net_ops.opJudgedShots,
        .whoIsTold = net_ops.opWhoIsTold,
        .allowGameNetwork = net_ops.opAllowGameNetwork,
        .setAgentModel = agent_model_ops.opSetAgentModel,
        .fighterFrames = fighting_ops.opFighterFrames,
        .bakeVat = vat_ops.opBakeVat,
        .renderAsset = asset_render_ops.opRenderAsset,
        .getPerf = perf_ops.opGetPerf,
        .perfReport = frame_report_ops.opPerfReport,
        .memoryReport = memory_report_ops.opMemoryReport,
        .getPerfSettings = perf_ops.opGetPerfSettings,
        .setPerfSettings = perf_ops.opSetPerfSettings,
        .getNetSettings = net_ops.opGetNetSettings,
        .setNetSettings = net_ops.opSetNetSettings,
        .getSigning = settings_ops.opGetSigning,
        .setSigning = settings_ops.opSetSigning,
        .testSigning = settings_ops.opTestSigning,
        .checkEngineUpdate = engine_update_ops.opCheckEngineUpdate,
        .applyEngineUpdate = engine_update_ops.opApplyEngineUpdate,
        .rollbackEngineUpdate = engine_update_ops.opRollbackEngineUpdate,
        .setUpdateChannel = engine_update_ops.opSetUpdateChannel,
        .listEngines = engine_versions_ops.opListEngines,
        .fetchEngine = engine_versions_ops.opFetchEngine,
        .keepEngine = engine_versions_ops.opKeepEngine,
        .upgradeProject = upgrade_ops.opUpgradeProject,
        .behaviour = behaviour_ops.opBehaviour,
        .sampleSaves = sample_save_ops.opSampleSaves,
        .reparent = entity_ops.opReparent,
        .duplicate = entity_ops.opDuplicate,
        .listPrefabs = prefab_ops.opListPrefabs,
        .makePrefab = prefab_ops.opMakePrefab,
        .instantiate = prefab_ops.opInstantiate,
        .makeRagdoll = physics_ops.opMakeRagdoll,
        .breakNow = physics_ops.opBreakNow,
        .ragdollPose = physics_ops.opRagdollPose,
        .crowdStats = crowd_ops.opCrowdStats,
        .clothStats = cloth_ops.opClothStats,
        .animationStates = animation_states_ops.opAnimationStates,
        .animationGraph = animation_graph_ops.opAnimationGraph,
        .limbStats = limb_ik_ops.opLimbStats,
        .checkCreature = @import("creature_ops.zig").opCheckCreature,
        .navReport = nav_report_ops.opNavReport,
        .navRoute = nav_report_ops.opNavRoute,
        .makeBody = body_ops.opMakeBody,
        .getBody = body_ops.opGetBody,
        .ragdollStats = ragdoll_ops.opRagdollStats,
        .poseBones = pose_ops.opPoseBones,
        .blendShapes = shape_ops.opBlendShapes,
        .borrowClips = clip_ops.opBorrowClips,
        .getProgress = gameflow_ops.opGetProgress,
        .resetProgress = gameflow_ops.opResetProgress,
        .startLevel = gameflow_ops.opStartLevel,
        .crowdSpawn = crowd_ops.opCrowdSpawn,
        .crowdDamage = crowd_ops.opCrowdDamage,
        .crowdQuery = crowd_ops.opCrowdQuery,
        .applyPrefab = prefab_ops.opApplyPrefab,
        .revertOverrides = prefab_ops.opRevertOverrides,
        .transform = transform_ops.opTransform,
        .select = transform_ops.opSelect,
        .getSelection = transform_ops.opGetSelection,
        .getDebugDraw = transform_ops.opGetDebugDraw,
        .setDebugDraw = transform_ops.opSetDebugDraw,
        .debugView = transform_ops.opDebugView,
        .history = history_ops.opHistory,
        .startHistory = history_ops.opStartHistory,
        .planRollback = history_ops.opPlanRollback,
        .rollback = history_ops.opRollback,
        .returnToLatest = history_ops.opReturnToLatest,
        .saveVersion = history_ops.opSaveVersion,
        .listVersions = history_ops.opListVersions,
        .deleteVersion = history_ops.opDeleteVersion,
        .fork = history_ops.opFork,
        .listForks = history_ops.opListForks,
        .planSwitch = history_ops.opPlanSwitch,
        .switchTo = history_ops.opSwitchTo,
        .makeMainLine = history_ops.opMakeMainLine,
        .keepBoth = history_ops.opKeepBoth,
        .compare = history_ops.opCompare,
        .listAside = history_ops.opListAside,
        .restoreAside = history_ops.opRestoreAside,
        .deleteAside = history_ops.opDeleteAside,
        .eval = eval_ops.opEval,
        // The agent's Lua (D24 as amended): `run_lua_ops.zig`.
        .runLua = run_lua_ops.opRun,
        // Publishing: `publish_ops.zig`.
        .getPublishSettings = publish_ops.opGetSettings,
        .setPublishSettings = publish_ops.opSetSettings,
        .planPublish = publish_ops.opPlan,
        .publish = publish_ops.opPublish,
        .uploadRelease = publish_ops.opUpload,
        .connectItch = publish_ops.opConnect,
        // Packages and project tools: `package_ops.zig`, `project_tool_ops.zig`.
        .listPackages = package_ops.opList,
        .addPackage = package_ops.opAdd,
        .updatePackage = package_ops.opUpdate,
        .removePackage = package_ops.opRemove,
        .listProjectTools = project_tool_ops.opList,
        .callProjectTool = project_tool_ops.opCall,
        .planetStats = procgen_ops.opPlanetStats,
        .regenerateRegion = procgen_ops.opRegenerateRegion,
        .editPlanet = procgen_ops.opEditPlanet,
        // What the person always allows: `permission_ops.zig`.
        .listPermissions = permission_ops.opList,
        .resetPermissions = permission_ops.opReset,
        .addPermission = permission_ops.opAdd,
        .removePermission = permission_ops.opRemove,
        .setPermissionBypass = permission_ops.opSetBypass,
    };

    fn from(ctx: *anyopaque) *Session {
        return @ptrCast(@alignCast(ctx));
    }

    /// Log the detail of a failure and return its `api.Error`.
    fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
        log.err(what ++ ": {s}", .{detail});
        return mapped;
    }

    /// A scene load's failure as an `api.Error`, with the diagnostic logged.
    pub fn mapLoadError(err: serialization.LoadError, diag: *const serialization.Diag) api.Error {
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnknownComponent => fail("unknown component", detail, error.InvalidComponent),
            error.UnknownField, error.InvalidValue => fail("invalid field", detail, error.InvalidField),
            else => fail("invalid scene JSON", detail, error.InvalidJson),
        };
    }

    /// Parse a request's JSON, refusing anything but an object. Caller deinits.
    pub fn parseObject(self: *Session, json: []const u8) api.Error!std.json.Parsed(std.json.Value) {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail("request JSON", @errorName(err), error.InvalidJson),
        };
        if (parsed.value != .object) {
            parsed.deinit();
            return fail("request JSON", "expected an object", error.InvalidJson);
        }
        return parsed;
    }

    /// A project-relative path made absolute, refused when it climbs out. Caller frees.
    pub fn resolveInside(self: *Session, path: []const u8) api.Error![]u8 {
        return self.project.resolve(self.allocator, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => return fail("path escapes the project", path, error.IoFailed),
        };
    }

    /// The scene's active camera — the highest-priority active one, the same
    /// rule `gpu/world_renderer.gameCamera` uses.
    pub fn activeCamera(self: *const Session) ?Entity {
        var best: ?Entity = null;
        var best_priority: i32 = std.math.minInt(i32);
        for (self.world.entitiesWith(components.CameraComponent)) |entity| {
            const camera = self.world.getComponent(entity, components.CameraComponent) orelse continue;
            if (!camera.active) continue;
            // Lowest id on a tie, exactly as the renderer picks: `play_from_here`
            // must move the camera the picture is drawn from, whatever order
            // the store happens to hold them in.
            if (best == null or camera.priority > best_priority or (camera.priority == best_priority and entity < best.?)) {
                best = entity;
                best_priority = camera.priority;
            }
        }
        return best;
    }

    fn opLogs(ctx: *anyopaque, allocator: Allocator, max: u32) api.Error![]api.LogLine {
        _ = from(ctx);
        const snapshot = log_buffer.lock();
        defer snapshot.unlock();
        const total = snapshot.len();
        const count = @min(total, @as(usize, max));
        const lines = try allocator.alloc(api.LogLine, count);
        var filled: usize = 0;
        errdefer {
            for (lines[0..filled]) |line| {
                allocator.free(line.level);
                allocator.free(line.scope);
                allocator.free(line.text);
            }
            allocator.free(lines);
        }
        while (filled < count) : (filled += 1) {
            const entry = snapshot.get(total - count + filled);
            const level = try allocator.dupe(u8, levelName(entry.level));
            errdefer allocator.free(level);
            const scope = try allocator.dupe(u8, entry.scopeName());
            errdefer allocator.free(scope);
            const text = try allocator.dupe(u8, entry.slice());
            lines[filled] = .{ .level = level, .scope = scope, .text = text, .seq = entry.seq };
        }
        return lines;
    }

    fn levelName(level: std.log.Level) []const u8 {
        return switch (level) {
            .err => "error",
            .warn => "warning",
            .info => "info",
            .debug => "debug",
        };
    }

    /// What every part of the check finds in the project's files, in one list.
    fn findings(self: *Session, allocator: Allocator) api.Error![]api.Diagnostic {
        var parts: [4][]api.Diagnostic = undefined;
        var count: usize = 0;
        errdefer for (parts[0..count]) |part| validate_mod.freeDiagnostics(allocator, part);
        parts[count] = try open_scenes.check(allocator, self);
        count += 1;
        // The screens are judged separately, because they need what the generic
        // validator has no reason to know: the open world and the project's
        // strings table (`project/ui_validate.zig`).
        const own_strings = self.strings.own();
        parts[count] = try ui_validate.diagnose(allocator, &self.project, &self.registry, &self.world, &own_strings);
        count += 1;
        // Native code: the last build's `path:line` errors, a system
        // failure, a stale build — reported, never built from here.
        parts[count] = try native_ops.diagnose(self, allocator);
        count += 1;
        // Nothing broken: what somebody who needs other keys, larger words or
        // subtitles would miss (docs/CONTROLS.md -> "What a game lacks").
        parts[count] = try access_check.diagnose(allocator, &self.project, &self.strings);
        count += 1;
        const all = try std.mem.concat(allocator, api.Diagnostic, &parts);
        for (parts) |part| allocator.free(part);
        return all;
    }

    fn opCheck(ctx: *anyopaque, allocator: Allocator) api.Error!api.CheckResult {
        const self = from(ctx);
        const validated = try findings(self, allocator);
        errdefer validate_mod.freeDiagnostics(allocator, validated);
        var ok = true;
        for (validated) |diagnostic| {
            if (diagnostic.severity == .err) ok = false;
        }
        if (self.script_errors.items.len == 0) return .{ .ok = ok, .diagnostics = validated };

        // Script failures since the last Stop / scene load join the report.
        var list = std.ArrayList(api.Diagnostic).empty;
        errdefer {
            for (list.items) |diagnostic| {
                allocator.free(diagnostic.message);
                if (diagnostic.path) |path| allocator.free(path);
            }
            list.deinit(allocator);
        }
        try list.appendSlice(allocator, validated);
        allocator.free(validated);
        for (self.script_errors.items) |failure| {
            const message = try std.fmt.allocPrint(allocator, "script {s} ({s}): {s}", .{ @tagName(failure.phase), self.world.getName(failure.entity) orelse "?", failure.message });
            errdefer allocator.free(message);
            const path = try allocator.dupe(u8, failure.path);
            errdefer allocator.free(path);
            try list.append(allocator, .{ .severity = .err, .message = message, .path = path, .line = failure.line });
        }
        const diagnostics = try list.toOwnedSlice(allocator);
        return .{ .ok = false, .diagnostics = diagnostics };
    }

    // ─── The agent guide (docs/PROJECT_FORMAT.md) ──────

    /// `write_agent_files`: the project's agent guide regenerated from this
    /// engine's own descriptions (docs/PROJECT_FORMAT.md -> "The agent
    /// guide"), on the MCP port `.mcp.json` already names. The guide files
    /// keep a person's own text outside the markers; no checkpoint (the next
    /// one carries the files), and play state does not matter — no world is
    /// touched.
    fn opWriteAgentFiles(ctx: *anyopaque) api.Error!api.AgentFilesResult {
        const self = from(ctx);
        const port = self.project.agentFilesPort();
        const report = self.project.writeAgentFilesReport(port) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadOnlyProject => return fail("write_agent_files", "the project is read-only (a packaged game never writes into its own folder)", error.NotSupported),
            error.AgentFileUnreadable => return fail("write_agent_files", "AGENTS.md or .claude/CLAUDE.md is there but cannot be read (or is over 1 MiB); nothing was overwritten", error.IoFailed),
            else => return fail("write_agent_files", @errorName(err), error.IoFailed),
        };
        log.info("agent files written: guide {d} bytes (was {s}), {d} bytes of the person's own kept, .mcp.json on port {d}", .{ report.guide_bytes, @tagName(report.before), report.kept_bytes, port });
        return .{
            .before = report.before,
            .port = port,
            .digest = report.digest,
            .guide_bytes = report.guide_bytes,
            .kept_bytes = report.kept_bytes,
        };
    }

    // ─── Publish from GitHub (docs/PACKAGING.md) ────────────────────

    /// The summary of the one `edit:` checkpoint the workflow makes.
    pub const publish_workflow_summary = "Publish from GitHub: .github/workflows/zigame-publish.yml";

    /// `write_publish_workflow`: the project's workflow from this engine's
    /// runtime pin (`package/workflow.zig`), then one `edit:` checkpoint —
    /// the file is the project's, the tag that runs it is the person's.
    fn opWritePublishWorkflow(ctx: *anyopaque, allocator: Allocator, request: api.PublishWorkflowRequest) api.Error!api.PublishWorkflowResult {
        const self = from(ctx);
        const runtimes = @import("../package/runtimes.zig");
        const workflow = @import("../package/workflow.zig");
        if (self.play_state != .stopped) {
            return fail("write_publish_workflow", "the scene is playing; Stop first (the checkpoint saves the open scene)", error.PlayInProgress);
        }
        var targets_buffer: [std.enums.values(runtimes.Target).len]runtimes.Target = undefined;
        if (request.targets.len > targets_buffer.len) return fail("write_publish_workflow", "more targets than platforms", error.InvalidField);
        for (request.targets, 0..) |key, index| {
            targets_buffer[index] = runtimes.Target.parse(key) orelse
                return fail("write_publish_workflow: not a platform (windows-x86_64, linux-x86_64, macos-aarch64)", key, error.InvalidField);
        }
        var manifest = (if (self.runtime_manifest_override) |json| runtimes.parse(self.allocator, json) else runtimes.pinned(self.allocator)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotARuntimeManifest => return fail("write_publish_workflow", "the runtime manifest does not parse", error.NotSupported),
        };
        defer manifest.deinit();

        var written = workflow.write(self.allocator, self.io, self.project.root, &manifest, .{
            .name = self.project.manifest().name,
            .targets = targets_buffer[0..request.targets.len],
            .force = request.force,
            .sign = request.sign,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NothingPinned => return fail("write_publish_workflow", "this engine pins no zigame runtime for any platform yet (no engine release has been cut), so no job could run; build on each platform instead (docs/PACKAGING.md)", error.NotSupported),
            error.TargetNotPinned => return fail("write_publish_workflow", "this engine pins no zigame runtime for a platform asked for; leave targets out to build every pinned one", error.NotSupported),
            error.NotOurs => return fail("write_publish_workflow", ".github/workflows/zigame-publish.yml is there and zigame did not write it (its first line is not zigame's); kept as it is -- `zigame publish-workflow --force` replaces it", error.InvalidField),
            error.EmptyName => return fail("write_publish_workflow", "the project's name has no characters a file name keeps; rename the project", error.InvalidField),
            else => return fail("write_publish_workflow", @errorName(err), error.IoFailed),
        };
        defer written.deinit();

        const path = try allocator.dupe(u8, workflow.relative_path);
        errdefer allocator.free(path);
        const target_keys = try allocator.alloc([]const u8, written.targets.len);
        errdefer allocator.free(target_keys);
        for (written.targets, target_keys) |target, *key| key.* = target.key();
        const skipped_keys = try allocator.alloc([]const u8, written.skipped.len);
        errdefer allocator.free(skipped_keys);
        for (written.skipped, skipped_keys) |target, *key| key.* = target.key();
        log.info("wrote {s}: {d} platform job(s), {d} skipped", .{ workflow.relative_path, target_keys.len, skipped_keys.len });

        var result: api.PublishWorkflowResult = .{
            .path = path,
            .targets = target_keys,
            .skipped = skipped_keys,
            .created = written.created,
            .commit = "",
            .files_changed = 0,
            .secrets = if (request.sign) workflow.secretsFor(written.targets) else &.{},
        };
        const checkpoint = opCheckpoint(self, allocator, .{ .summary = publish_workflow_summary, .kind = .direct_edit }) catch |err| {
            // The file is written; only the commit is missing (a project with
            // no git, say). Said, not thrown.
            result.commit = try allocator.dupe(u8, "");
            result.checkpoint_error = err;
            return result;
        };
        result.commit = checkpoint.commit;
        result.files_changed = checkpoint.files_changed;
        return result;
    }

    /// Free a `write_publish_workflow` answer.
    pub fn freePublishWorkflow(allocator: Allocator, result: api.PublishWorkflowResult) void {
        allocator.free(result.path);
        allocator.free(result.targets);
        allocator.free(result.skipped);
        allocator.free(result.commit);
    }

    /// The names of the files in a project folder with an extension, sorted.
    /// A folder that is not there is not an error: it means nothing was ever
    /// written, which is a perfectly good answer to "what is in it".
    pub fn listFiles(self: *Session, allocator: Allocator, folder: []const u8, extension: []const u8) api.Error!std.ArrayList([]u8) {
        var names: std.ArrayList([]u8) = .empty;
        errdefer freeNames(allocator, &names);
        const absolute = try self.resolveInside(folder);
        defer self.allocator.free(absolute);
        var dir = std.Io.Dir.cwd().openDir(self.io, absolute, .{ .iterate = true }) catch return names;
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, extension)) continue;
            const copy = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(copy);
            try names.append(allocator, copy);
        }
        std.mem.sort([]u8, names.items, {}, beforeByBytes);
        return names;
    }

    /// Free a list `listFiles` filled, and every name in it.
    pub fn freeNames(allocator: Allocator, names: *std.ArrayList([]u8)) void {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    /// A file's modified time in nanoseconds (0 when it cannot be read): the
    /// precision "which save is newest" needs, where seconds would tie.
    pub fn fileNanos(self: *Session, absolute: []const u8) i96 {
        const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{}) catch return 0;
        return stat.mtime.nanoseconds;
    }

    /// A file's modification time in seconds since the epoch, 0 when the file
    /// system will not say. (The same unit every `history` result uses.)
    pub fn fileSeconds(self: *Session, absolute: []const u8) i64 {
        const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{}) catch return 0;
        return @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_s));
    }

    fn opSchema(ctx: *anyopaque, allocator: Allocator, component: ?[]const u8) api.Error![]const u8 {
        const self = from(ctx);
        if (component) |name| {
            // The asset sidecar is a hand-written file with a schema, so it
            // answers here under its own name (docs/ASSETS.md).
            if (std.mem.eql(u8, name, "creature")) return allocator.dupe(u8, @import("../creature/places.zig").schema);
            if (std.mem.eql(u8, name, import_settings.schema_name)) return allocator.dupe(u8, import_settings.schema_json);
            const meta = self.registry.getMetaByName(name) orelse return fail("schema: unknown component", name, error.InvalidComponent);
            return schema_mod.componentSchema(allocator, meta);
        }
        return schema_mod.sceneSchema(allocator, &self.registry);
    }
};

/// The mix buses `project.json` declares, and the volume each starts at. Read
/// straight from the file for the same reason physics reads its own keys: the
/// manifest is the project layer's contract and the mixer is not part of it
/// yet, and `Manifest` ignores what it does not know (docs/AUDIO.md).
/// The project's input map, or the defaults when `project.json` has no
/// `input` (or cannot be read). Like the collision and audio readers next door
/// this parses the raw JSON rather than going through `Manifest`: the map is
/// not part of the project layer's contract, and `Manifest` ignores what it
/// does not know, so the readers coexist.
/// The project's theme (`project.json` -> `theme`); the `clean` preset when
/// the file does not say, which is what every project written before Phase 11
/// gets (docs/UI.md).
pub fn readTheme(allocator: Allocator, project: *const Project) ui.Theme {
    const draws_as_written = behaviour.of(project.manifest()).screens_draw_as_written;
    var theme = ui.theme.default();
    theme.draws_as_written = draws_as_written;
    if (project.readFile(allocator, "project.json", 1 << 20)) |bytes| {
        defer allocator.free(bytes);
        if (ui.theme.fromManifestJsonAs(allocator, bytes, draws_as_written)) |read| theme = read else |err| {
            log.warn("project.json: theme not read ({s}); the default theme is in use", .{@errorName(err)});
        }
    } else |_| {}
    return theme;
}

/// The project's `strings.json`, or an empty table. A project without one is
/// the normal case: the table is optional and `@key` is opt-in.
fn readStrings(allocator: Allocator, project: *const Project) ui.Table {
    const bytes = project.readFile(allocator, ui.strings.file_name, 1 << 20) catch
        return ui.strings.empty(allocator);
    defer allocator.free(bytes);
    return ui.strings.fromJson(allocator, bytes) catch |err| {
        var words: [newer_file.max_words]u8 = undefined;
        log.warn("{s}: not read ({s}); @key lines will show as written", .{ ui.strings.file_name, ui.strings.whyNot(err, allocator, bytes, &words) });
        return ui.strings.empty(allocator);
    };
}

/// The project's input map from `project.json`, or the built-in actions when it cannot be read.
pub fn readInputMap(allocator: Allocator, project: *const Project) action_map_mod.ActionMap {
    const bytes = project.readFile(allocator, "project.json", 1 << 20) catch
        return action_map_mod.builtin();
    defer allocator.free(bytes);
    return action_map_mod.fromManifestJson(allocator, bytes) catch |err| {
        log.warn("project.json: input map not read ({s}); the default actions are in use", .{@errorName(err)});
        return action_map_mod.builtin();
    };
}

fn readBuses(allocator: Allocator, project: *const Project) audio_buses.Table {
    const bytes = project.readFile(allocator, "project.json", 1 << 20) catch
        return audio_buses.Table.init();
    defer allocator.free(bytes);
    return audio_buses.fromManifest(allocator, bytes);
}

/// Which audio mode a Session opens with (docs/AUDIO.md → "Devices"). The
/// host says what kind of host it is and `audio/host_mode.zig` answers — a
/// window plays sound, a headless host does not, `ZIGAME_AUDIO=device|null|none`
/// overrides either. A mode passed by name is taken as it is, except that
/// **no test build ever opens the platform's device**, whatever anyone passes.
fn audioModeFor(options: Session.OpenOptions) audio_mod.Mode {
    const host_mode = audio_mod.host_mode;
    if (options.audio) |mode| return host_mode.permitted(mode);
    const env = host_mode.environment();
    if (host_mode.isUnknown(env)) {
        log.warn("{s}={s} is not device, null, none or off; ignored", .{ host_mode.env_name, env.? });
    }
    return host_mode.choose(options.audio_host, env);
}

/// Start the mixer in `options.mode`, or silent when that device will not
/// open (`host_mode.startOrSilent`: one warning, and a `no_device` engine).
/// Null only when miniaudio itself would not start, which is logged too: a
/// Session without audio still opens, edits and renders.
fn startAudio(allocator: Allocator, options: audio_mod.Options) ?*audio_mod.AudioEngine {
    const Starter = struct {
        allocator: Allocator,
        options: audio_mod.Options,

        pub fn start(self: @This(), mode: audio_mod.Mode) audio_mod.host_mode.StartError!*audio_mod.AudioEngine {
            var attempt = self.options;
            attempt.mode = mode;
            const engine = try audio_mod.AudioEngine.create(self.allocator, attempt);
            // miniaudio's device mode ends on its null backend when nothing
            // else answers: that is a device that did not open.
            if (!audio_mod.host_mode.opened(mode, engine.backendName())) {
                engine.destroy();
                return error.NoDevice;
            }
            return engine;
        }
    };
    return audio_mod.host_mode.startOrSilent(audio_mod.AudioEngine, options.mode, Starter{
        .allocator = allocator,
        .options = options,
    }) catch |err| {
        log.warn("audio not started ({s}); AudioSource components will be silent", .{@errorName(err)});
        return null;
    };
}

test {
    _ = @import("ops_tests.zig");
    // The fonts zigame bundles, copied into a project that names one.
    _ = @import("bundled_font_ops.zig");
    // Phase 22: the capture op's refusals (its renders are a GPU test).
    _ = @import("capture_ops.zig");
    _ = @import("../runtime/photo_file.zig");
    _ = @import("photo_ops_tests.zig");
    // `play_look`: the same digests as the calls one by one, `until`, a failure in the middle.
    _ = @import("play_look_ops.zig");
    _ = @import("path_trace_ops.zig");
    _ = @import("path_trace_background.zig");
    // `render_asset`: the views, the numbers, the refusals, the sheet, and a
    // clip's strip.
    _ = @import("asset_render_ops.zig");
    _ = @import("clip_picture.zig");
    // The Lua on docs/SCRIPTING.md: every example of the page runs.
    _ = @import("scripting_examples_tests.zig");
    // Which audio mode a host opens, and why a device cannot change a digest.
    _ = @import("audio_host_tests.zig");
    _ = @import("harness_ops_tests.zig");
    // A project's JSON files nested without end, at every door.
    _ = @import("deep_json_tests.zig");
    _ = @import("player_slots_ops_tests.zig");
    _ = @import("net_ops_tests.zig");
    _ = @import("perf_ops_tests.zig");
    // Why it is slow: the report's run, its trials, and who it names.
    _ = @import("frame_report_ops.zig");
    _ = @import("memory_report_ops.zig");
    _ = @import("frame_history_ops.zig");
    // `bench --chrome-trace` and a live session's timeline (docs/TESTING.md).
    _ = @import("chrome_trace_ops_tests.zig");
    // Phase 18's targets: the scale scene, the load time, `bench --render`.
    _ = @import("bench_scale_tests.zig");
    // The perf baseline that outlives the job: a machine in its header, the
    // verdict, the best of runs, the slowdown the compare must catch.
    _ = @import("bench_ops.zig");
    _ = @import("hot_reload_latency_tests.zig");
    // A hand edit of project.json, strings.json or a screen applies live.
    _ = @import("hot_reload_tests.zig");
    _ = @import("undo_redo_tests.zig");
    _ = @import("history_ops_tests.zig");
    // The scene while the game plays: a save writes what Stop restores, and
    // the agent's edits reach it (the Phase 16 gate's find).
    _ = @import("play_scene_tests.zig");
    _ = @import("transform_select_tests.zig");
    _ = @import("prefab_ops_tests.zig");
    // Keep what you tuned while playing: the log and its three ops (the log's
    // own file names its tests; this names the file).
    _ = @import("play_changes.zig");
    // The person's edit trail: the trail alone, then on a real Session.
    _ = @import("edit_trail_tests.zig");
    _ = @import("edit_trail_ops_tests.zig");
    _ = @import("asset_ops_tests.zig");
    _ = @import("asset_ops.zig");
    _ = @import("remove_file_ops.zig");
    // Tripo on the person's own account: `tripo_ops.zig` and `tripo/`.
    _ = @import("tripo_ops.zig");
    // The editor's version check, the agent's door to it.
    _ = @import("engine_update_ops.zig");
    _ = @import("engine_versions_ops.zig");
    _ = @import("upgrade_ops.zig");
    // An older game goes on: whose behaviour it has, the saves its players
    // have, and the version a recording was made on.
    _ = @import("behaviour_ops.zig");
    _ = @import("sample_save_ops.zig");
    _ = @import("save_ops.zig");
    _ = @import("replay_engine.zig");
    _ = @import("replay_background.zig");
    _ = @import("../util/tied_child.zig");
    _ = @import("sound_design_ops.zig");
    // The authoring doors run 6 lacked: each file names its tests.
    _ = @import("aim_ops.zig");
    _ = @import("place_ops.zig");
    _ = @import("copies_ops.zig");
    _ = @import("entity_batch_ops.zig");
    _ = @import("spawner_ops.zig");
    _ = @import("texture_ops.zig");
    _ = @import("timeline_ops.zig");
    _ = @import("timeline_strip_ops.zig");
    // Rumble: every door writes a `rumble` trace row, and the host's device is
    // a seam a test stands in for (docs/PROJECT_FORMAT.md -> "Rumble").
    _ = @import("rumble_tests.zig");
    // Each controller a player (docs/PROJECT_FORMAT.md -> "Gamepads").
    _ = @import("controller_ops.zig");
    // The join screen: each person takes a seat with a press.
    _ = @import("join_ops.zig");
    // A game that waits for the controller somebody lost.
    _ = @import("lost_pad_ops.zig");
    _ = @import("subtitle_ops.zig");
    _ = @import("subtitle_file_ops.zig");
    _ = @import("color_ops.zig");
    // A project declares as many input actions as it likes.
    _ = @import("input_ops.zig");
    // …and a script's `zigame.audio.play` writes an `audio_play` row, so a
    // play test can count the sounds a game makes.
    _ = @import("script_sound_tests.zig");
    // Smooth motion: what a window host draws between steps (docs/RENDERING.md).
    _ = @import("smooth_present_tests.zig");
    // A pausing start screen freezes the scripts' updates, never their
    // loading: `on_start` runs behind the title (docs/UI.md).
    _ = @import("start_screen_scripts_tests.zig");
    // …and a script with `runs_while_paused` keeps running behind it.
    _ = @import("live_pause_tests.zig");
    // A variable a script or an op writes is heard like one a reaction writes.
    _ = @import("variable_events_tests.zig");
    // `check` judges the screens with no scene open, as the CLI runs it.
    _ = @import("check_screens_tests.zig");
    // A reaction row on a SCREEN reaches the same hooks and the same game
    // entities a row on a game entity does (docs/UI.md).
    _ = @import("screen_reactions_tests.zig");
    // `project.json` → `editor`: snapping steps (docs/PROJECT_FORMAT.md).
    _ = @import("editor_settings_ops_tests.zig");
    // …and the scene tree's tag colours, plus `select` with a filter.
    _ = @import("tag_colors_ops_tests.zig");
    // "Publish from GitHub": the workflow file and its checkpoint.
    _ = @import("publish_workflow_ops_tests.zig");
    // Debug draw: which layers are on, and what a screenshot draws.
    _ = @import("debug_draw_ops_tests.zig");
    // The procedural worlds (docs/PROCGEN.md).
    _ = @import("procgen_ops.zig");
    _ = @import("height_terrain_ops.zig");
    // Animation and particles through a real session: particle collision
    // against Jolt, root motion, foot IK (docs/RENDERING.md, Phase 17).
    _ = @import("anim_particle_ops_tests.zig");
    _ = @import("animation_layers_ops_tests.zig");
    // Limb IK: reach, find, plant, look, through Jolt and Lua.
    _ = @import("limb_ik_ops_tests.zig");
    _ = @import("body_ops.zig");
    _ = @import("ragdoll_ops.zig");
    _ = @import("pose_ops.zig");
    _ = @import("shape_ops.zig");
    _ = @import("clip_ops.zig");
    // The limb IK gate through a Session: the climb against Jolt's mesh collider.
    _ = @import("climb_gate_tests.zig");
    _ = @import("climb_voxel_gate_tests.zig");
    // The Phase 10 gate as a scenario test.
    // Core tier: every step of it is data, ops and Lua.
    _ = @import("gate10_tests.zig");
    // Phase 17's audio and physics through the Session: occlusion behind a
    // real wall, the meters, a car on a held key, a snapped joint in the
    // trace, and all of them stepping to the same digest twice.
    _ = @import("audiophys_tests.zig");
    // Play, Stop, Play: the second Play replays in a second Session frame
    // for frame, in both engines (docs/PHYSICS.md -> "Determinism").
    _ = @import("physics_reset_tests.zig");
    _ = @import("moving_platform_tests.zig");
    // A FollowCamera pulls in against a static wall through the Session's
    // physics, eases back out, and steps to the same digest twice.
    _ = @import("follow_camera_pull_in_tests.zig");
    _ = @import("fighting_ops_tests.zig");
    _ = @import("vat_ops_tests.zig");
    _ = @import("physics_kit_ops_tests.zig");
    // The Phase 11 gate (docs/UI.md). Core tier as well: screens are scene files, widgets are
    // components and the layout is arithmetic. Its one GPU clause (a
    // screenshot fixture per screen) is `src/ui/render_tests.zig`.
    _ = @import("gate11_tests.zig");
    // The Phase 12 gate.
    // Core tier: files, ops, check and git; its GPU/editor half (the sheets
    // with a real mouse, the pixels) is `src/editor/gate12_tests.zig`.
    _ = @import("gate12_tests.zig");
    // The Phase 13 gate: the enemy
    // that falls through the walkway, recorded, replayed, guarded and fixed.
    // Core tier; its editor half (the Record button, `/test`, the console) is
    // `src/editor/gate13_tests.zig`.
    _ = @import("gate13_tests.zig");
    // The Phase 14 gate: the
    // `/publish` op builds a release, a tester's clean machine plays it, and
    // the second publish arrives through the updater. Core tier; its editor
    // half (the sheet with a real mouse) is `src/editor/gate14_tests.zig`.
    _ = @import("gate14_tests.zig");
    // Native code: the Session's seams and the Phase 20 scenario.
    _ = @import("native_ops.zig");
    // An untrusted project: no native code, no project tools (docs/PRIVACY.md).
    _ = @import("trust_ops.zig");
    // `/publish`: the op, its settings, the zip, the changelog, butler.
    _ = @import("publish_ops.zig");
    // `eval` and the console's world diff (docs/SCRIPTING.md → "The console").
    _ = @import("world_changes.zig");
    _ = @import("eval_ops_tests.zig");
    // `run_lua`, the agent's writing door (D24 as amended).
    _ = @import("run_lua_ops.zig");
    // The save-slot picker through the doors: list, Continue, keys, gamepad,
    // mouse, delete asked twice (docs/UI.md -> "Saved games").
    _ = @import("save_picker_tests.zig");
    // The first hour's example projects (docs/TEMPLATES.md -> "Examples"):
    // each opens as a copy that checks clean and passes its own play tests.
    _ = @import("examples_tests.zig");
    // The games older versions made (docs/TESTING.md -> "The museum"): each opens,
    // checks, replays to the state its version recorded and saves unchanged.
    _ = @import("museum_tests.zig");
    _ = @import("old_files_tests.zig");
    _ = @import("newer_files_tests.zig");
    // …and the screens under presses of a person's length, not one frame.
    _ = @import("screen_input_tests.zig");
    // …and as many screens as a game needs, in layers (docs/UI.md -> "Layers").
    _ = @import("screen_layers_tests.zig");
    // …and a scene load in a running game: which screens come back, and the
    // press that asked for the load spent (G1, G2).
    _ = @import("game_host_tests.zig");
    // Several scenes in one World: the load modes, saving each scene
    // to its own file, Play/Stop, hot reload, the fade and the file ops.
    _ = @import("scene_ops.zig");
    _ = @import("scene_guard.zig");
    // The shared JSON spelling of the history results. Named here (not only from
    // `mcp/`) so it runs in the fast `zig build test` — `test` never reaches
    // `src/mcp/`, and both doors depend on these bytes.
    _ = @import("history_json.zig");
    // Time controls: slow motion and fast-forward keep the digest, pause on
    // error, play from here, restart from the last checkpoint (docs/TESTING.md
    // -> "Time controls"). The pure half names its own tests.
    _ = @import("time_controls.zig");
    _ = @import("time_controls_ops_tests.zig");
    // The crowds (Phase 25, docs/SCALE.md): the ops, the Lua table and Stop.
    _ = @import("crowd_ops_tests.zig");
    // Navigation (docs/NAVIGATION.md): agents on physics bodies.
    _ = @import("nav_ops_tests.zig");
    _ = @import("nav_limits_ops_tests.zig");
    _ = @import("nav_report_ops_tests.zig");
    _ = @import("nav_physics_tests.zig");
    _ = @import("nav_wood_tests.zig");
    _ = @import("nav_fall_tests.zig");
    // `run_tests` gives back the world it found (it is on the agent's allowlist).
    _ = @import("run_tests_world_tests.zig");
    _ = @import("gameflow_ops.zig");
    _ = @import("player_ops.zig");
    _ = @import("pad_ops.zig");
    _ = @import("settings_page_ops.zig");
    _ = @import("read_aloud_ops.zig");
    _ = @import("device_ops.zig");
    _ = @import("gameflow_gate_tests.zig");
    // The art styles (docs/RENDERING.md -> "Art styles"): the op, its
    // checkpoint and undo, the levels and prefabs on disk, new things.
    _ = @import("art_style_ops.zig");
    _ = @import("stream4_upgrades_tests.zig");
    _ = @import("stream5_upgrades_tests.zig");
    _ = @import("cloth_ops_tests.zig");
    _ = @import("water_ops.zig");
    _ = @import("story_ops.zig");
    _ = @import("animation_states_ops_tests.zig");
    _ = @import("animation_graph_ops.zig");
    // Lanes: the ops over the copies, on a stand-in
    // worker host.
    _ = @import("lane_ops_tests.zig");
    // Merging a lane back (docs/HISTORY.md -> "Merging"): the scene merge by
    // entity, git's three-way for the rest, and the op over scratch projects.
    _ = @import("merge_lane_ops.zig");
    // lane_new off the frame: the editor's frames run while git makes the copy.
    _ = @import("lane_background.zig");
    _ = @import("history_background.zig");
    _ = @import("tests_background.zig");
    _ = @import("test_children.zig");
    _ = @import("merge_background.zig");
    // A picture on every checkpoint, whoever made it.
    _ = @import("checkpoint_pictures.zig");
    _ = @import("replay_watch.zig");
}
