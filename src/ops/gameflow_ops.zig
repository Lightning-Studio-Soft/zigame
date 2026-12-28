//! **From a prototype to a finished game: levels, progress and the player's
//! options** (docs/PROJECT_FORMAT.md -> "Levels and progression", docs/UI.md
//! -> "The level select").
//!
//! The Session's half of three things a finished game has and a one-room
//! prototype does not:
//!
//!  - **levels in an order**: the start scene's `Levels` list (a component, so
//!    the drawer, `set_component`, `check` and `rename_scene` know it), each
//!    level a scene loaded UNDER the start scene. `start_level`,
//!    `complete_level` and `leave_level` — reaction rows, `zigame.levels.*`,
//!    and the `start_level` tool — are requests performed after the frame,
//!    like a scene load;
//!  - **progress that survives quitting**: which levels the player completed,
//!    with the best time and the best score, in `progress.json` beside the
//!    saves (`save/progress.zig`): `saves/` under a project somebody works on,
//!    the per-user data directory for a packaged game;
//!  - **the player's options**: each bus's volume as a share of the mix the
//!    game was made with, and full screen or not, in the same file, applied
//!    when the game starts (`applyPlayerSettings`).
//!
//! The progress is never part of the world: Stop does not undo it, the state
//! digest never sees it, and a play test or a replay plays from a scratch copy
//! that is never read from or written to disk (`beginScratch`), so a test
//! that completes a level does not unlock it for the person running the tests.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const quest_ops = @import("quest_ops.zig");
const play_ops = @import("play_ops.zig");
const player_ops = @import("player_ops.zig");
const prompt_ops = @import("prompt_ops.zig");
const scene_ops = @import("scene_ops.zig");
const settings_page_ops = @import("settings_page_ops.zig");
const components = @import("../components/mod.zig");
const reactions = @import("../components/reactions.zig");
const levels_mod = @import("../components/levels.zig");
const variables = @import("../components/variables.zig");
const progress_mod = @import("../save/progress.zig");
const newer_file = @import("../project/newer_file.zig");
const scene_set = @import("../scene/scene_set.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const audio_buses = @import("../audio/buses.zig");
const scripting = @import("../scripting/scripting.zig");
const ui = @import("../ui/mod.zig");
const motion_ops = @import("motion_ops.zig");
const language_ops = @import("language_ops.zig");
const setting_mod = @import("../components/setting.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const credits_assets = @import("../assets/credits.zig");
const log = @import("../util/log.zig").scoped(.gameflow);

const Session = ops_mod.Session;
const Entity = @import("../ecs/world.zig").Entity;
const Allocator = std.mem.Allocator;
const Progress = progress_mod.Progress;
const LevelRequest = reactions.LevelRequest;

/// How many level changes wait for the end of the frame at once: a button's,
/// a row's and a script's in the same frame, with room to spare.
pub const max_pending: usize = 4;

/// **What the Session keeps about the game's flow.**
pub const State = struct {
    /// The level being played, by its index in the `Levels` list.
    current: ?u8 = null,
    /// Its scene, kept apart from the list so it is unloaded even when the
    /// list changed under it.
    scene: [scene_set.max_path_len + 1]u8 = @splat(0),
    scene_len: u8 = 0,
    /// Seconds of play in the level being played. A frame a menu froze does
    /// not count: a pause is not part of anyone's time.
    time: f64 = 0,
    /// The level was completed; its time stands still.
    finished: bool = false,
    /// What the last completion changed, for a complete screen.
    last: progress_mod.Completion = .{},
    /// The player's progress and options, read from disk the first time it
    /// is needed (`progressOf`).
    progress: Progress = .{},
    loaded: bool = false,
    /// Never read from or written to disk: a play test's, a replay's.
    scratch: bool = false,
    /// The log has said that the file is a newer zigame's, and left as it is.
    said_newer: bool = false,
    /// The game only runs to be looked at (`screen_check`): what it saves goes nowhere,
    /// and no save is deleted.
    only_looks: bool = false,
    /// Moves whenever something a level select or a setting shows changed.
    revision: u32 = 1,
    /// Moves whenever the player's full-screen choice changed: a host that
    /// can switch follows it (`wantsFullscreen`).
    display_revision: u32 = 0,
    /// A volume moved by a knob that is still held is not in the file yet.
    has_moved: bool = false,
    /// Requests made this frame, performed after it.
    pending: [max_pending]LevelRequest = @splat(.{}),
    pending_count: u8 = 0,

    /// The level being played's scene ("" for none).
    pub fn currentScene(self: *const State) []const u8 {
        if (self.current == null) return "";
        return self.scene[0..self.scene_len];
    }
};

// ─── Requests ──────────────────────────────────────────────────────────────

/// Remember a level change a row, a button or a script asked for; it is
/// performed at the end of the frame (`endFrame`).
pub fn queue(session: *Session, request: LevelRequest) void {
    const state = &session.gameflow;
    if (state.pending_count >= max_pending) {
        log.warn("more than {d} level changes in one frame; one dropped", .{max_pending});
        return;
    }
    state.pending[state.pending_count] = request;
    state.pending_count += 1;
}

/// **The end of a frame**: the level's clock moves (unless a menu froze the
/// world or the level is already won), then every level change the frame
/// asked for is made, in order. The clock runs with no level started too: a
/// level the editor's Play opened directly (a `SubScenes` row, a level file
/// played on its own) is adopted with the time it has been played
/// (`adoptLoaded`).
pub fn endFrame(session: *Session, dt: f32, world_frozen: bool) void {
    const state = &session.gameflow;
    if (!state.finished and !world_frozen) state.time += dt;
    if (state.pending_count == 0) return;
    var requests: [max_pending]LevelRequest = undefined;
    const count = state.pending_count;
    @memcpy(requests[0..count], state.pending[0..count]);
    state.pending_count = 0;
    for (requests[0..count]) |*request| perform(session, request);
}

fn perform(session: *Session, request: *const LevelRequest) void {
    switch (request.verb) {
        .start => _ = startLevel(session, request.getTarget()) catch {},
        .complete => completeLevel(session) catch {},
        .leave => leaveLevel(session) catch {},
    }
}

/// **A new world, or a Stop**: nothing is being played any more. The
/// progress stays — it is the player's, not the world's.
pub fn reset(session: *Session) void {
    const state = &session.gameflow;
    state.current = null;
    state.scene_len = 0;
    state.time = 0;
    state.finished = false;
    state.last = .{};
    state.pending_count = 0;
    state.revision +%= 1;
}

// ─── Going back a few ticks ────────────────────────────────────────────────

/// **Where a game is among its scenes and levels**, as the save of a match that
/// can go back keeps it (`net/state_snapshot.zig`): which scenes are loaded
/// (whose each entity is stands in the world) and where their files are counted
/// from, the one the game last started in, the level being played and its
/// clock. Not the progress: that is the player's, whatever becomes of the tick.
pub const Moment = struct {
    scenes: scene_set.SceneSet,
    /// `Session.scene_path`, a copy.
    path: ?[]u8,
    /// Whether the game runs, which a scene that replaces the others ends until it is started again.
    play_state: api.PlayState,
    /// Which run it is: one that begins after a load keeps that scene for Stop.
    run: @FieldType(Session, "runs"),
    files_origin: floating_origin.Place,
    started: @FieldType(Session, "started_scene"),
    started_len: usize,
    current: ?u8,
    scene: @FieldType(State, "scene"),
    scene_len: u8,
    time: f64,
    finished: bool,
    last: progress_mod.Completion,

    pub fn of(allocator: Allocator, session: *const Session) error{OutOfMemory}!Moment {
        const state = &session.gameflow;
        return .{
            .scenes = session.scene_set,
            .path = if (session.scene_path) |path| try allocator.dupe(u8, path) else null,
            .play_state = session.play_state,
            .run = session.runs,
            .files_origin = session.procgen.files_origin,
            .started = session.started_scene,
            .started_len = session.started_scene_len,
            .current = state.current,
            .scene = state.scene,
            .scene_len = state.scene_len,
            .time = state.time,
            .finished = state.finished,
            .last = state.last,
        };
    }

    pub fn deinit(self: *Moment, allocator: Allocator) void {
        if (self.path) |path| allocator.free(path);
        self.* = undefined;
    }
};

/// Put the session back to `moment`, once its world is.
pub fn goBack(session: *Session, moment: *const Moment) error{OutOfMemory}!void {
    session.scene_set = moment.scenes;
    if (moment.path) |path| try session.rememberScenePath(path);
    // A load that is taken back ended nothing: the next tick goes on, where it would have begun a run
    // (and forgotten what this one had said). A run that has begun since goes on too.
    if (session.play_state == .stopped) session.play_state = moment.play_state;
    // But what it kept for Stop is of the scene that was never loaded.
    if (session.runs != moment.run) play_ops.dropSnapshot(session);
    session.procgen.files_origin = moment.files_origin;
    session.started_scene = moment.started;
    session.started_scene_len = moment.started_len;
    const state = &session.gameflow;
    if (!std.meta.eql(state.current, moment.current) or state.finished != moment.finished) state.revision +%= 1;
    state.current = moment.current;
    state.scene = moment.scene;
    state.scene_len = moment.scene_len;
    state.time = moment.time;
    state.finished = moment.finished;
    state.last = moment.last;
    state.pending_count = 0;
}

// ─── The progress file ─────────────────────────────────────────────────────

/// `<save folder>/progress.json` (caller frees), through the saves' door:
/// refused when `saves/` or the file is a symbolic link (`save_ops.saveFilePath`).
pub fn progressPath(session: *Session, allocator: Allocator) api.Error![]u8 {
    return @import("save_ops.zig").saveFilePath(session, allocator, progress_mod.file_name);
}

/// **The player's progress**, read from disk the first time it is asked for.
/// A missing file is a first launch; one that does not read is one warning
/// and nothing earned (it is replaced the next time something is). One a newer
/// zigame wrote is nothing earned too, and stays as it is: what is earned now
/// is kept in memory (`leavesNewer`).
pub fn progressOf(session: *Session) *Progress {
    const state = &session.gameflow;
    if (state.loaded or state.scratch) return &state.progress;
    state.loaded = true;
    state.progress = .{};
    const path = progressPath(session, session.allocator) catch return &state.progress;
    defer session.allocator.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(session.io, path, session.allocator, .limited(progress_mod.max_bytes)) catch |err| {
        if (err != error.FileNotFound) log.warn("{s}: not read ({s}); the player starts with nothing earned", .{ progress_mod.file_name, @errorName(err) });
        return &state.progress;
    };
    defer session.allocator.free(text);
    state.progress = progress_mod.parse(session.allocator, text) catch |err| blk: {
        if (!leavesNewer(session, path)) log.warn("{s}: not read ({s}); the player starts with nothing earned", .{ progress_mod.file_name, @errorName(err) });
        break :blk .{};
    };
    return &state.progress;
}

/// Whether a newer zigame wrote the progress at `path`. Then one line of the
/// log says so, once for as long as the game is open.
fn leavesNewer(session: *Session, path: []const u8) bool {
    var words: [newer_file.max_words]u8 = undefined;
    const why = newer_file.why(session.allocator, session.io, .progress, path, &words) orelse return false;
    if (!session.gameflow.said_newer) log.warn("{s} is left as it is, and what the player does now is forgotten when the game closes: {s}", .{ progress_mod.file_name, why });
    session.gameflow.said_newer = true;
    return true;
}

/// Write the progress back (never for a scratch copy).
pub fn writeProgress(session: *Session) void {
    const state = &session.gameflow;
    state.revision +%= 1;
    if (state.scratch) return;
    const path = progressPath(session, session.allocator) catch |err| {
        log.warn("progress not written ({s})", .{@errorName(err)});
        return;
    };
    defer session.allocator.free(path);
    if (leavesNewer(session, path)) return;
    const text = progress_mod.write(session.allocator, &state.progress) catch return;
    defer session.allocator.free(text);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(session.io, dir) catch {};
    cwd.writeFile(session.io, .{ .sub_path = path, .data = text }) catch |err| {
        log.warn("progress not written ({s})", .{@errorName(err)});
    };
}

/// What `beginScratch` put aside, for `endScratch` to put back.
pub const Kept = struct {
    progress: Progress,
    loaded: bool,
    scratch: bool,
    /// Whether the players' own settings were a run's already.
    settings: bool,
};

/// **Play from nothing, and keep nothing**: a play test or a replay starts
/// with no level completed and no option chosen, and what it earns is
/// forgotten. The player's own progress is put back by `endScratch`.
pub fn beginScratch(session: *Session) Kept {
    const state = &session.gameflow;
    const kept = Kept{ .progress = state.progress, .loaded = state.loaded, .scratch = state.scratch, .settings = player_ops.beginScratch(session) };
    state.progress = .{};
    state.scratch = true;
    state.revision +%= 1;
    return kept;
}

/// Put back what `beginScratch` set aside.
pub fn endScratch(session: *Session, kept: Kept) void {
    const state = &session.gameflow;
    state.progress = kept.progress;
    state.loaded = kept.loaded;
    state.scratch = kept.scratch;
    state.revision +%= 1;
    player_ops.endScratch(session, kept.settings);
}

// ─── The levels ────────────────────────────────────────────────────────────

/// The game's level list (the start scene's) and the entity it is on.
fn listOf(session: *Session) ?struct { list: *const components.Levels, owner: Entity } {
    const owner = levels_mod.owner(&session.world) orelse return null;
    const list = session.world.getComponent(owner, components.Levels) orelse return null;
    return .{ .list = list, .owner = owner };
}

/// Whether level `index` may be started: every level for `all`; for
/// `in_order` the first, one the player completed, and one whose previous
/// level they completed.
pub fn isUnlocked(list: *const components.Levels, progress: *const Progress, index: usize) bool {
    if (list.unlock == .all) return true;
    if (index == 0) return true;
    const rows = list.rows();
    if (index >= rows.len) return false;
    if (progress.completed(rows[index].getScene())) return true;
    return progress.completed(rows[index - 1].getScene());
}

/// **Continue**: the first level that is open and not yet completed — and the
/// first level once every one of them is.
pub fn continueIndex(list: *const components.Levels, progress: *const Progress) ?usize {
    const rows = list.rows();
    if (rows.len == 0) return null;
    for (rows, 0..) |*row, index| {
        if (progress.completed(row.getScene())) continue;
        if (isUnlocked(list, progress, index)) return index;
    }
    return 0;
}

/// What a target resolves to.
const Resolved = union(enum) {
    level: usize,
    /// `next` from the last level: there is none — back to the menu.
    past_last,
    none,
};

/// **A level that is being played though nobody started it** — the editor's
/// Play on the start scene with its first level under it, a play test's
/// `t.load` — becomes the level being played: the first level of the list
/// that is loaded under the start scene. Nothing when one is current already
/// or none is loaded.
fn adoptLoaded(session: *Session, list: *const components.Levels) void {
    const state = &session.gameflow;
    if (state.current != null) return;
    for (list.rows(), 0..) |*row, index| {
        const loaded = session.scene_set.indexOf(row.getScene()) orelse continue;
        if (loaded == 0) continue;
        const scene = row.getScene();
        state.current = @intCast(index);
        @memcpy(state.scene[0..scene.len], scene);
        state.scene_len = @intCast(scene.len);
        state.finished = false;
        return;
    }
}

fn resolve(session: *Session, list: *const components.Levels, target: []const u8) Resolved {
    const state = &session.gameflow;
    if (target.len != 0) adoptLoaded(session, list);
    const progress = progressOf(session);
    if (std.mem.eql(u8, target, "next")) {
        const current = state.current orelse return if (continueIndex(list, progress)) |index| .{ .level = index } else .none;
        if (current + 1 < list.rows().len) return .{ .level = current + 1 };
        return .past_last;
    }
    if (std.mem.eql(u8, target, "current") or std.mem.eql(u8, target, "restart")) {
        if (state.current) |current| return .{ .level = current };
        return if (continueIndex(list, progress)) |index| .{ .level = index } else .none;
    }
    if (target.len == 0) return if (continueIndex(list, progress)) |index| .{ .level = index } else .none;
    return if (list.find(target)) |index| .{ .level = index } else .none;
}

/// **Start a level** (`start_level`): every level of the list that is loaded
/// goes, the one asked for comes in under the start scene, the menus come
/// down and the HUD goes up, the clock starts at 0 and `level_started` is
/// emitted. `next` from the last level is `leave_level`. Answers the level's
/// index.
pub fn startLevel(session: *Session, target: []const u8) api.Error!usize {
    const found = listOf(session) orelse return failWith("start_level", "this game has no Levels list (put one on the start scene's Game entity)", error.NotFound);
    // Copied: unloading and loading below can move the component's store.
    const list = found.list.*;
    const owner = found.owner;
    const index = switch (resolve(session, &list, target)) {
        .level => |index| index,
        .past_last => {
            try leaveLevel(session);
            return list.rows().len;
        },
        .none => {
            log.warn("start_level: no level \"{s}\" (a name, a number from 1, next, current, or empty to continue)", .{target});
            return error.NotFound;
        },
    };
    if (!isUnlocked(&list, progressOf(session), index)) {
        log.warn("start_level: \"{s}\" is locked (complete \"{s}\" first)", .{ list.rows()[index].getName(), list.rows()[index - 1].getName() });
        return error.InvalidField;
    }
    const row = list.rows()[index];
    unloadLevels(session, &list);
    _ = scene_ops.loadAdditive(session, row.getScene()) catch |err| {
        log.err("start_level: {s} did not load ({s})", .{ row.getScene(), @errorName(err) });
        return err;
    };
    const state = &session.gameflow;
    state.current = @intCast(index);
    const scene = row.getScene();
    @memcpy(state.scene[0..scene.len], scene);
    state.scene_len = @intCast(scene.len);
    state.time = 0;
    state.finished = false;
    state.last = .{};
    state.revision +%= 1;

    // The screens follow: every menu down, the HUD up.
    hideCapturingScreens(session);
    showListed(session, list.getHudScreen());

    var event = components.GameEvent{ .kind = .custom, .source = owner, .number = @floatFromInt(index + 1) };
    event.setName(levels_mod.started_event);
    session.bus.emitNextFrame(event);
    session.event_log.recordFmt(.level, owner, session.world.getName(owner) orelse "", "{{\"action\":\"start\",\"level\":{d},\"name\":{f},\"scene\":{f}}}", .{
        index + 1,
        std.json.fmt(row.getName(), .{}),
        std.json.fmt(scene, .{}),
    });
    log.info("level {d} started: {s} ({s})", .{ index + 1, row.getName(), scene });
    return index;
}

/// **The level being played is won** (`complete_level`): the progress records
/// it — completed, the time if it is the best, the score variable's value if
/// it is the highest — and is written; `level_completed` (and after the last
/// level `game_completed`) is emitted; the complete screen comes up. A second
/// completion of the same run is nothing.
pub fn completeLevel(session: *Session) api.Error!void {
    const state = &session.gameflow;
    const found = listOf(session) orelse return failWith("complete_level", "this game has no Levels list", error.NotFound);
    adoptLoaded(session, found.list);
    const index = state.current orelse return failWith("complete_level", "no level is being played (start_level first)", error.NotFound);
    if (state.finished) return;
    const list = found.list.*;
    const owner = found.owner;
    state.finished = true;
    const scene = state.currentScene();
    const score_name = list.getScoreVariable();
    const score: ?f64 = if (score_name.len == 0) null else variables.getNumber(&session.world, score_name);
    const progress = progressOf(session);
    state.last = progress.recordCompletion(scene, state.time, score) orelse .{};
    writeProgress(session);

    const rows = list.rows();
    const name = if (index < rows.len) rows[index].getName() else "";
    const last_level = index + 1 >= rows.len;
    var event = components.GameEvent{ .kind = .custom, .source = owner, .number = @floatFromInt(@as(usize, index) + 1) };
    event.setName(levels_mod.completed_event);
    session.bus.emitNextFrame(event);
    if (last_level) {
        var finished = components.GameEvent{ .kind = .custom, .source = owner, .number = @floatFromInt(@as(usize, index) + 1) };
        finished.setName(levels_mod.game_completed_event);
        session.bus.emitNextFrame(finished);
    }
    session.event_log.recordFmt(.level, owner, session.world.getName(owner) orelse "", "{{\"action\":\"complete\",\"level\":{d},\"name\":{f},\"time\":{d:.3},\"score\":{f},\"first\":{f},\"best_time\":{f},\"best_score\":{f},\"last\":{f}}}", .{
        @as(usize, index) + 1,
        std.json.fmt(name, .{}),
        state.time,
        std.json.fmt(score, .{}),
        std.json.fmt(state.last.first, .{}),
        std.json.fmt(state.last.best_time, .{}),
        std.json.fmt(state.last.best_score, .{}),
        std.json.fmt(last_level, .{}),
    });
    log.info("level {d} complete: {s} in {d:.2} s{s}", .{ @as(usize, index) + 1, name, state.time, if (state.last.best_time) " (best)" else "" });
    showListed(session, list.screenAfter(index));
}

/// **Back to the menu** (`leave_level`): the level goes, the start scene comes
/// back as it opens (its `SubScenes` again), every screen comes down and the
/// menu screen goes up.
pub fn leaveLevel(session: *Session) api.Error!void {
    const found = listOf(session) orelse return failWith("leave_level", "this game has no Levels list", error.NotFound);
    const list = found.list.*;
    const owner = found.owner;
    const state = &session.gameflow;
    const was = state.current;
    unloadLevels(session, &list);
    // The start scene as the game opened it: a level it shows behind its
    // title comes back too.
    scene_ops.loadSubScenes(session);
    state.current = null;
    state.scene_len = 0;
    state.time = 0;
    state.finished = false;
    state.revision +%= 1;

    while (session.screens.shown().len > 0) {
        const name = session.screens.top().?.name();
        var copy: [64]u8 = undefined;
        const length = @min(name.len, copy.len);
        @memcpy(copy[0..length], name[0..length]);
        if (!session.hideScreenNamed(copy[0..length])) break;
    }
    showListed(session, list.getMenuScreen());
    session.event_log.recordFmt(.level, owner, session.world.getName(owner) orelse "", "{{\"action\":\"leave\",\"level\":{?d}}}", .{if (was) |index| @as(usize, index) + 1 else null});
}

/// Unload every scene of the list that is loaded (never the base).
fn unloadLevels(session: *Session, list: *const components.Levels) void {
    for (list.rows()) |*row| {
        const index = session.scene_set.indexOf(row.getScene()) orelse continue;
        if (index == 0) continue;
        var path: [scene_set.max_path_len + 1]u8 = undefined;
        const scene = row.getScene();
        @memcpy(path[0..scene.len], scene);
        scene_ops.unload(session, path[0..scene.len]) catch |err| {
            log.warn("{s} not unloaded ({s})", .{ scene, @errorName(err) });
        };
    }
    // The level being played, if the list no longer names it.
    const state = &session.gameflow;
    if (state.current != null and state.scene_len != 0) {
        const scene = state.scene[0..state.scene_len];
        if (session.scene_set.indexOf(scene)) |index| {
            if (index != 0) scene_ops.unload(session, scene) catch {};
        }
    }
}

/// Take down every shown screen that takes input (the menus), keeping the
/// overlays (a HUD).
fn hideCapturingScreens(session: *Session) void {
    var names: [8][64]u8 = undefined;
    var lengths: [8]usize = undefined;
    var count: usize = 0;
    for (session.screens.shown()) |instance| {
        if (!instance.captures_input or count == names.len) continue;
        const name = instance.name();
        const length = @min(name.len, names[count].len);
        @memcpy(names[count][0..length], name[0..length]);
        lengths[count] = length;
        count += 1;
    }
    for (0..count) |index| _ = session.hideScreenNamed(names[index][0..lengths[index]]);
}

/// Show a screen the scene's `Screens` list has; a name it does not have (or
/// none) is skipped without a word — `check` says so once, not every frame.
fn showListed(session: *Session, name: []const u8) void {
    if (name.len == 0) return;
    const listed = components.screens_mod.find(&session.world) orelse return;
    if (listed.find(name) == null) return;
    if (session.screens.isShown(name)) return;
    session.showScreenNamed(name, false) catch |err| {
        log.warn("screen \"{s}\" not shown ({s})", .{ name, @errorName(err) });
    };
}

/// **`ui_back` on a menu opened over another menu** (options over the title
/// or the pause menu, the level select, the credits): the front one goes,
/// and the one behind it has the input again. A menu with nothing behind it
/// that takes input (the title, game over) stays — there is nowhere to go
/// back to. Answers whether one went.
pub fn backOutOfMenu(session: *Session) bool {
    const front = session.screens.front() orelse return false;
    var behind = false;
    for (session.screens.shown()) |instance| {
        if (instance == front) continue;
        if (instance.captures_input) behind = true;
    }
    if (!behind) return false;
    var name: [64]u8 = undefined;
    const length = @min(front.name().len, name.len);
    @memcpy(name[0..length], front.name()[0..length]);
    return @import("screen_ops.zig").hideOwn(session, name[0..length]);
}

fn failWith(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.warn(what ++ ": {s}", .{detail});
    return mapped;
}

// ─── The player's options ──────────────────────────────────────────────────

/// A bus's volume as the project starts it (`project.json` → `audio.buses`).
fn startingGain(session: *Session, bus: []const u8) ?f32 {
    const table = audio_buses.fromSettings(session.project.manifest().audio orelse .{}) catch audio_buses.Table.init();
    if (!table.knows(bus)) return null;
    return table.volumeOf(bus);
}

/// Put a bus at the player's share of where the project starts it.
fn applyVolume(session: *Session, bus: []const u8, share: f32) void {
    const sound = session.audio orelse return;
    const start = startingGain(session, bus) orelse return;
    _ = sound.chooseBusVolume(bus, start * share);
}

/// **The game starts with the player's options**: every volume they set, and
/// (for a host that can) their full-screen choice. Called by `startGame`.
pub fn applyPlayerSettings(session: *Session) void {
    const progress = progressOf(session);
    for (progress.volumeList()) |*entry| applyVolume(session, entry.getBus(), entry.level);
    session.gameflow.display_revision +%= 1;
}

/// The player's share of a bus, 0 … 1 (1 until they move it).
pub fn volumeShare(session: *Session, bus: []const u8) f32 {
    return progressOf(session).volume(bus);
}

/// **The player moved a volume**: the mixer follows at once and the choice
/// is written to their progress. False for a bus the project does not have.
pub fn setVolume(session: *Session, bus: []const u8, share: f32) bool {
    if (startingGain(session, bus) == null) return false;
    const progress = progressOf(session);
    if (!progress.setVolume(bus, share)) return false;
    applyVolume(session, bus, progress.volume(bus));
    writeProgress(session);
    return true;
}

/// The same while the player still holds the knob: heard at once, and written when they
/// have let go (`writeMoved`).
pub fn moveVolume(session: *Session, bus: []const u8, share: f32) bool {
    if (startingGain(session, bus) == null) return false;
    const progress = progressOf(session);
    if (!progress.setVolume(bus, share)) return false;
    applyVolume(session, bus, progress.volume(bus));
    session.gameflow.has_moved = true;
    return true;
}

/// Write what `moveVolume` changed.
pub fn writeMoved(session: *Session) void {
    if (!session.gameflow.has_moved) return;
    session.gameflow.has_moved = false;
    writeProgress(session);
}

/// Full screen as the player chose it, else as the project's window says.
pub fn fullscreen(session: *Session) bool {
    if (progressOf(session).fullscreen) |chosen| return chosen;
    const window = session.project.manifest().window orelse return false;
    return window.fullscreen;
}

/// **A window that follows the player's full-screen choice** — at the game's
/// start and whenever it changes (the options screen). A host that has a
/// window keeps one and calls `follow` once a frame with what switching
/// means for it; `zigame run` and a packaged game switch their SDL window.
pub const DisplayFollower = struct {
    seen: u32 = 0,

    /// Switch when the choice moved since the last call; answers whether it
    /// did. `apply` is called with the choice.
    pub fn follow(self: *DisplayFollower, session: *Session, ctx: *anyopaque, apply: *const fn (ctx: *anyopaque, fullscreen: bool) void) bool {
        if (session.gameflow.display_revision == self.seen) return false;
        self.seen = session.gameflow.display_revision;
        apply(ctx, fullscreen(session));
        return true;
    }
};

/// **The player chose full screen or a window**: written to their progress,
/// and a host that can switch follows (`display_revision`).
pub fn setFullscreen(session: *Session, on: bool) void {
    progressOf(session).fullscreen = on;
    session.gameflow.display_revision +%= 1;
    writeProgress(session);
}

/// **How the game is drawn for its player**: the project's rendering defaults
/// with the player's own choices over them. What a host that shows the game to
/// a player hands the renderer; a screenshot and a test take the project's
/// alone (`manifest().rendering`), whoever played before them.
pub fn renderingSettings(session: *Session) rendering_settings.Settings {
    var settings = session.project.manifest().rendering orelse rendering_settings.Settings{};
    const progress = progressOf(session);
    if (progress.render_scale == null and progress.frame_rate == null) return settings;
    var resolution = settings.resolution orelse rendering_settings.Resolution{};
    if (progress.frame_rate) |rate| resolution.frame_rate = rate;
    if (progress.render_scale) |chosen| {
        const limits = resolution.limits();
        resolution.scale = std.math.clamp(chosen, limits[0], limits[1]);
        // A rate is held below what they chose, never above.
        resolution.max_scale = resolution.scale;
        resolution.min_scale = @min(resolution.min_scale, resolution.scale);
        if (resolution.quality == .auto and resolution.frame_rate > 0) {
            // The player's percentage is a fixed picture, even on a device
            // that previously measured too slow for it.
            resolution.min_scale = resolution.scale;
            resolution.frame_rate = 0;
            resolution.quality = if (resolution.scale >= 1) .standard else if (resolution.scale >= 0.8) .balanced else if (resolution.scale >= 0.5) .low else .minimum;
        }
    }
    // Every pixel and no rate to hold, in a game that asks for neither: what
    // they chose is the game as it is.
    if (settings.resolution == null and resolution.scale == 1 and resolution.frame_rate == 0) return settings;
    settings.resolution = resolution;
    return settings;
}

/// The least and the most the player may choose for the render scale.
fn renderScaleLimits(session: *Session) [2]f32 {
    const settings = session.project.manifest().rendering orelse rendering_settings.Settings{};
    return (settings.resolution orelse rendering_settings.Resolution{}).limits();
}

// In an adaptive game the last stop on a ten-step slider is Auto. Keep the
// full manual range, including a fixed 100%, on the rest of the slider.
const manual_end: f32 = 0.9;

/// Whether the scale slider has an Auto stop beyond its fixed range.
pub fn adaptivePicture(session: *Session) bool {
    const settings = session.project.manifest().rendering orelse return false;
    const resolution = settings.resolution orelse return false;
    return resolution.quality == .auto and frameRate(session) > 0;
}

fn automaticPicture(session: *Session) bool {
    return adaptivePicture(session) and progressOf(session).render_scale == null;
}

/// The render scale the player has: their own, else the project's.
pub fn renderScale(session: *Session) f32 {
    const settings = renderingSettings(session);
    return if (settings.resolution) |resolution| resolution.scale else 1;
}

/// **The player moved the render scale**: the next frame is drawn at it, and
/// the choice is written to their progress.
pub fn setRenderScale(session: *Session, scale: f32) void {
    const limits = renderScaleLimits(session);
    progressOf(session).render_scale = std.math.clamp(scale, limits[0], limits[1]);
    writeProgress(session);
}

/// A key or pad moves between neighbouring stops. Nothing between the
/// largest fixed size and Auto has a position the binding can read back.
pub fn pictureStep(session: *Session, now: f32, step: f32, direction: i8) f32 {
    if (now > manual_end) return if (direction < 0) manual_end else 1;
    if (now == manual_end and direction > 0) return 1;
    // Even in a very narrow range, a step must change the stored scale
    // after rounding to the nearest stop and back to a float.
    const limits = renderScaleLimits(session);
    if (limits[0] == limits[1]) return manual_end;
    const smallest = 2 * std.math.floatEps(f32) * limits[1] / (limits[1] - limits[0]);
    const by = if (step > 0) @max(step, smallest) else 0.1;
    return ui.setting_rows.changed(.{ .step = direction }, now, by, 0, manual_end);
}

/// The same by how far it is from the least to the most, 0 … 1, as `bindingNumber` reads it:
/// what a slider bound to it gives. Seen at once, and written when the player has let go
/// (`writeMoved`).
pub fn moveRenderScale(session: *Session, along: f32) bool {
    if (!std.math.isFinite(along)) return false;
    const limits = renderScaleLimits(session);
    const adaptive = adaptivePicture(session);
    const end: f32 = if (adaptive) manual_end else 1;
    const fraction = std.math.clamp(along / end, 0, 1);
    progressOf(session).render_scale = if (adaptive and along >= 0.999)
        null
    else if (adaptive and fraction >= 1)
        limits[1]
    else
        limits[0] + fraction * (limits[1] - limits[0]);
    session.gameflow.has_moved = true;
    return true;
}

/// The target the player chose, else the project's. A fixed size suspends
/// Auto in the renderer but leaves the player's target in the options.
pub fn frameRate(session: *Session) f32 {
    if (progressOf(session).frame_rate) |chosen| return chosen;
    const settings = session.project.manifest().rendering orelse return 0;
    return if (settings.resolution) |resolution| resolution.frame_rate else 0;
}

/// **The player chose a frame rate** (0: none): the next frame is drawn for it,
/// and the choice is written to their progress.
pub fn setFrameRate(session: *Session, rate: f32) void {
    progressOf(session).frame_rate = rate;
    writeProgress(session);
}

/// The same from a widget bound to it. False for a number that is no rate: neither 0 nor one
/// that can be held.
pub fn chooseFrameRate(session: *Session, rate: f32) bool {
    const Resolution = rendering_settings.Resolution;
    if (rate != 0 and !(rate >= Resolution.least_rate and rate <= Resolution.most_rate)) return false;
    setFrameRate(session, rate);
    return true;
}

// ─── What a widget shows: `{level.*}` ───────────────────────────────────────

/// The names a `Text` or a `Button` may bind besides the game's variables
/// (docs/UI.md -> "Bindings"), and the player's options: `{setting.fullscreen}`
/// and `{setting.volume.<bus>}` for every bus.
pub const binding_names = ui.bindings.host_names;
pub const isBindingName = ui.bindings.isHostName;

/// **The text `{level.<x>}`, `{setting.<x>}`, `{quest.<x>}` or `{action:<x>}` shows**,
/// written into `buffer`; null for a name that is none of them. Nothing playing reads as empty;
/// a volume and the render scale read `70%`, the switch `On` or `Off`, the frame rate
/// `60` or `Off`.
pub fn bindingValue(session: *Session, name: []const u8, buffer: []u8) ?[]const u8 {
    if (std.mem.eql(u8, name, ui.bindings.still_name)) return if (motion_ops.isStill(session)) "On" else "Off";
    if (language_ops.wordsOf(session, name, buffer)) |words| return words;
    if (prompt_ops.value(session, name, buffer)) |pictures| return pictures;
    if (std.mem.startsWith(u8, name, "setting.")) {
        const kind = setting_mod.kindOf(name["setting.".len..]) orelse return null;
        return switch (kind) {
            .fullscreen => if (fullscreen(session)) "On" else "Off",
            .volume => |bus| percent(buffer, volumeShare(session, bus)),
            .render_scale => if (automaticPicture(session)) "Auto" else percent(buffer, renderScale(session)),
            .frame_rate => if (frameRate(session) > 0) std.fmt.bufPrint(buffer, "{d}", .{frameRate(session)}) catch "" else "Off",
        };
    }
    if (std.mem.startsWith(u8, name, "ask.")) return @import("question_ops.zig").wordsOf(session, name["ask.".len..]);
    if (std.mem.startsWith(u8, name, "drag.")) return @import("carry_ops.zig").wordsOf(session, name["drag.".len..], buffer);
    if (!std.mem.startsWith(u8, name, "level.")) return quest_ops.bindingText(session, name, buffer);
    const known = for (binding_names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) break true;
    } else false;
    if (!known) return null;
    const found = listOf(session) orelse return "";
    const list = found.list;
    const rows = list.rows();
    const key = name["level.".len..];
    if (std.mem.eql(u8, key, "count")) return std.fmt.bufPrint(buffer, "{d}", .{rows.len}) catch "";
    const state = &session.gameflow;
    const index: usize = state.current orelse return "";
    if (index >= rows.len) return "";
    const row = &rows[index];
    if (std.mem.eql(u8, key, "name")) return copyInto(buffer, row.getName());
    if (std.mem.eql(u8, key, "number")) return std.fmt.bufPrint(buffer, "{d}", .{index + 1}) catch "";
    if (std.mem.eql(u8, key, "time")) return progress_mod.formatTime(buffer, state.time);
    if (std.mem.eql(u8, key, "next")) return if (index + 1 < rows.len) copyInto(buffer, rows[index + 1].getName()) else "";
    const record = progressOf(session).level(row.getScene());
    if (std.mem.eql(u8, key, "best_time")) {
        const best = if (record) |found_record| found_record.best_time else null;
        return if (best) |seconds| progress_mod.formatTime(buffer, seconds) else "-";
    }
    if (std.mem.eql(u8, key, "best_score")) {
        const best = if (record) |found_record| found_record.best_score else null;
        const value = best orelse return "-";
        var writer: std.Io.Writer = .fixed(buffer);
        variables.formatNumber(&writer, value) catch return "";
        return writer.buffered();
    }
    return "";
}

fn percent(buffer: []u8, share: f32) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}%", .{@as(u32, @round(share * 100))}) catch "";
}

fn copyInto(buffer: []u8, text: []const u8) []const u8 {
    const length = @min(text.len, buffer.len);
    @memcpy(buffer[0..length], text[0..length]);
    return buffer[0..length];
}

/// **The number `{setting.<x>}` reads** for a `Bar`: a volume's share 0 … 1,
/// how far the render scale is from the least to the most it may be, 0 … 1,
/// the switch 1 or 0, the frame rate itself. A quest's is how much of it is done.
/// Null for any other name.
pub fn bindingNumber(session: *Session, name: []const u8) ?f64 {
    if (std.mem.eql(u8, name, ui.bindings.still_name)) return if (motion_ops.isStill(session)) 1 else 0;
    if (!std.mem.startsWith(u8, name, "setting.")) return quest_ops.bindingNumber(session, name);
    const kind = setting_mod.kindOf(name["setting.".len..]) orelse return null;
    return switch (kind) {
        .fullscreen => if (fullscreen(session)) 1 else 0,
        .volume => |bus| volumeShare(session, bus),
        .render_scale => along: {
            if (automaticPicture(session)) break :along 1;
            const limits = renderScaleLimits(session);
            const share: f32 = if (limits[1] > limits[0]) (renderScale(session) - limits[0]) / (limits[1] - limits[0]) else 1;
            break :along if (adaptivePicture(session)) share * manual_end else share;
        },
        .frame_rate => frameRate(session),
    };
}

/// `bindingValue` as the bindings pass takes it (`ui.bindings.Sources.extra`).
pub fn bindingSource(session: *Session) @import("../ui/bindings.zig").Extra {
    return .{ .ctx = session, .lookup = lookupBinding, .number = lookupNumber };
}

fn lookupNumber(ctx: *anyopaque, name: []const u8) ?f64 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return bindingNumber(session, name);
}

// ─── The widgets a shown screen is filled in with ──────────────────────────

/// **Fill a shown screen's level selects, settings and credits**: the level
/// select from the `Levels` list and the progress whenever either changed
/// (`State.revision`), a setting's widgets and the credits' lines once per
/// shown screen. Free when nothing changed: a walk over three stores.
pub fn refreshWidgets(session: *Session, instance: *ui.Instance) void {
    const world = &instance.world;
    if (ui.level_select.needsRefresh(world, session.gameflow.revision)) refreshLevelSelect(session, instance);
    if (ui.setting_rows.needsBuild(world)) ui.setting_rows.build(world) catch |err| {
        log.warn("settings not shown ({s})", .{@errorName(err)});
    };
    if (ui.credits_rows.needsBuild(world)) buildCredits(session, instance);
    settings_page_ops.refresh(session, instance);
}

fn refreshLevelSelect(session: *Session, instance: *ui.Instance) void {
    var levels: [levels_mod.capacity]ui.level_select.Level = undefined;
    var count: usize = 0;
    if (listOf(session)) |found| {
        const progress = progressOf(session);
        for (found.list.rows(), 0..) |*row, index| {
            const record = progress.level(row.getScene());
            levels[count] = .{
                .name = row.getName(),
                .scene = row.getScene(),
                .locked = !isUnlocked(found.list, progress, index),
                .completed = if (record) |known| known.completed else false,
                .best_time = if (record) |known| known.best_time else null,
                .best_score = if (record) |known| known.best_score else null,
            };
            count += 1;
        }
    }
    instance.setFocus(ui.level_select.refresh(&instance.world, .{
        .levels = levels[0..count],
        .revision = session.gameflow.revision,
        .strings = &session.strings,
    }, instance.focus) catch |err| {
        log.warn("levels not shown ({s})", .{@errorName(err)});
        return;
    });
}

fn buildCredits(session: *Session, instance: *ui.Instance) void {
    var diag = credits_assets.Diag{};
    var credits = credits_assets.read(session.allocator, &session.project, &diag) catch |err| {
        log.warn("{s}: {s}; the credits screen lists nothing", .{ credits_assets.file_name, if (err == error.OutOfMemory) "out of memory" else diag.message() });
        ui.credits_rows.build(&instance.world, &.{}, &session.strings) catch {};
        return;
    };
    defer credits.deinit();
    var records: [32]ui.credits_rows.Record = undefined;
    var count: usize = 0;
    for (credits.entries.items) |entry| {
        if (count == records.len) break;
        records[count] = .{
            .title = entry.displayTitle(),
            .author = entry.author,
            .license = entry.license,
            .source = entry.source,
            .attribution = entry.attribution,
        };
        count += 1;
    }
    ui.credits_rows.build(&instance.world, records[0..count], &session.strings) catch |err| {
        log.warn("credits not shown ({s})", .{@errorName(err)});
    };
}

/// **A frame of a front screen's input, before the focus walk**: left and
/// right on a focused setting change it, a click on a bar sets it where
/// the pointer is, accept flips the full-screen switch and goes to the next
/// frame rate. The press is taken out of `input` so the walk does not also
/// act on it.
pub fn settingInput(session: *Session, instance: *ui.Instance, nodes: []const ui.layout.Node, input: *ui.stack.Input) void {
    var focus = instance.focus;
    const found = ui.setting_rows.input(&instance.world, nodes, &focus, input);
    instance.setFocus(focus);
    const adjust = found orelse return;
    const widget = instance.world.getComponent(adjust.widget, components.Setting) orelse return;
    const kind = setting_mod.kindOf(widget.getSetting()) orelse return;
    switch (kind) {
        .fullscreen => setFullscreen(session, !fullscreen(session)),
        .volume => |bus| {
            const share = ui.setting_rows.changed(adjust.change, volumeShare(session, bus), widget.step, 0, 1);
            if (!setVolume(session, bus, share)) log.warn("setting {s}: the project has no bus \"{s}\"", .{ widget.getSetting(), bus });
        },
        .render_scale => {
            if (adaptivePicture(session)) {
                const now: f32 = @floatCast(bindingNumber(session, "setting.render_scale").?);
                const next = switch (adjust.change) {
                    .step => |direction| pictureStep(session, now, widget.step, direction),
                    else => ui.setting_rows.changed(adjust.change, now, widget.step, 0, 1),
                };
                _ = moveRenderScale(session, next);
                writeMoved(session);
                return;
            }
            const limits = renderScaleLimits(session);
            setRenderScale(session, ui.setting_rows.changed(adjust.change, renderScale(session), widget.step, limits[0], limits[1]));
        },
        .frame_rate => setFrameRate(session, ui.setting_rows.frameRateAfter(adjust.change, frameRate(session))),
    }
}

fn lookupBinding(ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return bindingValue(session, name, buffer);
}

// ─── The ops ───────────────────────────────────────────────────────────────

/// `get_progress`: the levels with what the player earned in each, the level
/// being played, and the options they chose — one JSON document (caller
/// frees).
pub fn opGetProgress(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const progress = progressOf(session);
    const state = &session.gameflow;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeReport(session, &jws, progress, state) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn writeReport(session: *Session, jws: *std.json.Stringify, progress: *const Progress, state: *const State) std.json.Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("file");
    try jws.write(if (state.scratch) "" else progress_mod.file_name);
    try jws.objectField("levels");
    try jws.beginArray();
    if (listOf(session)) |found| {
        for (found.list.rows(), 0..) |*row, index| {
            const record = progress.level(row.getScene());
            try jws.beginObject();
            try jws.objectField("number");
            try jws.write(index + 1);
            try jws.objectField("name");
            try jws.write(row.getName());
            try jws.objectField("scene");
            try jws.write(row.getScene());
            try jws.objectField("unlocked");
            try jws.write(isUnlocked(found.list, progress, index));
            try jws.objectField("completed");
            try jws.write(if (record) |known| known.completed else false);
            try jws.objectField("best_time");
            try jws.write(if (record) |known| known.best_time else null);
            try jws.objectField("best_score");
            try jws.write(if (record) |known| known.best_score else null);
            try jws.endObject();
        }
    }
    try jws.endArray();
    try jws.objectField("current");
    try jws.write(if (state.current) |index| @as(?usize, @as(usize, index) + 1) else null);
    try jws.objectField("level_time");
    try jws.write(state.time);
    try jws.objectField("finished");
    try jws.write(state.finished);
    try jws.objectField("volume");
    try jws.beginObject();
    for (progress.volumeList()) |*entry| {
        try jws.objectField(entry.getBus());
        try jws.write(entry.level);
    }
    try jws.endObject();
    try jws.objectField("fullscreen");
    try jws.write(progress.fullscreen);
    try jws.objectField("render_scale");
    try jws.write(progress.render_scale);
    try jws.objectField("frame_rate");
    try jws.write(progress.frame_rate);
    try jws.endObject();
}

/// `reset_progress`: forget every level completed and every option chosen —
/// the file goes — so the game plays as it does on a first launch.
pub fn opResetProgress(ctx: *anyopaque) api.Error!void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const state = &session.gameflow;
    state.progress = .{};
    state.loaded = true;
    state.revision +%= 1;
    state.display_revision +%= 1;
    @import("window_ops.zig").forget(session);
    if (state.scratch) return;
    const path = try progressPath(session, session.allocator);
    defer session.allocator.free(path);
    std.Io.Dir.cwd().deleteFile(session.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return failWith("reset_progress", @errorName(err), error.IoFailed),
    };
    // The mixer back where the project starts it.
    if (session.audio) |sound| {
        const table = audio_buses.fromSettings(session.project.manifest().audio orelse .{}) catch audio_buses.Table.init();
        _ = sound.chooseBusVolume(audio_buses.master_name, table.master);
        for (table.all()) |*bus| _ = sound.chooseBusVolume(bus.getName(), bus.volume);
    }
    log.info("progress reset: every level and option forgotten", .{});
}

/// `start_level`: start a level now, exactly as a `start_level` row does at
/// the end of a frame.
pub fn opStartLevel(ctx: *anyopaque, target: []const u8) api.Error!void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    _ = try startLevel(session, target);
}

// ─── The play tests' view (`t.start_game`, `t.screen`, `t.level`, `t.progress`) ─

const test_runner = @import("../harness/test_runner.zig");

/// `t.start_game()`: what `zigame run` does at launch.
pub fn hostStartGame(ctx: *anyopaque) anyerror!void {
    try fromHook(ctx).startGame();
}

/// `t.screen(name)`: the focused widget's name when it is up, null when not.
pub fn hostScreen(ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8 {
    const session = fromHook(ctx);
    const instance = session.screens.find(name) orelse return null;
    const focus = instance.world.getName(instance.focus) orelse return buffer[0..0];
    return copyInto(buffer, focus);
}

/// `t.level()`: the level being played.
pub fn hostLevel(ctx: *anyopaque) ?test_runner.LevelState {
    const session = fromHook(ctx);
    const index = session.gameflow.current orelse return null;
    const found = listOf(session) orelse return null;
    const rows = found.list.rows();
    return .{
        .number = @as(u32, index) + 1,
        .name = if (index < rows.len) rows[index].getName() else "",
        .time = session.gameflow.time,
        .finished = session.gameflow.finished,
    };
}

/// `t.progress()`: the `get_progress` document.
pub fn hostProgressJson(ctx: *anyopaque, allocator: Allocator) anyerror![]u8 {
    return opGetProgress(ctx, allocator);
}

/// **Between two play-test cases**: a scratch copy starts from nothing again,
/// so no case inherits what the one before it earned.
pub fn newCase(session: *Session) void {
    if (!session.gameflow.scratch) return;
    session.gameflow.progress = .{};
    session.gameflow.revision +%= 1;
    player_ops.forgetTrial(session);
}

// ─── `zigame.levels.*` ─────────────────────────────────────────────────────

/// What the scripts reach (`scripting.ScriptRuntime.LevelHook`).
pub fn scriptHook(session: *Session) scripting.ScriptRuntime.LevelHook {
    return .{
        .ctx = session,
        .request = scriptRequest,
        .count = scriptCount,
        .level = scriptLevel,
        .current = scriptCurrent,
        .time = scriptTime,
    };
}

fn fromHook(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

fn scriptRequest(ctx: *anyopaque, verb: LevelRequest.Verb, target: []const u8) bool {
    const session = fromHook(ctx);
    if (listOf(session) == null) return false;
    if (session.gameflow.pending_count >= max_pending) return false;
    queue(session, LevelRequest.init(verb, target));
    return true;
}

fn scriptCount(ctx: *anyopaque) usize {
    const session = fromHook(ctx);
    const found = listOf(session) orelse return 0;
    return found.list.rows().len;
}

fn scriptLevel(ctx: *anyopaque, index: usize) ?scripting.ScriptRuntime.LevelInfo {
    const session = fromHook(ctx);
    const found = listOf(session) orelse return null;
    const rows = found.list.rows();
    if (index >= rows.len) return null;
    const progress = progressOf(session);
    const record = progress.level(rows[index].getScene());
    return .{
        .name = rows[index].getName(),
        .scene = rows[index].getScene(),
        .unlocked = isUnlocked(found.list, progress, index),
        .completed = if (record) |known| known.completed else false,
        .best_time = if (record) |known| known.best_time else null,
        .best_score = if (record) |known| known.best_score else null,
    };
}

fn scriptCurrent(ctx: *anyopaque) ?usize {
    const session = fromHook(ctx);
    return if (session.gameflow.current) |index| index else null;
}

fn scriptTime(ctx: *anyopaque) f64 {
    return fromHook(ctx).gameflow.time;
}

test {
    _ = @import("gameflow_ops_tests.zig");
}
