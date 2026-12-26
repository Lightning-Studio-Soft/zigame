//! **`merge_lane`** (docs/HISTORY.md → "Merging"): the
//! agent merges a lane back by itself, and the person undoes. The git work is
//! `history/merge.zig`; this is the op on the main copy's Session around it:
//!
//! - **a plan writes nothing**, and neither does a merge with a conflict
//!   nobody chose: the answer is the conflicts (file, entity, field, both
//!   values), and the caller asks again with `take` or `choices`;
//! - otherwise the live world is saved first (as `checkpoint` does), the main
//!   copy's unsaved changes to the lane's paths become a checkpoint of their
//!   own (`edit: saved before merging <lane>`), and the merge is ONE commit,
//!   `merge: <lane>: <its last caption>`, which Undo takes back;
//! - the open scene is loaded again from the merged file, and the lane stays
//!   until removed (`lane_rm`).
//!
//! Only the lane's checkpoints are merged: files its folder has not
//! checkpointed are not, and the answer counts them (`lane_unsaved`). A
//! running worker is left running; it never writes the main copy.
//!
//! **Four halves** (`Run`), so the editor runs the git work off the frame
//! (`merge_background.zig`) and everything else in line runs them in a row:
//! `planHalf` (find the lane, plan: git and the scene merges), `saveHalf`
//! (the live world on disk: the Session's thread), `writeHalf` (saved first,
//! the merge commit: git) and `finishHalf` (the session brought back to the
//! files: the Session's thread).
const std = @import("std");
const api = @import("api.zig");
const merge = @import("../history/merge.zig");
const scene_merge = @import("../history/scene_merge.zig");
const git = @import("../history/git.zig");
const lane = @import("../lanes/lane.zig");
const lane_ops = @import("lane_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const serialization = @import("../scene/serialization.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const ops_mod = @import("ops.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Session = ops_mod.Session;
const Watcher = ops_mod.Watcher;
const Change = @import("../project/watcher.zig").Change;
const log = @import("../util/log.zig").scoped(.lanes);

const Allocator = std.mem.Allocator;

/// Why a merge does not start while the game plays.
pub const playing_sentence = "the game is playing, and a merge rewrites files under it; stop it first (a plan, `plan`, is fine)";

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The `mergeLane` op: `Session.ops()` calls it through the vtable. The four
/// halves in a row, on this thread, with the live registry.
pub fn opMergeLane(ctx: *anyopaque, allocator: Allocator, request: api.MergeLaneRequest) api.Error!api.MergeLaneAnswer {
    const session = sessionOf(ctx);
    var run = try Run.init(allocator, request);
    errdefer run.answer.deinit();
    const io = session.io;
    const root = session.project.root;
    try run.planHalf(io, root, &session.registry, session.play_state != .stopped);
    if (run.finished) return run.answer;
    var before = try saveHalf(session, &run);
    defer before.deinit(session.allocator);
    if (run.finished) return run.answer;
    try run.writeHalf(io, root, &session.registry, session.watcher);
    finishHalf(session, &run, &before);
    if (run.madeHistory()) session.noteHistoryChanged();
    return run.answer;
}

/// **One merge from its request to its answer.** Every string lives in the
/// answer's arena; a half that answers sets `finished`.
pub const Run = struct {
    answer: api.MergeLaneAnswer,
    request: api.MergeLaneRequest,
    /// The answer is whole: a refusal, a plan, an open conflict, nothing to
    /// merge, or the merge made. Nothing more runs.
    finished: bool = false,
    /// The lane found by `planHalf`.
    found: lane.Lane = .{ .name = "", .path = "", .branch = "" },
    options: merge.Options = .{ .lane = "", .branch = "" },
    plan: merge.Plan = undefined,
    planned: bool = false,
    /// What `writeHalf` committed.
    applied: merge.Applied = .{},

    /// The request kept as it was, its answer started in `allocator`.
    pub fn init(allocator: Allocator, request: api.MergeLaneRequest) Allocator.Error!Run {
        var answer: api.MergeLaneAnswer = .{ .arena = try api.newArena(allocator), .planned = request.plan };
        errdefer answer.deinit();
        const arena = answer.arena.allocator();
        answer.lane = try arena.dupe(u8, request.name);
        return .{ .answer = answer, .request = try copyRequest(arena, request) };
    }

    fn arenaOf(self: *Run) Allocator {
        return self.answer.arena.allocator();
    }

    fn refuse(self: *Run, sentence: []const u8) void {
        self.answer.refused = sentence;
        self.finished = true;
    }

    /// Whether a checkpoint was made: the merge, or the save before it. The
    /// caller of `finishHalf` says so (`Session.noteHistoryChanged`).
    pub fn madeHistory(self: *const Run) bool {
        return self.answer.saved_first.len > 0 or self.applied.commit.len > 0;
    }

    /// **First half** (git; no Session): find the lane and plan the merge.
    /// `playing` is the game's state when the call came. A plan, or a merge
    /// with an open conflict, is answered here.
    pub fn planHalf(self: *Run, io: std.Io, root: []const u8, registry: ?*const ComponentRegistry, playing: bool) Allocator.Error!void {
        const arena_allocator = self.arenaOf();
        const request = self.request;
        const lanes = lane.list(arena_allocator, io, root) catch |err| return self.refuse(try laneRefusal(err));
        self.found = for (lanes) |one| {
            if (std.mem.eql(u8, one.name, request.name)) break one;
        } else {
            const names = try arena_allocator.alloc([]const u8, lanes.len);
            for (lanes, names) |one, *slot| slot.* = one.name;
            self.answer.names = names;
            return self.refuse(try lane_ops.unknownLaneSentence(arena_allocator, request.name, names));
        };
        if (!request.plan and playing) return self.refuse(playing_sentence);
        if (!self.found.missing) self.answer.lane_unsaved = std.math.lossyCast(u32, lane.unsavedCount(arena_allocator, io, self.found.path) catch 0);

        const items = try arena_allocator.alloc(merge.Choice, request.choices.len);
        for (request.choices, items) |choice, *slot| slot.* = .{ .item = choice.item, .take = sideOf(choice.take) };
        self.options = .{
            .lane = self.found.name,
            .branch = self.found.branch,
            .choices = .{ .all = if (request.take) |take| sideOf(take) else null, .items = items },
            .files = request.files,
            .entities = request.entities,
            .registry = registry,
        };
        self.plan = merge.plan(arena_allocator, io, root, self.options) catch |err| return self.refuse(planRefusal(err));
        self.planned = true;
        if (request.plan or self.plan.open() > 0) {
            self.answer.saved_first = merge.unsaved(arena_allocator, io, root, &self.plan) catch &.{};
            try describe(arena_allocator, &self.answer, &self.plan);
            self.finished = true;
        }
    }

    /// **Third half** (git; no Session): what the main copy has unsaved in
    /// the lane's paths becomes a checkpoint of its own, then the merge is
    /// one commit. `watcher` takes the merged files as known (any thread).
    pub fn writeHalf(self: *Run, io: std.Io, root: []const u8, registry: ?*const ComponentRegistry, watcher: ?*Watcher) Allocator.Error!void {
        const arena_allocator = self.arenaOf();
        self.options.registry = registry;
        const dirty = merge.unsaved(arena_allocator, io, root, &self.plan) catch |err| return self.refuse(planRefusal(err));
        var again = false;
        if (dirty.len > 0) {
            _ = merge.saveFirst(arena_allocator, io, root, self.found.name, dirty) catch |err| return self.refuse(planRefusal(err));
            self.answer.saved_first = dirty;
            again = true;
        } else if (!try self.headIs(io, root, self.plan.head)) {
            // A checkpoint landed between the plan and now (the editor ran
            // other calls while git planned): plan on top of it.
            again = true;
        }
        if (again) {
            self.plan = merge.plan(arena_allocator, io, root, self.options) catch |err| return self.refuse(planRefusal(err));
            if (self.plan.open() > 0) {
                try describe(arena_allocator, &self.answer, &self.plan);
                self.finished = true;
                return;
            }
        }
        try describe(arena_allocator, &self.answer, &self.plan);
        if (self.plan.changes.len == 0) {
            self.finished = true;
            return;
        }

        self.applied = merge.apply(arena_allocator, io, root, &self.plan) catch |err| return self.refuse(planRefusal(err));
        self.answer.commit = self.applied.commit;
        self.answer.subject = try self.plan.subject(arena_allocator);
        if (self.applied.kept.len > 0) self.answer.notes = try std.mem.concat(arena_allocator, []const u8, &.{ self.answer.notes, &.{self.applied.kept} });
        // The session brings the merged files in itself (`finishHalf`): the
        // watcher, which may have seen some of them land already, takes them
        // as known. A merge that stopped halfway settles nothing, so what it
        // did write is reported like any other change.
        if (watcher) |one| {
            const paths = try arena_allocator.alloc([]const u8, self.plan.changes.len);
            for (self.plan.changes, paths) |change, *path| path.* = change.path;
            one.settleFiles(paths) catch |err| log.warn("merge_lane: the merged files may load twice ({s})", .{@errorName(err)});
        }
    }

    fn headIs(self: *Run, io: std.Io, root: []const u8, expected: []const u8) Allocator.Error!bool {
        var runner: git.Runner = .{ .io = io, .root = root };
        const head = (runner.probe(self.arenaOf(), &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }) catch return true) orelse return true;
        return std.mem.eql(u8, head, expected);
    }
};

/// The open scene as it was written by `saveHalf`: what `finishHalf`
/// compares the world with, to keep an edit made while git worked.
pub const Before = struct {
    text: ?[]u8 = null,

    pub fn deinit(self: *Before, allocator: Allocator) void {
        if (self.text) |text| allocator.free(text);
        self.* = .{};
    }
};

/// **Second half** (the Session's thread): refuse while the game plays, then
/// the live world is the main copy's truth, on disk before git looks, as
/// `checkpoint` does.
pub fn saveHalf(session: *Session, run: *Run) api.Error!Before {
    if (session.play_state != .stopped) {
        run.refuse(playing_sentence);
        return .{};
    }
    _ = try checkpoint_ops.saveOpenScene(session);
    // One scene, one world: what the person changes while git works is
    // merged onto the merged file afterwards (`finishHalf`).
    if (!scene_file_ops.sceneSavesWholeWorld(session) or session.scene_path == null) return .{};
    const text = scene_file_ops.opSceneJson(session, session.allocator) catch return .{};
    return .{ .text = text };
}

/// **Last half** (the Session's thread): the files are the truth again, so
/// bring the session back to them; the history moved.
pub fn finishHalf(session: *Session, run: *Run, before: *const Before) void {
    run.finished = true;
    if (run.applied.commit.len == 0) return;
    applyMerged(session, run) catch log.warn("merge_lane: out of memory; the merged files load when the project is opened again", .{});
    var any_json = false;
    for (run.plan.changes) |change| {
        if (std.mem.endsWith(u8, change.path, ".json")) any_json = true;
    }
    if (any_json and session.scene_path != null) {
        if (!reloadKeepingEdits(session, run, before)) session.reloadScene() catch {};
        run.answer.reloaded = true;
    }
    const commit = run.applied.commit;
    session.event_log.recordFmt(.checkpoint, null, "", "{{\"commit\":\"{s}\",\"files\":{d},\"merge\":{f}}}", .{ commit[0..@min(commit.len, 7)], run.applied.files, std.json.fmt(run.found.name, .{}) });
    log.info("merged lane {s}: {s} ({d} files)", .{ run.found.name, commit[0..@min(commit.len, 7)], run.applied.files });
}

/// Everything the merge brought but the scene: the settings, the fonts, the
/// models, the scripts (`hot_reload_ops.applyWritten`).
fn applyMerged(session: *Session, run: *Run) Allocator.Error!void {
    const arena = run.arenaOf();
    const changes = try arena.alloc(Change, run.plan.changes.len);
    for (run.plan.changes, changes) |change, *slot| slot.* = .{
        .path = try arena.dupe(u8, change.path),
        .kind = switch (change.change) {
            .added => .created,
            .modified => .modified,
            .removed => .deleted,
        },
    };
    hot_reload_ops.applyWritten(session, changes);
}

/// **An edit made while git worked is kept.** The world is compared with
/// what `saveHalf` wrote; when it moved, the person's changes go on top of
/// the merged file (theirs win where both changed a field) and the world is
/// that, unsaved. False: nothing was edited, or the scene cannot be merged
/// by entity, and the caller loads the merged file as it is.
fn reloadKeepingEdits(session: *Session, run: *Run, before: *const Before) bool {
    const saved = before.text orelse return false;
    const path = session.scene_path orelse return false;
    if (session.play_state != .stopped) return false;
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = scene_file_ops.opSceneJson(session, arena) catch return false;
    if (std.mem.eql(u8, now, saved)) return false;
    const merged = session.project.readFile(arena, path, serialization.max_scene_bytes) catch return false;
    const result = scene_merge.merge(arena, &session.registry, saved, now, merged, .{ .path = path, .choices = .{ .all = .lane } }) catch return false;
    const text = result.text orelse {
        log.warn("merge_lane: {s} was edited while {s} merged, and {s}: it is loaded from the merged file", .{ path, run.found.name, result.fallback orelse "it cannot be merged by entity" });
        return false;
    };
    var diag = serialization.Diag{};
    scene_file_ops.loadSceneText(session, path, text, &diag) catch |err| {
        log.warn("merge_lane: the edits made while {s} merged could not be kept ({s})", .{ run.found.name, @errorName(err) });
        return false;
    };
    log.info("merge_lane: the edits made to {s} while {s} merged are kept on top (unsaved)", .{ path, run.found.name });
    return true;
}

/// The request with every string in `arena`: a merge off the frame outlives
/// the call's own memory if its caller goes away.
pub fn copyRequest(arena: Allocator, request: api.MergeLaneRequest) Allocator.Error!api.MergeLaneRequest {
    const choices = try arena.alloc(api.MergeChoice, request.choices.len);
    for (request.choices, choices) |choice, *slot| slot.* = .{ .item = try arena.dupe(u8, choice.item), .take = choice.take };
    return .{
        .name = try arena.dupe(u8, request.name),
        .plan = request.plan,
        .take = request.take,
        .choices = choices,
        .files = try copyList(arena, request.files),
        .entities = try copyList(arena, request.entities),
    };
}

fn copyList(arena: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try arena.alloc([]const u8, list.len);
    for (list, copy) |one, *slot| slot.* = try arena.dupe(u8, one);
    return copy;
}

fn sideOf(side: api.MergeSide) merge.Side {
    return switch (side) {
        .lane => .lane,
        .main => .main,
    };
}

fn apiSide(side: ?merge.Side) ?api.MergeSide {
    const chosen = side orelse return null;
    return switch (chosen) {
        .lane => .lane,
        .main => .main,
    };
}

/// The plan in the answer's words.
fn describe(arena: Allocator, answer: *api.MergeLaneAnswer, merge_plan: *const merge.Plan) Allocator.Error!void {
    answer.lane_tip = merge_plan.tip;
    answer.main_unmoved = merge_plan.main_unmoved;
    answer.left_out = merge_plan.left_out;
    answer.notes = merge_plan.notes;
    if (answer.subject.len == 0 and merge_plan.tip.len > 0) answer.subject = try merge_plan.subject(arena);

    const changes = try arena.alloc(api.MergeChange, merge_plan.changes.len);
    for (merge_plan.changes, changes) |change, *slot| {
        const entities = try arena.alloc(api.MergeEntity, change.entities.len);
        for (change.entities, entities) |entity, *one| one.* = .{ .id = entity.id, .name = entity.name, .change = @tagName(entity.change) };
        slot.* = .{
            .path = change.path,
            .change = @tagName(change.change),
            .how = @tagName(change.how),
            .entities_added = change.entities_added,
            .entities_removed = change.entities_removed,
            .entities_changed = change.entities_changed,
            .entities = entities,
        };
    }
    answer.changes = changes;

    const conflicts = try arena.alloc(api.MergeConflict, merge_plan.conflicts.len);
    for (merge_plan.conflicts, conflicts) |conflict, *slot| slot.* = .{
        .item = conflict.item,
        .path = conflict.path,
        .entity = conflict.entity,
        .name = conflict.name,
        .component = conflict.component,
        .field = conflict.field,
        .base = conflict.base,
        .lane = conflict.lane,
        .main = conflict.main,
        .what = conflict.what,
        .chosen = apiSide(conflict.chosen),
    };
    answer.conflicts = conflicts;

    const renumbered = try arena.alloc(api.MergeRenumbered, merge_plan.renumbered.len);
    for (merge_plan.renumbered, renumbered) |one, *slot| slot.* = .{ .path = one.path, .from = one.from, .to = one.to, .name = one.name };
    answer.renumbered = renumbered;
}

fn planRefusal(err: merge.Error) []const u8 {
    return switch (err) {
        error.NoCheckpoint => "the project has no checkpoint yet",
        error.NoLane => "the lane's branch is gone",
        error.Unrelated => "the lane and the main copy share no checkpoint, so there is nothing to merge against",
        error.OpenConflicts => "a conflict has no choice yet",
        error.GitFailed => "git could not do it (the log says why)",
        error.IoFailed => "a file could not be written (the log says which)",
        error.OutOfMemory => "out of memory",
    };
}

fn laneRefusal(err: lane.Error) Allocator.Error![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.GitFailed => "git could not list the lanes (the log says why)",
        else => "the lanes could not be listed",
    };
}

test {
    _ = @import("../history/merge.zig");
    _ = @import("../history/scene_merge.zig");
    _ = @import("merge_lane_ops_tests.zig");
    _ = @import("merge_files_tests.zig");
}
