//! **The history ops** (docs/HISTORY.md): the checkpoint list, rollback, named
//! versions, forks, compare and the aside sets over `src/history/`, and the
//! revision the editor's checkpoint strip polls. `Session` wires them into its
//! vtable and keeps `historyRevision` / `noteHistoryChanged` as methods.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const checkpoint_pictures = @import("checkpoint_pictures.zig");
const history_mod = @import("../history/history.zig");
const beginning = @import("../history/beginning.zig");
const manifest_sign = @import("../package/manifest_sign.zig");
const project_mod = @import("../project/project.zig");
const carried_files = @import("../project/carried_files.zig");
const private_files = @import("../project/private_files.zig");
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

// ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────
//
// `src/history/history.zig` is the whole implementation; these are the
// doors onto it. Three rules the module cannot enforce from where it
// sits, and this layer therefore owns:
//
//   1. **A `History` is opened per call** against the session's project
//      root and closed again: holding one open across frames would pin a
//      repository the person may be moving. What it FOUND is kept
//      (`history_location`, plain strings) so the next open is two file
//      accesses rather than a `git rev-parse`.
//   2. **Nothing that rewrites the working tree runs while Play is on**
//      (`error.PlayInProgress`). A rollback replaces files under the running
//      game and the live world would be swapped out mid-frame; the person
//      presses Stop and asks again. Ref-only writes (`save_version`, `fork`)
//      are fine while playing — they touch no file — which is what lets the
//      agent branch before an experiment without interrupting anything.
//   3. **After a write the world is reloaded from disk**, exactly as
//      `undoLastCheckpoint` does it: the scene file is the truth again, so
//      the open scene is re-read (with the watcher's own report suppressed
//      so it does not reload a second time) and every touched file under
//      `assets/` is dropped from the renderer's cache. Scripts need nothing:
//      play is stopped, and Play loads them fresh. Anything else that moved
//      reaches the session through the watcher on the next `pump`.

/// How many times the checkpoint history changed since this session opened
/// (a checkpoint, an undo, a redo, a rollback, a version, a fork, a switch,
/// a restore). **The editor's checkpoint strip polls this** and re-lists
/// when the number differs from the one it drew — no push, no subscription,
/// and it catches a change made through the mailbox from another thread
/// and, once the next `pump` has applied the watcher's report, one made by
/// another PROCESS (the CLI, a terminal agent, plain git).
pub fn historyRevision(self: *const Session) u32 {
    return self.history_changed;
}

/// **This session changed what `history` answers**: bump the revision the
/// strip polls, and tell the watcher the refs as they are now are known —
/// or its next scan would see this very commit and announce it a second
/// time (a second re-list for every checkpoint). A change made by ANOTHER
/// process reaches the revision through the watcher (`onFileChanged`).
pub fn noteHistoryChanged(self: *Session) void {
    self.history_changed +%= 1;
    if (self.watcher) |watcher| watcher.settleGit();
}

/// Open the history of this project. Refuses anything that is not the root
/// of a git repository holding a `project.json` — which is what keeps the
/// engine's own checkout out of reach.
///
/// The repository's location is found once and kept: a later call checks
/// it is still there (`Location.stillThere`, two file accesses) and opens
/// at it without running git. A deleted `.git` or a missing manifest fails
/// that check and the next find names the refusal, exactly as before.
pub fn openHistory(self: *Session) api.HistoryError!history_mod.History {
    if (self.history_location) |*location| {
        if (location.stillThere(self.allocator, self.io)) return history_mod.History.openAt(self.allocator, self.io, location.*);
        location.deinit(self.allocator);
        self.history_location = null;
    }
    const found = try history_mod.Location.find(self.allocator, self.io, self.project.root);
    self.history_location = found;
    return history_mod.History.openAt(self.allocator, self.io, found);
}

/// Refuse a working-tree write while the game runs.
fn requireStopped(self: *Session, comptime what: []const u8) api.HistoryError!void {
    if (self.play_state == .stopped) return;
    log.err(what ++ ": the game is playing, and this rewrites files under it; press Stop first", .{});
    return error.PlayInProgress;
}

/// The open scene is about to be rewritten by git: keep the watcher from
/// reporting the change we are about to make ourselves.
fn expectHistoryWrite(self: *Session, comptime what: []const u8) void {
    const scene = self.scene_path orelse return;
    const watcher = self.watcher orelse return;
    watcher.expectWrite(scene) catch |err| log.warn(what ++ ": self-write not suppressed ({s})", .{@errorName(err)});
}

/// The files on disk are the truth again: bring the session back to them.
/// The `touched` lists are the operation's own (`deleted` / `restored`); a
/// path under `assets/` is dropped from the renderer's cache so the next
/// frame re-imports it.
fn afterHistoryWrite(self: *Session, touched: []const []const []const u8) void {
    noteHistoryChanged(self);
    for (touched) |list| {
        for (list) |path| {
            if (std.mem.startsWith(u8, path, "assets/")) self.onAssetChanged(path, .modified);
        }
    }
    if (self.scene_path) |scene| {
        if (self.watcher) |watcher| watcher.confirmWrite(scene) catch {};
        // A failure is logged by `reloadScene` and keeps the previous world
        // (the target may not have had this scene at all); the write is done.
        self.reloadScene() catch {};
    }
}

/// `dirty = .save_first` turns the working tree into an `edit: …` checkpoint,
/// so the live world has to be on disk first or the person's unsaved edits
/// are not in the commit they just asked for. What that commit took in of
/// `.zigame/`, a rollback would delete from the disk.
fn saveBeforeHistoryWrite(self: *Session, choices: api.RollbackChoices) api.HistoryError!void {
    if (choices.dirty != .save_first) return;
    checkpoint_ops.keepOwnFolderOutOfCommit(self);
    _ = try checkpoint_ops.saveOpenScene(self);
}

/// The `history` op: `Session.ops()` calls it through the vtable.
pub fn opHistory(ctx: *anyopaque, allocator: Allocator, options: api.HistoryOptions) api.HistoryError!api.HistoryLog {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    return subject.list(allocator, options);
}

/// The checkpoint a history begins with. No `agent: ` and no `edit: `, as a new
/// project's first one: taking it back would take every file away, so Undo
/// stops there.
pub const first_checkpoint = "zigame: the project as it was when its history began";

/// What the first checkpoint and all after it leave out: what a new project's
/// `.gitignore` names, the builds of the game, and what may hold a key
/// (`private_files.zig`): a history that is pushed would send it.
const never_the_game = project_mod.gitignore_contents ++ "/" ++ carried_files.build_folder ++ "/\n" ++ linesOf(private_files.settings) ++ private_files.nested_lines ++ private_files.env_lines;
const paths_never_the_game: []const []const u8 = &[_][]const u8{ ".zigame", carried_files.build_folder } ++ private_files.settings ++ private_files.nested_pathspecs;

/// Each of `paths` as a line of a `.gitignore`, at the top of the project alone.
fn linesOf(comptime paths: []const []const u8) []const u8 {
    comptime {
        var lines: []const u8 = "";
        for (paths) |path| lines = lines ++ "/" ++ path ++ "\n";
        return lines;
    }
}

/// The `startHistory` op: `Session.ops()` calls it through the vtable.
///
/// **A project without a history gets one, from what is in its folder now**
/// (docs/HISTORY.md -> "A project without a history"): one that was made while
/// git was not installed. Only when somebody asks for it.
///
/// A repository without a commit counts as none: `git init` by hand leaves one
/// behind. Anything else at `.git` may hold somebody's work and stays as it is: a
/// history that can be read is answered with an empty `commit`, one that cannot
/// with what git said.
///
/// Its three halves here in line; in the editor, git's is off the frame
/// (`history_background.zig`).
pub fn opStartHistory(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.CheckpointResult {
    const self = from(ctx);
    const request = (try planStart(self)) orelse return .{ .commit = allocator.dupe(u8, "") catch return error.OutOfMemory, .files_changed = 0 };
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    beginning.begin(scratch.allocator(), self.io, request) catch |err| return didNotStart(self, err);
    return finishStart(self, allocator);
}

/// What git needs to begin this project's history, whose open scene is written
/// for it; null when there is one. It borrows the project's path.
pub fn planStart(self: *Session) api.HistoryError!?beginning.Request {
    const has_repository = if (openHistory(self)) |opened| there: {
        var subject = opened;
        defer subject.deinit();
        if (!try subject.isUnborn(self.allocator)) return null;
        break :there true;
    } else |err| switch (err) {
        error.NotARepository => false,
        else => return err,
    };
    _ = try checkpoint_ops.saveOpenScene(self);
    checkpoint_ops.keepOwnFolderOut(self) catch |err| {
        log.err("the history did not begin: .zigame/ could not be kept out of it ({s})", .{@errorName(err)});
        return if (err == error.OutOfMemory) error.OutOfMemory else error.GitFailed;
    };
    log.info("the history begins: git takes in every file of the project, which takes a while for gigabytes", .{});
    var scratch: std.heap.ArenaAllocator = .init(self.allocator);
    defer scratch.deinit();
    for (try private_files.leftBehind(scratch.allocator(), self.io, self.project.root, .{})) |found| log.warn("{s}: {f}", .{ found.file, found });
    return .{
        .root = self.project.root,
        .has_repository = has_repository,
        .subject = first_checkpoint,
        .leave_out = never_the_game,
        .never = paths_never_the_game,
        .never_named = private_files.env_pathspecs,
    };
}

/// Git said no, and why is in the log. Somebody else may have begun it.
pub fn didNotStart(self: *Session, err: beginning.Error) api.HistoryError {
    noteHistoryChanged(self);
    return if (err == error.OutOfMemory) error.OutOfMemory else error.GitFailed;
}

/// The history is there: say so to everybody who shows one.
pub fn finishStart(self: *Session, allocator: Allocator) api.HistoryError!api.CheckpointResult {
    self.lua_notes.clear();
    const head = try checkpoint_ops.headShaAndFiles(self, allocator);
    noteHistoryChanged(self);
    const short = history_mod.shortOf(head.sha);
    self.event_log.recordFmt(.checkpoint, null, "", "{{\"commit\":\"{s}\",\"files\":{d}}}", .{ short, head.files_changed });
    log.info("the history begins with {s}: {d} files", .{ short, head.files_changed });
    return .{
        .commit = head.sha,
        .files_changed = head.files_changed,
        .picture = checkpoint_pictures.forCheckpoint(self, head.sha, "", true),
        .kept_out = keptOut(self),
    };
}

/// Which of what may hold a key stayed out. What the project's own `.gitignore`
/// asks for (`!*.*`) did not, or goes in with the next checkpoint.
fn keptOut(self: *Session) private_files.KeptOut {
    var scratch: std.heap.ArenaAllocator = .init(self.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var kept_out: private_files.KeptOut = .{};
    for (private_files.settings, &kept_out.which) |path, *is_there| is_there.* = self.project.exists(path);
    const env_files = private_files.envFiles(arena, self.io, self.project.root) catch return .{};
    kept_out.env_files = env_files.len;
    if (!kept_out.any()) return kept_out;
    const files = (checkpoint_ops.keptFilesIn(self, arena, private_files.settings) catch null) orelse return .{};
    for (private_files.settings, &kept_out.which) |path, *stays_out| {
        if (stays_out.*) stays_out.* = !isTaken(files, path);
    }
    if (env_files.len == 0) return kept_out;
    const env_taken = (checkpoint_ops.keptFilesIn(self, arena, private_files.env_pathspecs) catch null) orelse return .{};
    for (env_files) |path| if (isTaken(env_taken, path)) {
        kept_out.env_files -= 1;
    };
    return kept_out;
}

/// Whether the history takes in the file or folder at `path`, by `files`, which
/// git says it does; in the log then, for a key may be in it.
fn isTaken(files: []const []const u8, path: []const u8) bool {
    for (files) |file| {
        if (!std.mem.startsWith(u8, file, path) or (file.len > path.len and file[path.len] != '/')) continue;
        log.warn("{s}: the project's own .gitignore takes it into the history, and a key may be in it", .{path});
        return true;
    }
    return false;
}

/// The `planRollback` op: `Session.ops()` calls it through the vtable.
pub fn opPlanRollback(ctx: *anyopaque, allocator: Allocator, id: []const u8) api.HistoryError!api.RollbackPlan {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    return subject.planRollback(allocator, id);
}

/// The `rollback` op: `Session.ops()` calls it through the vtable.
pub fn opRollback(ctx: *anyopaque, allocator: Allocator, request: api.RollbackRequest) api.HistoryError!api.RollbackResult {
    const self = from(ctx);
    try requireStopped(self, "rollback");
    var subject = try openHistory(self);
    defer subject.deinit();
    try saveBeforeHistoryWrite(self, request.choices);
    expectHistoryWrite(self, "rollback");
    const update_key: manifest_sign.HeldSecret = try .hold(allocator, self.io, self.project.root);
    defer update_key.putBack();
    const result = try subject.rollback(allocator, request.id, request.choices);
    afterHistoryWrite(self, &.{ result.deleted, result.restored });
    log.info("rollback to {s} \"{s}\": {d} files", .{ history_mod.shortOf(result.target), result.target_caption, result.files_changed });
    return result;
}

/// The `returnToLatest` op: `Session.ops()` calls it through the vtable.
pub fn opReturnToLatest(ctx: *anyopaque, allocator: Allocator, choices: api.RollbackChoices) api.HistoryError!api.RollbackResult {
    const self = from(ctx);
    try requireStopped(self, "return to latest");
    var subject = try openHistory(self);
    defer subject.deinit();
    try saveBeforeHistoryWrite(self, choices);
    expectHistoryWrite(self, "return to latest");
    const update_key: manifest_sign.HeldSecret = try .hold(allocator, self.io, self.project.root);
    defer update_key.putBack();
    const result = try subject.returnToLatest(allocator, choices);
    afterHistoryWrite(self, &.{ result.deleted, result.restored });
    log.info("returned to {s} \"{s}\"", .{ history_mod.shortOf(result.target), result.target_caption });
    return result;
}

/// The `saveVersion` op: `Session.ops()` calls it through the vtable.
pub fn opSaveVersion(ctx: *anyopaque, allocator: Allocator, request: api.SaveVersionRequest) api.HistoryError![]u8 {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    const named = try subject.saveVersion(allocator, request.name, request.at);
    noteHistoryChanged(self);
    return named;
}

/// The `listVersions` op: `Session.ops()` calls it through the vtable.
pub fn opListVersions(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.VersionList {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    return subject.listVersions(allocator);
}

/// The `deleteVersion` op: `Session.ops()` calls it through the vtable.
pub fn opDeleteVersion(ctx: *anyopaque, allocator: Allocator, name: []const u8) api.HistoryError!void {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    try subject.deleteVersion(allocator, name);
    noteHistoryChanged(self);
}

/// The `fork` op: `Session.ops()` calls it through the vtable.
pub fn opFork(ctx: *anyopaque, allocator: Allocator, request: api.ForkRequest) api.HistoryError![]u8 {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    const branched = try subject.fork(allocator, request.name, request.from);
    noteHistoryChanged(self);
    return branched;
}

/// The `listForks` op: `Session.ops()` calls it through the vtable.
pub fn opListForks(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.ForkList {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    return subject.listForks(allocator);
}

/// The `planSwitch` op: `Session.ops()` calls it through the vtable.
pub fn opPlanSwitch(ctx: *anyopaque, allocator: Allocator, name: []const u8) api.HistoryError!api.RollbackPlan {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    return subject.planSwitch(allocator, name);
}

/// The `switchTo` op: `Session.ops()` calls it through the vtable.
pub fn opSwitchTo(ctx: *anyopaque, allocator: Allocator, request: api.SwitchRequest) api.HistoryError!api.SwitchResult {
    const self = from(ctx);
    try requireStopped(self, "switch");
    var subject = try openHistory(self);
    defer subject.deinit();
    try saveBeforeHistoryWrite(self, request.choices);
    expectHistoryWrite(self, "switch");
    const update_key: manifest_sign.HeldSecret = try .hold(allocator, self.io, self.project.root);
    defer update_key.putBack();
    // One that is refused may have saved first, and that stays.
    errdefer noteHistoryChanged(self);
    const result = try subject.switchTo(allocator, request.fork, request.choices);
    afterHistoryWrite(self, &.{ result.deleted, result.restored });
    log.info("switched to {s} at {s} \"{s}\"", .{ result.branch, history_mod.shortOf(result.tip), result.tip_caption });
    return result;
}

/// The `makeMainLine` op: `Session.ops()` calls it through the vtable.
pub fn opMakeMainLine(ctx: *anyopaque, allocator: Allocator, name: []const u8) api.HistoryError!api.MakeMainLineResult {
    const self = from(ctx);
    try requireStopped(self, "make main line");
    var subject = try openHistory(self);
    defer subject.deinit();
    const result = try subject.makeMainLine(allocator, name);
    // The tree does not change (the branch moves onto the tree already
    // checked out), so nothing is reloaded — but the strip has to redraw.
    noteHistoryChanged(self);
    log.info("{s} is the main line now; the old one is kept as {s}", .{ result.main_line, result.kept_as });
    return result;
}

/// The `keepBoth` op: `Session.ops()` calls it through the vtable.
pub fn opKeepBoth(ctx: *anyopaque, allocator: Allocator, name: []const u8) api.HistoryError!api.KeepBothResult {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    return subject.keepBoth(allocator, name);
}

/// The `compare` op: `Session.ops()` calls it through the vtable.
pub fn opCompare(ctx: *anyopaque, allocator: Allocator, request: api.CompareRequest) api.HistoryError!api.Comparison {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    // The session's own registry, so a project whose components the built-in
    // set does not have still diffs its scenes by entity.
    return subject.compare(allocator, request.a, request.b, .{ .registry = &self.registry, .summary_only = request.summary_only });
}

/// The `listAside` op: `Session.ops()` calls it through the vtable.
pub fn opListAside(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.AsideList {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    return subject.listAside(allocator);
}

/// The `restoreAside` op: `Session.ops()` calls it through the vtable.
pub fn opRestoreAside(ctx: *anyopaque, allocator: Allocator, id: []const u8) api.HistoryError!api.RestoreResult {
    const self = from(ctx);
    try requireStopped(self, "restore");
    var subject = try openHistory(self);
    defer subject.deinit();
    expectHistoryWrite(self, "restore");
    const update_key: manifest_sign.HeldSecret = try .hold(allocator, self.io, self.project.root);
    defer update_key.putBack();
    const result = try subject.restoreAside(allocator, id);
    afterHistoryWrite(self, &.{ result.restored, result.overwritten });
    log.info("restored {d} file(s) kept aside as {s}", .{ result.restored.len, id });
    return result;
}

/// The `deleteAside` op: `Session.ops()` calls it through the vtable. No file of the
/// game and no checkpoint changes, so it is done while the game plays too.
pub fn opDeleteAside(ctx: *anyopaque, allocator: Allocator, id: []const u8) api.HistoryError!api.DeletedAside {
    const self = from(ctx);
    var subject = try openHistory(self);
    defer subject.deinit();
    const deleted = try subject.deleteAside(allocator, id);
    self.noteHistoryChanged();
    return deleted;
}
