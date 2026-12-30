//! **Play, Pause, Stop and step** (docs/TESTING.md -> "Time controls"): the
//! play snapshot Stop restores, the time controls (speed, play from here,
//! restart from the last checkpoint) and what a person tuned while the game
//! played.
//! `Session` wires them into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const play_changes_mod = @import("play_changes.zig");
const time_controls = @import("time_controls.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const scene_set_mod = @import("../scene/scene_set.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const editor_settings = @import("../project/editor_settings.zig");
const behaviour = @import("../project/behaviour.zig");
const crowd_ops = @import("crowd_ops.zig");
const cloth_ops = @import("cloth_ops.zig");
const effect_ops = @import("effect_ops.zig");
const join_ops = @import("join_ops.zig");
const lost_pad_ops = @import("lost_pad_ops.zig");
const player_ops = @import("player_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const history_ops = @import("history_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const entity_ops = @import("entity_ops.zig");
const physics_ops = @import("physics_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const audio_ops = @import("audio_ops.zig");
const harness_ops = @import("harness_ops.zig");
const tick_ops = @import("tick_ops.zig");
const controller_ops = @import("controller_ops.zig");
const script_ops = @import("script_ops.zig");
const screen_ops = @import("screen_ops.zig");
const log_buffer = @import("log_buffer.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const replay_watch = @import("replay_watch.zig");

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// The `setPlayState` op: `Session.ops()` calls it through the vtable.
pub fn opSetPlayState(ctx: *anyopaque, state: api.PlayState) api.Error!void {
    const self = from(ctx);
    const before = self.play_state;
    defer if (self.play_state != before) {
        self.event_log.recordFmt(.play_state, null, "", "{{\"state\":\"{s}\"}}", .{@tagName(self.play_state)});
    };
    switch (state) {
        .playing => {
            if (self.play_state == .stopped) {
                // A recording whose play a scene load ended has no say in
                // this one.
                replay_watch.end(self);
                try takeSnapshot(self);
                beginPlayChanges(self);
                beginRun(self);
            }
            // Resuming draws on from the paused picture: the steps before
            // the pause are not blended again (docs/RENDERING.md ->
            // "Smooth motion").
            if (self.play_state == .paused) self.motion.reset();
            self.play_state = .playing;
            // Resuming is the person reading the error and going on.
            self.error_pause = null;
        },
        .paused => {
            if (self.play_state == .playing) self.play_state = .paused;
        },
        .stopped => {
            if (self.play_state == .stopped) return;
            // `on_destroy` sees the live world; the snapshot then replaces it.
            script_ops.stopScripts(self);
            physics_ops.resetPhysics(self);
            audio_ops.stopAudio(self);
            try restoreSnapshot(self);
            self.play_state = .stopped;
            self.elapsed = 0;
            self.clock_ahead = 0;
            self.scene_fade = .{};
            self.screens.settle();
            // Settings a hand edit of project.json changed while the
            // game played (physics, audio) are allowed now.
            hot_reload_ops.applyHeld(self);
            // Stop is the end of an epoch: the next Play starts at frame 0
            // for EVERYONE. Without this, a recording numbered from the
            // Record press and an agent injecting at an absolute frame
            // disagree about which frame is which, and a replay of that
            // recording lands its input somewhere else entirely
            // (docs/TESTING.md -> "Frame numbering"). The event ring's
            // `seq` is deliberately not reset: it is what tells a reader
            // the ring wrapped, and it stays monotonic for the session.
            harness_ops.resetHarness(self);
            lost_pad_ops.runEnded(self);
            join_ops.runEnded(self);
            controller_ops.runEnded(self);
            replay_watch.end(self);
            // The run is over, and any network request of its game that
            // waited for the person with it (`net_ops.gameNetwork`).
            self.agent_run = false;
            self.net_ask = null;
            if (self.net_live) |live| live.run_ended = true;
        },
    }
}

/// **Whose run this is**, decided as play begins: a play that begins inside
/// a call the mailbox runs is the agent's (every call from another thread
/// is, `Session.agentOps`), so its game asks the person before it opens
/// the network (`Session.agent_run`, `net_ops.gameNetwork`). The person's
/// Play button, `zigame run` and a packaged game call `ops()` directly.
fn beginRun(self: *Session) void {
    self.runs +%= 1;
    // "Reset on Play": the error count starts here.
    self.log_mark = log_buffer.mark();
    self.log_mark_cause = .play;
    self.agent_run = self.mailbox.running() != null;
    self.net_ask = null;
    // What was said before the run, such as a variable set while the game
    // was stopped, is where it starts and not something that happens in it.
    self.bus.clear();
    const behaves = behaviour.of(self.project.manifest());
    self.actions.from_components = behaves.clients_act_at_once;
    self.bus.hears_written = behaves.hear_script_variables;
    self.bus.tells_day = behaves.day_events;
    self.effects.events_play = behaves.animations_play_effects;
    if (self.audio) |sound| sound.ends_once = behaves.sounds_end_once;
    self.window_has_scale = behaves.slow_motion_in_window;
    self.even_look = behaves.even_mouse_look;
    procgen_ops.tellSky(self);
    // A snapshot that was loaded has its origin where a game had moved it.
    if (self.play_start_override == null) procgen_ops.noteFilesOrigin(self);
    // Whose own controls and options count.
    player_ops.beginPlay(self);
    // A local match's seats: picked on the join screen, or dealt.
    join_ops.beginPlay(self);
}

fn takeSnapshot(self: *Session) api.Error!void {
    const json = try serialization.worldToJson(self.allocator, &self.world, &self.registry);
    if (self.snapshot) |old| self.allocator.free(old);
    self.snapshot = json;
    self.elapsed = 0;
    self.clock_ahead = 0;
    // Which scenes are loaded and who belongs to which: the scene
    // JSON holds registered components only, so this travels beside it.
    dropSceneSetSnapshot(self);
    self.scene_set_snapshot = try scene_set_mod.capture(self.allocator, &self.scene_set, &self.world);
    if (self.scene_path) |path| self.snapshot_scene_path = try self.allocator.dupe(u8, path);
    screen_ops.beginPlay(self);
    noteStartVariables(self);
    if (components.quests_mod.owner(&self.world)) |owner| keepStartQuests(self, owner);
}

/// The game's variables as their scene has them, and the entity they are on.
pub const StartVariables = struct { owner: world_mod.Entity, table: components.Variables };

/// Keep the variables of the scene that has just come up, by Play or as a
/// level: a save from before the game had one leaves it with this value
/// (`save.Options.start`), whatever was played before the load. A table that
/// is known stays as it was noted.
fn noteStartVariables(self: *Session) void {
    const owner = components.variables_mod.owner(&self.world) orelse {
        self.start_variables = null;
        return;
    };
    if (self.start_variables) |known| if (known.owner == owner) return;
    self.start_variables = .{ .owner = owner, .table = self.world.getComponent(owner, components.Variables).?.* };
}

/// The game's quests as their scene has them, and the entity they are on.
pub const StartQuests = struct { owner: world_mod.Entity, table: components.Quests };

/// **What a level brought or took is what the game starts with now**: its variables, and
/// its quests, for a save from before the game had one of them (`save.Options`).
pub fn noteStartOfLevel(self: *Session) void {
    noteStartVariables(self);
    const owner = components.quests_mod.owner(&self.world);
    if (self.start_quests) |known| if (known.owner == owner) return;
    self.start_quests = null;
    // The table of a quest that a script started is in no scene.
    if (owner) |entity| if (self.world.hasComponent(entity, scene_set_mod.SceneMember)) keepStartQuests(self, entity);
}

fn keepStartQuests(self: *Session, owner: world_mod.Entity) void {
    self.start_quests = .{ .owner = owner, .table = self.world.getComponent(owner, components.Quests).?.* };
}

/// Let go of what Play kept for Stop: another scene is open, or the run that
/// kept it is taken back (`gameflow_ops.goBack`).
pub fn dropSnapshot(self: *Session) void {
    if (self.snapshot) |json| self.allocator.free(json);
    self.snapshot = null;
    dropSceneSetSnapshot(self);
}

/// Forget what Play kept of the loaded scenes, of the open scene's path, of
/// the variables and of the quests.
pub fn dropSceneSetSnapshot(self: *Session) void {
    self.start_variables = null;
    self.start_quests = null;
    if (self.scene_set_snapshot) |*captured| captured.deinit(self.allocator);
    self.scene_set_snapshot = null;
    if (self.snapshot_scene_path) |path| self.allocator.free(path);
    self.snapshot_scene_path = null;
}

fn restoreSnapshot(self: *Session) api.Error!void {
    const json = self.snapshot orelse {
        // It went with a level that a rollback match loaded on a wrong guess.
        const path = self.scene_path orelse return;
        self.ops().loadScene(path) catch |err| log.err("stop: {s} did not load again ({s}): what is open is the game as it stood", .{ path, @errorName(err) });
        return;
    };
    var fresh = World.init(self.allocator);
    errdefer fresh.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(self.allocator, &fresh, &self.registry, json, &diag) catch |err| return Session.mapLoadError(err, &diag);
    self.world.deinit();
    self.world = fresh;
    procgen_ops.tellSky(self);
    self.allocator.free(json);
    self.snapshot = null;
    // The scenes as they were at Play: a level a door loaded is gone,
    // a level it unloaded is back, and the base has its old name.
    if (self.scene_set_snapshot) |*captured| try scene_set_mod.restore(captured, &self.scene_set, &self.world);
    if (self.snapshot_scene_path) |path| {
        const copy = try self.allocator.dupe(u8, path);
        if (self.scene_path) |old| self.allocator.free(old);
        self.scene_path = copy;
    }
    dropSceneSetSnapshot(self);
    // The crowds as they were at Play: their starting units, from the
    // same seed, so the digest after Stop is the digest before Play.
    crowd_ops.sync(self);
    cloth_ops.syncStopped(self);
    effect_ops.syncStopped(self, true);
    screen_ops.endPlay(self);
}

/// The `getPlayState` op: `Session.ops()` calls it through the vtable.
pub fn opGetPlayState(ctx: *anyopaque) api.PlayState {
    return from(ctx).play_state;
}

/// The `step` op: `Session.ops()` calls it through the vtable.
pub fn opStep(ctx: *anyopaque, frames: u32) api.Error!void {
    const self = from(ctx);
    if (self.play_state == .stopped) {
        try takeSnapshot(self);
        beginPlayChanges(self);
        beginRun(self);
        self.play_state = .paused;
    }
    // `pause_on_error` stops a long step on the frame that failed, the
    // same frame a playing game would have paused on.
    const trips = self.error_trips;
    var remaining = frames;
    while (remaining > 0) : (remaining -= 1) {
        tick_ops.tickSystems(self, Session.fixed_dt);
        if (self.error_trips != trips) break;
    }
}

/// The `setTimeControls` op: `Session.ops()` calls it through the vtable.
pub fn opSetTimeControls(ctx: *anyopaque, request: api.TimeControlsRequest) api.Error!void {
    const self = from(ctx);
    if (request.scale) |scale| {
        if (!time_controls.validScale(scale)) return fail("set_time_controls", "scale must be between 0.05 and 8 (1 is real time, 0.25 quarter speed)", error.InvalidField);
    }
    if (request.scale) |scale| {
        if (scale != self.time_scale) log.info("time scale {d}x", .{scale});
        self.time_scale = scale;
    }
    if (request.pause_on_error) |on| {
        if (on != self.pause_on_error) log.info("pause on error {s}", .{if (on) "on" else "off"});
        self.pause_on_error = on;
    }
}

/// **Play from here** (docs/TESTING.md -> "Time controls"). The view is
/// resolved first, so a bad bookmark changes nothing; then a real Stop if
/// the game is running, a real Play — whose snapshot is the scene as it
/// is, camera included — and only THEN the active camera is moved. That
/// order is the whole mechanism: the override lives in the played world,
/// and Stop restores the snapshot, so the scene's camera comes back
/// without anyone remembering where it was. A scene with no camera gets a
/// temporary one, made after the snapshot and so gone at Stop too. The
/// camera's lens (fov, projection, orthographic size) stays the game's:
/// only its place and its aim are the editor's.
pub fn opPlayFromHere(ctx: *anyopaque, request: api.PlayFromHereRequest) api.Error!void {
    const self = from(ctx);
    const pose: api.CameraPose = if (request.bookmark) |key| blk: {
        const saved = editor_settings.bookmarksOf(self.project.manifest().editor);
        const bookmark = saved.find(key) orelse return fail("play_from_here: no camera bookmark called", key, error.NotFound);
        break :blk ops_mod.poseOf(bookmark);
    } else if (request.pose) |given| given else self.host_view orelse
        return fail("play_from_here", "this session has no editor camera: name a saved camera view (camera) or give position and look_at", error.NotSupported);
    // Checked before anything stops: a view that cannot be one is the
    // caller's mistake, and it must not cost them the game they had running.
    if (time_controls.poseTransform(pose, math.vec3_one) == null) return fail("play_from_here", "the view needs finite numbers, a direction to look in and an up that is not along it", error.InvalidField);
    if (self.play_state != .stopped) try opSetPlayState(ctx, .stopped);
    try opSetPlayState(ctx, .playing);
    const camera = self.activeCamera() orelse blk: {
        const made = self.world.createEntity() catch return error.OutOfMemory;
        self.world.setName(made, "Play from here") catch return error.OutOfMemory;
        self.world.setComponent(made, components.CameraComponent, .{
            .mode = if (pose.orthographic) .orthographic else .perspective,
            .ortho_size = pose.ortho_size,
        }) catch return error.OutOfMemory;
        break :blk made;
    };
    const scale = world_matrices.transformOf(&self.world, camera).scale;
    const wanted = time_controls.poseTransform(pose, scale).?;
    const local = world_matrices.localOf(&self.world, camera, wanted);
    self.world.setComponent(camera, components.Transform, local) catch return error.OutOfMemory;
    self.play_from_here_count +%= 1;
    log.info("playing from the editor's view: {s} at ({d:.2}, {d:.2}, {d:.2})", .{ self.world.getName(camera) orelse "the camera", pose.position[0], pose.position[1], pose.position[2] });
}

/// **Restart from the last checkpoint** (docs/TESTING.md -> "Time
/// controls"). Git is READ, never written: the open scene's text at `HEAD`
/// — the commit the last checkpoint made — is loaded into a fresh world
/// exactly as a scene load would load the file, and played. Whatever the
/// live world gained since (an agent's `set_component` with no
/// checkpoint, a `save_scene` nobody committed) is not in that text and
/// so is gone from the world; the file on disk is left as it is. The text
/// is read before anything stops, so a project with no history keeps the
/// game it had running.
pub fn opRestartFromCheckpoint(ctx: *anyopaque) api.Error!void {
    const self = from(ctx);
    const open_scene = self.scene_path orelse return fail("restart_from_checkpoint", "no scene is open", error.NotFound);
    // `loadSceneText` replaces `scene_path`; keep our own copy of the name.
    const path = try self.allocator.dupe(u8, open_scene);
    defer self.allocator.free(path);
    var history = history_ops.openHistory(self) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("restart_from_checkpoint", "this project has no git history to restart from", error.NotSupported),
    };
    defer history.deinit();
    const text = (history.fileAt(self.allocator, "HEAD", path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("restart_from_checkpoint: git could not read the last checkpoint", @errorName(err), error.IoFailed),
    }) orelse return fail("restart_from_checkpoint: the last checkpoint has no", path, error.NotFound);
    defer self.allocator.free(text);

    if (self.play_state != .stopped) try opSetPlayState(ctx, .stopped);
    var diag = serialization.Diag{};
    scene_file_ops.loadSceneText(self, path, text, &diag) catch |err| {
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: error: {s} (as the last checkpoint has it; the world stays)", .{ path, detail });
        return scene_file_ops.classifySceneFileError(err);
    };
    self.event_log.recordFmt(.scene_load, null, "", "{{\"path\":{f},\"entities\":{d},\"from\":\"checkpoint\"}}", .{ std.json.fmt(path, .{}), self.world.entityCount() });
    try opSetPlayState(ctx, .playing);
    log.info("restarted {s} from the last checkpoint ({d} entities)", .{ path, self.world.entityCount() });
}

//
// The list is written by the EDITOR (the drawer's fields and the gizmo's
// drags, through `play_changes.record`) — a script's own writes are the
// game, not a person's tuning, and the agent's `set_component` during play
// is not recorded either. These three ops are the only readers.

/// The `listPlayChanges` op: `Session.ops()` calls it through the vtable.
pub fn opListPlayChanges(ctx: *anyopaque, allocator: Allocator) api.Error!api.PlayChangeList {
    const self = from(ctx);
    const entries = self.play_changes.slice();
    const changes = try allocator.alloc(api.PlayChange, entries.len);
    var filled: usize = 0;
    errdefer {
        for (changes[0..filled]) |change| {
            allocator.free(change.name);
            allocator.free(change.component);
            allocator.free(change.fields_json);
        }
        allocator.free(changes);
    }
    for (entries) |*entry| {
        const alive = self.world.isAlive(entry.entity);
        const name = try allocator.dupe(u8, if (alive) self.world.getName(entry.entity) orelse "" else "");
        errdefer allocator.free(name);
        const component = try allocator.dupe(u8, entry.componentName());
        errdefer allocator.free(component);
        const fields_json = try allocator.dupe(u8, entry.json());
        changes[filled] = .{
            .entity = entry.entity,
            .name = name,
            .component = component,
            .kind = switch (entry.kind) {
                .set => .set,
                .remove => .remove,
            },
            .fields_json = fields_json,
        };
        filled += 1;
    }
    return .{
        .playing = self.play_state != .stopped,
        .overflowed = self.play_changes.overflowed,
        .changes = changes,
    };
}

/// **Keep**: every recorded change, in the order it was made, through the
/// same `setComponent` / `removeComponent` the drawer and the gizmo used,
/// then ONE checkpoint — `.direct_edit`, because the values are a person's
/// own (a Keep the agent makes on their behalf re-applies THEIR tuning).
/// A change whose entity or component is gone is skipped, not fatal: the
/// running game may have destroyed it, and the rest still count.
pub fn opKeepPlayChanges(ctx: *anyopaque, allocator: Allocator) api.Error!api.KeptPlayChanges {
    const self = from(ctx);
    if (self.play_state != .stopped) {
        return fail("keep_play_changes", "the scene is playing; Stop restores the world first", error.PlayInProgress);
    }
    var kept: u32 = 0;
    var skipped: u32 = 0;
    for (self.play_changes.slice()) |*edit| {
        const outcome = switch (edit.kind) {
            .set => entity_ops.opSetComponent(self, .{
                .entity = edit.entity,
                .component = edit.componentName(),
                .fields_json = edit.json(),
            }),
            // The drawer's `×` while playing: take it off the edit-mode
            // world too, or Keep would put back a component the person
            // deliberately deleted.
            .remove => entity_ops.opRemoveComponent(self, edit.entity, edit.componentName()),
        };
        outcome catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("keep {s} on {d}: {s}", .{ edit.componentName(), edit.entity, @errorName(err) });
                skipped += 1;
                continue;
            },
        };
        kept += 1;
    }
    self.play_changes.clear();

    const summary = try std.fmt.allocPrint(allocator, "Kept {d} play-mode change{s}", .{ kept, if (kept == 1) "" else "s" });
    errdefer allocator.free(summary);
    if (kept == 0) {
        return .{ .kept = 0, .skipped = skipped, .summary = summary, .commit = try allocator.dupe(u8, ""), .files_changed = 0 };
    }
    const result = checkpoint_ops.opCheckpoint(self, allocator, .{ .summary = summary, .kind = .direct_edit }) catch |err| {
        // The world has the values; only the commit is missing (a project
        // with no git, say). Said, not thrown: the caller still has to
        // tell the person what landed.
        return .{
            .kept = kept,
            .skipped = skipped,
            .summary = summary,
            .commit = try allocator.dupe(u8, ""),
            .files_changed = 0,
            .checkpoint_error = err,
        };
    };
    log.info("kept {d} play-mode change{s}", .{ kept, if (kept == 1) "" else "s" });
    return .{
        .kept = kept,
        .skipped = skipped,
        .summary = summary,
        .commit = result.commit,
        .files_changed = result.files_changed,
    };
}

/// **Discard**: forget the list. The world is already what Stop restored.
pub fn opDiscardPlayChanges(ctx: *anyopaque) api.Error!u32 {
    const self = from(ctx);
    const count: u32 = @intCast(self.play_changes.count());
    self.play_changes.clear();
    if (count > 0) log.info("discarded {d} play-mode change{s}", .{ count, if (count == 1) "" else "s" });
    return count;
}

/// A fresh play session: last session's list is not this one's, and the
/// edits about to be made are made in the scene that is open now.
fn beginPlayChanges(self: *Session) void {
    self.play_changes.clear();
    self.play_changes.scene = play_changes_mod.sceneKey(self.scene_path);
}

/// Free a `list_play_changes` answer.
pub fn freePlayChanges(allocator: Allocator, list: api.PlayChangeList) void {
    for (list.changes) |change| {
        allocator.free(change.name);
        allocator.free(change.component);
        allocator.free(change.fields_json);
    }
    allocator.free(list.changes);
}

/// Free a `keep_play_changes` answer.
pub fn freeKeptPlayChanges(allocator: Allocator, kept: api.KeptPlayChanges) void {
    allocator.free(kept.summary);
    allocator.free(kept.commit);
}
