//! The `zigame` subcommands for the checkpoint history: `undo`, `redo`, `history`, `start-history`,
//! `rollback`, `version`, `fork`, `aside`. Split out of `commands.zig`, whose `execute` dispatches
//! here; each command opens a `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const history_json = @import("../ops/history_json.zig");
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const edit_trail = @import("../ops/edit_trail.zig");
const headless = @import("../gpu/headless.zig");
const humanSize = @import("../package/bundle.zig").humanSize;
const left_out = @import("../history/left_out.zig");
const written_over = @import("../history/written_over.zig");
const picture_mod = @import("../image/picture.zig");
const private_files = @import("../project/private_files.zig");
const shell_word = @import("../util/shell_word.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const openSession = command_session.openSession;
const openLoaded = command_session.openLoaded;
const describeOpsError = command_session.describeOpsError;
const shortSha = command_session.shortSha;

/// `zigame checkpoint <dir> "<summary>" [--picture ...]`: the `checkpoint` op.
/// No scene is loaded for it: what is on disk is what there is to save.
pub fn runCheckpoint(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const picture = invocation.picture orelse "";
    // A camera needs a GPU; a picture file, or none named, does not start one.
    const from_camera = picture.len > 0 and !picture_mod.isPicturePath(picture);
    var renderer: ?headless.SessionRenderer = if (from_camera) headless.SessionRenderer.init(init.gpa, session.project.root) catch null else null;
    defer if (renderer) |*live| live.deinit();
    if (renderer) |*live| session.setRenderer(live.renderer());

    const result = session.ops().checkpoint(arena, .{ .summary = invocation.rest()[0], .picture = picture }) catch |err|
        return describeOpsError(err, out);
    const why = result.picture.sentence();
    if (from_camera and why.len == 0) {
        session.loadDefaultScene() catch {}; // Said in the log; the picture is then of an empty scene.
        _ = session.pump();
    }
    if (invocation.json) {
        try out.print("{{\"commit\":\"{s}\",\"files_changed\":{d}", .{ result.commit, result.files_changed });
        if (picture.len > 0) try out.print(",\"picture\":{f}", .{std.json.fmt(if (why.len > 0) why else "used", .{})});
        try out.writeAll("}\n");
        return exit_ok;
    }
    if (result.commit.len == 0) {
        try out.writeAll("nothing to save: every change is in a checkpoint already");
        // They are on the disk alone, and nothing else says so here.
        const root = session.project.root;
        var only_here: std.ArrayList([]const u8) = .empty;
        for (left_out.onlyHere(arena, session.io, root, try private_files.envFiles(arena, session.io, root)) catch &.{}) |path| {
            // A `.env` by its whole name is somebody's keys, and belongs in none.
            if (!std.ascii.startsWithIgnoreCase(std.fs.path.basename(path), ".env")) try only_here.append(arena, path);
        }
        if (only_here.items.len > 0) {
            try out.print(", but {s}", .{only_here.items[0]});
            if (only_here.items.len > 1) try out.print(" and {d} more", .{only_here.items.len - 1});
            try out.writeAll(". No checkpoint takes in a new file that is called like a .env, for somebody's keys may be in it. One that is the game's, with no key in it, goes in with `git add -f <file>`");
        }
        try out.writeAll("\n");
    } else {
        try out.print("checkpoint {s}: {d} file(s)\n", .{ shortSha(result.commit), result.files_changed });
    }
    if (why.len > 0) try out.print("picture: {s}\n", .{why});
    return exit_ok;
}

/// `zigame undo`.
pub fn runUndo(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const reloads_before = session.reloads;
    const result = session.undoLastCheckpoint(arena) catch |err| switch (err) {
        error.NotAnAgentCheckpoint => {
            try out.writeAll("zigame: nothing left to undo — every checkpoint back to the first one (or to the last rollback) is already undone; use `zigame rollback` to reach any other state\n");
            return exit_failure;
        },
        error.FileInTheWay => {
            try out.print("zigame: {s}\n", .{checkpoint_ops.in_the_way_of_undo});
            return exit_failure;
        },
        else => |other| return describeOpsError(other, out),
    };
    // The caption first: it is the sentence the person wrote, and it is what the
    // editor's status strip says after "Undid: ".
    try out.print("undid: {s} ({s}, {d} file(s)); the undo is commit {s}\n", .{
        result.caption(),
        result.reverted_sha[0..7],
        result.files_changed,
        result.revert_sha[0..7],
    });
    try reportAside(out, invocation, result.aside.id, result.aside.note);
    if (session.reloads > reloads_before) {
        try out.print("scene reloaded: {s} ({d} entities)\n", .{ session.scene_path.?, session.world.entityCount() });
    } else if (session.scene_path) |scene| {
        try out.print("zigame: {s} was not reloaded (see the log above)\n", .{scene});
    }
    return exit_ok;
}

/// `zigame redo <dir>` — the other half of Undo.
pub fn runRedo(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const result = session.redoLastUndo(arena) catch |err| switch (err) {
        error.NotAnUndo => {
            try out.writeAll("zigame: nothing to redo — nothing was undone, or a new checkpoint after the undos ended the redo run\n");
            return exit_failure;
        },
        error.WorkingTreeDirty => {
            try out.writeAll("zigame: the project has uncommitted changes; commit or discard them before redoing (see the log above)\n");
            return exit_failure;
        },
        error.FileInTheWay => {
            try out.print("zigame: {s}\n", .{checkpoint_ops.in_the_way_of_redo});
            return exit_failure;
        },
        else => |other| return describeOpsError(other, out),
    };
    try out.print("redid: {s} ({s}, {d} file(s))\n", .{
        result.caption(),
        result.commit[0..@min(result.commit.len, 7)],
        result.files_changed,
    });
    try reportAside(out, invocation, result.aside.id, result.aside.note);
    return exit_ok;
}

// ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────────────
//
// Two rules run through all of the commands over the history ops:
//
//   * **Nothing guesses.** `rollback` and `fork switch` print the plan and
//     refuse unless the flags the plan asks for are on the command line. A
//     terminal has nobody to show a confirmation card to, so the second run IS
//     the confirmation.
//   * **`--json` is the same bytes the MCP tool returns**
//     (`ops/history_json.zig`), so a script or an agent reading either door
//     learns one shape.

/// The project directory of a history command: `[dir]` when it was given, the
/// current directory otherwise (the common case is standing in the project).
fn historyDir(invocation: Invocation) []const u8 {
    return invocation.dir orelse ".";
}

/// One line per `api.HistoryError` for the terminal. The model's typed refusals
/// say what to do about them, because on a command line the person IS the card.
fn describeHistoryError(err: api.HistoryError, out: *Writer) !u8 {
    const text: []const u8 = switch (err) {
        error.NotAProject => "not a zigame project (no project.json), so there is no history here",
        error.NotARepository => "this project has no checkpoint history yet; `zigame start-history <dir>` begins one with what is there now",
        error.DetachedHead => "HEAD is not on a branch; check one out before using the history",
        error.OperationInProgress => "a merge, rebase, revert, cherry-pick or bisect is half-finished; finish or abort it first",
        error.DeletedChoiceRequired => "files would be deleted: add --delete or --keep-aside",
        error.DirtyChoiceRequired => "uncommitted changes would be lost: add --save-first or --discard",
        error.AlreadyExists => "a version or fork of that name is already there",
        error.InvalidName => "that name has no letters or digits to make a ref from",
        error.AlreadyAtLatest => "nothing was rolled back, so there is nothing to return to",
        error.NotOnFork => "switch to the fork first, look at it, then promote it",
        error.UncommittedChanges => "the project has uncommitted work; commit or discard it first",
        error.EnvInTheWay => "a .env that no checkpoint holds would be written over; move it out of the project first (it is named above)",
        error.TreeNotClean => "the write left the tree dirty (see the log above)",
        error.PlayInProgress => "the game is playing and this rewrites files under it; stop it first",
        else => |narrow| return describeOpsError(@errorCast(narrow), out),
    };
    try out.print("zigame: {s}\n", .{text});
    return exit_failure;
}

/// Print one history result as the shared JSON, followed by a newline.
fn printHistoryJson(out: *Writer, arena: std.mem.Allocator, comptime write: anytype, value: anytype) !void {
    var document: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &document.writer };
    try write(&json, value);
    try out.print("{s}\n", .{document.written()});
}

/// `zigame history [dir] [--limit N] [--json]` — the checkpoint list.
pub fn runHistory(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, historyDir(invocation), out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const defaults: api.HistoryOptions = .{};
    const log = session.ops().history(arena, .{ .limit = invocation.limit orelse defaults.limit }) catch |err|
        return describeHistoryError(err, out);
    defer log.deinit();

    if (invocation.json) {
        try printHistoryJson(out, arena, history_json.writeLog, log);
        return exit_ok;
    }
    try out.print("{s}", .{log.branch});
    if (!std.mem.eql(u8, log.branch, log.main_line)) try out.print(" (main line: {s})", .{log.main_line});
    try out.writeAll("\n");
    for (log.checkpoints) |checkpoint| {
        // A rolled-past checkpoint is marked, not hidden: it is still reachable,
        // and `zigame rollback <dir> --latest` is how you come back to it.
        const marker: []const u8 = if (checkpoint.is_head) "*" else if (checkpoint.newer_than_current) "^" else " ";
        try out.print("{s} {s}  {s:<12} {s}", .{ marker, checkpoint.shortId(), api.historyKindWord(checkpoint.kind, checkpoint.direction), checkpoint.caption });
        if (checkpoint.files.len > 0) {
            try out.print("  (+{d} ~{d} -{d})", .{ checkpoint.added, checkpoint.modified, checkpoint.deleted });
        }
        for (checkpoint.versions) |named| try out.print("  [v/{s}]", .{named});
        for (checkpoint.forks) |branch| try out.print("  [fork/{s}]", .{branch});
        try out.writeAll("\n");
    }
    try out.print("{d} checkpoint(s); * is the tree you are in", .{log.checkpoints.len});
    if (!std.mem.eql(u8, log.head, log.effective_head)) {
        try out.writeAll(", ^ was rolled back past (`zigame rollback <dir> --latest ...` returns to it)");
    }
    try out.writeAll("\n");
    return exit_ok;
}

/// `zigame start-history [dir] [--json]`: the `start_history` op. No scene is
/// loaded for it: what is on disk is what the history begins with.
pub fn runStartHistory(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, historyDir(invocation), out)) orelse return exit_failure;
    defer session.deinit();
    const first = session.ops().startHistory(init.arena.allocator()) catch |err| return describeHistoryError(err, out);
    if (invocation.json) {
        try out.print("{{\"commit\":\"{s}\",\"files_changed\":{d}", .{ first.commit, first.files_changed });
        if (first.kept_out.any()) try out.print(",\"kept_out\":\"{f}\"", .{first.kept_out});
        try out.writeAll("}\n");
    } else if (first.commit.len == 0) {
        try out.writeAll("this project has a history already; nothing was done\n");
    } else {
        try out.print("the history begins with {s}: {d} file(s), as they are now\n", .{ shortSha(first.commit), first.files_changed });
        if (first.kept_out.any()) try out.print("{f}\n", .{first.kept_out});
    }
    return exit_ok;
}

/// Say what is in the set `id`, and the command that puts it back. Nothing for "".
fn reportAside(out: *Writer, invocation: Invocation, id: []const u8, note: []const u8) !void {
    if (id.len == 0) return;
    try out.print("  kept aside as {s}: {s} (`zigame aside {f} restore {f}`)\n", .{ id, note, shell_word.of(historyDir(invocation)), shell_word.of(id) });
}

/// What an operation kept of what no checkpoint holds, set by set.
fn reportKept(out: *Writer, arena: std.mem.Allocator, invocation: Invocation, kept: written_over.Both) !void {
    for ([_]written_over.Both{ .{ .over = kept.over }, .{ .discarded = kept.discarded } }) |one| {
        const set = one.over orelse one.discarded orelse continue;
        try reportAside(out, invocation, set.id, try std.fmt.allocPrint(arena, "{f}", .{one}));
    }
}

/// Print a plan the way the confirmation card would show it, and say which
/// flags are still missing. Returns true when the caller may go ahead.
fn reportPlan(out: *Writer, invocation: Invocation, plan: api.RollbackPlan, what: []const u8) !bool {
    try out.print("{s} {s} \"{s}\"\n", .{ what, shortSha(plan.target), plan.target_caption });
    if (plan.isEmpty() and plan.dirty.len == 0) try out.writeAll("  nothing would change\n");
    if (plan.modified.len > 0) try out.print("  {d} file(s) change\n", .{plan.modified.len});
    if (plan.restored.len > 0) try out.print("  {d} file(s) come back\n", .{plan.restored.len});
    for (plan.deleted) |path| try out.print("  DELETED: {s}\n", .{path});
    for (plan.dirty) |path| try out.print("  unsaved: {s}\n", .{path});
    var size: [32]u8 = undefined;
    if (plan.dirty.len > 0) try out.print("  --discard keeps the unsaved files aside: {s}\n", .{humanSize(&size, plan.dirty_bytes)});
    const over = plan.written_over[0..@min(plan.written_over.len, most_listed)];
    for (over) |path| try out.print("  yours, in no checkpoint, and one comes back there: {s}\n", .{path});
    if (over.len < plan.written_over.len) try out.print("  and {d} more\n", .{plan.written_over.len - over.len});
    const saved = if (invocation.dirty_choice == .save_first) plan.saved_first.len else 0;
    if (saved > 0) try out.print("  saved first, with the unsaved files: {d} file(s), {s}\n", .{ saved, humanSize(&size, plan.saved_first_bytes) });
    if (plan.written_over.len > saved) try out.print("  kept aside: {d} file(s), {s}\n", .{ plan.written_over.len - saved, humanSize(&size, plan.written_over_bytes -| if (saved > 0) plan.saved_first_bytes else 0) });
    if (plan.untracked.len > 0) try out.print("  {d} new file(s) stay as they are\n", .{plan.untracked.len});

    var ready = true;
    if (plan.needsDeletedChoice() and invocation.deleted_choice == null) {
        try out.print("zigame: {d} file(s) would be deleted; run it again with --delete or --keep-aside\n", .{plan.deleted.len});
        ready = false;
    }
    if (plan.needsDirtyChoice() and invocation.dirty_choice == null) {
        try out.print("zigame: {d} uncommitted change(s) would be lost; run it again with --save-first or --discard\n", .{plan.dirty.len});
        ready = false;
    }
    return ready;
}

/// True when the plan still wants an answer the command line did not give.
fn planNeedsMore(invocation: Invocation, plan: api.RollbackPlan) bool {
    if (plan.needsDeletedChoice() and invocation.deleted_choice == null) return true;
    if (plan.needsDirtyChoice() and invocation.dirty_choice == null) return true;
    return false;
}

fn choicesOf(invocation: Invocation) api.RollbackChoices {
    return .{ .deleted = invocation.deleted_choice, .dirty = invocation.dirty_choice };
}

/// `zigame rollback <dir> <id> ...` / `zigame rollback <dir> --latest ...`.
pub fn runRollback(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();

    if (invocation.latest) {
        // "Return to latest" has no id to plan against — the target is read from
        // the rollback commit's own trailer — so the refusal itself is the plan.
        const result = ops.returnToLatest(arena, choicesOf(invocation)) catch |err| return describeHistoryError(err, out);
        defer result.deinit();
        if (invocation.json) {
            try printHistoryJson(out, arena, history_json.writeRollbackResult, result);
            return exit_ok;
        }
        try out.print("returned to {s} \"{s}\" ({d} files)\n", .{ shortSha(result.target), result.target_caption, result.files_changed });
        try reportKept(out, arena, invocation, result.kept);
        return exit_ok;
    }

    const id = invocation.rest()[0];
    const plan = ops.planRollback(arena, id) catch |err| return describeHistoryError(err, out);
    defer plan.deinit();
    if (invocation.json) {
        if (planNeedsMore(invocation, plan)) {
            try printHistoryJson(out, arena, history_json.writePlan, plan);
            return exit_usage;
        }
    } else if (!try reportPlan(out, invocation, plan, "roll back to")) {
        return exit_usage;
    }

    const result = ops.rollback(arena, .{ .id = id, .choices = choicesOf(invocation) }) catch |err|
        return describeHistoryError(err, out);
    defer result.deinit();
    if (invocation.json) {
        try printHistoryJson(out, arena, history_json.writeRollbackResult, result);
        return exit_ok;
    }
    if (!result.changed()) {
        try out.writeAll("nothing to do: the tree already matches that checkpoint\n");
        try reportKept(out, arena, invocation, result.kept);
        return exit_ok;
    }
    try out.print("rolled back to {s} \"{s}\" in commit {s} ({d} files)\n", .{
        shortSha(result.target),
        result.target_caption,
        shortSha(result.commit),
        result.files_changed,
    });
    if (result.saved_commit) |sha| try out.print("  your unsaved work is checkpoint {s}\n", .{shortSha(sha)});
    if (result.aside) |set| try out.print("  {d} file(s) kept aside as {s} (`zigame aside {f} restore {f}`)\n", .{ result.deleted.len, set, shell_word.of(invocation.dir.?), shell_word.of(set) });
    try reportKept(out, arena, invocation, result.kept);
    return exit_ok;
}

/// `zigame version [dir] save <name> | list | delete <name>`.
pub fn runVersion(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, historyDir(invocation), out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();

    switch (invocation.version_action.?) {
        .save => {
            const name = invocation.rest()[0];
            const named = ops.saveVersion(arena, .{ .name = name, .at = invocation.at }) catch |err|
                return describeHistoryError(err, out);
            if (invocation.json) {
                try out.print("{{\"slug\":\"{s}\",\"name\":{f}}}\n", .{ named, std.json.fmt(name, .{}) });
            } else {
                try out.print("v/{s}  {s}\n", .{ named, name });
            }
        },
        .list => {
            const versions = ops.listVersions(arena) catch |err| return describeHistoryError(err, out);
            defer versions.deinit();
            if (invocation.json) {
                try printHistoryJson(out, arena, history_json.writeVersions, versions);
                return exit_ok;
            }
            // Not `|version|`: this module's own `version` (the engine's) is a
            // declaration, and a capture may not shadow one on this Zig.
            for (versions.items) |saved| {
                try out.print("{s}  {s:<24} {s}  {s}\n", .{ shortSha(saved.commit), saved.slug, saved.name, saved.caption });
            }
            try out.print("{d} version(s)\n", .{versions.items.len});
        },
        .delete => {
            const name = invocation.rest()[0];
            ops.deleteVersion(arena, name) catch |err| return describeHistoryError(err, out);
            try out.print("deleted version {s} (the checkpoint it named is untouched)\n", .{name});
        },
    }
    return exit_ok;
}

/// `zigame fork [dir] new|list|switch|main|compare`.
pub fn runFork(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = historyDir(invocation);
    // `switch` rewrites the working tree, so its session needs the scene loaded
    // (the world follows the files afterwards); the rest only read refs.
    const action = invocation.fork_action.?;
    const session = switch (action) {
        .@"switch" => (try openLoaded(init, dir, out)) orelse return exit_failure,
        else => (try openSession(init, dir, out)) orelse return exit_failure,
    };
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();

    switch (action) {
        .new => {
            const name = invocation.rest()[0];
            const branched = ops.fork(arena, .{ .name = name, .from = invocation.from }) catch |err|
                return describeHistoryError(err, out);
            if (invocation.json) {
                try out.print("{{\"slug\":\"{s}\",\"branch\":\"fork/{s}\",\"name\":{f}}}\n", .{ branched, branched, std.json.fmt(name, .{}) });
            } else {
                try out.print("fork/{s}  {s}  (not switched to; `zigame fork {f} switch {f} ...` checks it out)\n", .{ branched, name, shell_word.of(dir), shell_word.of(branched) });
            }
        },
        .list => {
            const forks = ops.listForks(arena) catch |err| return describeHistoryError(err, out);
            defer forks.deinit();
            if (invocation.json) {
                try printHistoryJson(out, arena, history_json.writeForks, forks);
                return exit_ok;
            }
            for (forks.items) |entry| {
                const marker: []const u8 = if (entry.is_current) "*" else " ";
                try out.print("{s} {s:<24} +{d}/-{d} vs {s}  {s}\n", .{ marker, entry.slug, entry.ahead, entry.behind, forks.main_line, entry.name });
            }
            try out.print("{d} fork(s)\n", .{forks.items.len});
        },
        .@"switch" => {
            const name = invocation.rest()[0];
            const plan = ops.planSwitch(arena, name) catch |err| return describeHistoryError(err, out);
            defer plan.deinit();
            if (invocation.json) {
                if (planNeedsMore(invocation, plan)) {
                    try printHistoryJson(out, arena, history_json.writePlan, plan);
                    return exit_usage;
                }
            } else if (!try reportPlan(out, invocation, plan, "switch to")) {
                return exit_usage;
            }
            const result = ops.switchTo(arena, .{ .fork = name, .choices = choicesOf(invocation) }) catch |err|
                return describeHistoryError(err, out);
            defer result.deinit();
            if (invocation.json) {
                try printHistoryJson(out, arena, history_json.writeSwitchResult, result);
                return exit_ok;
            }
            try out.print("on {s} at {s} \"{s}\"\n", .{ result.branch, shortSha(result.tip), result.tip_caption });
            if (result.aside) |set| try out.print("  {d} file(s) kept aside as {s}\n", .{ result.deleted.len, set });
            try reportKept(out, arena, invocation, result.kept);
        },
        .main => {
            const name = invocation.rest()[0];
            const result = ops.makeMainLine(arena, name) catch |err| return describeHistoryError(err, out);
            defer result.deinit();
            if (invocation.json) {
                try printHistoryJson(out, arena, history_json.writeMakeMainLine, result);
                return exit_ok;
            }
            try out.print("{s} is the main line now, at {s}\n", .{ result.main_line, shortSha(result.tip) });
            try out.print("  the old main line is kept as {s}\n", .{result.kept_as});
        },
        .compare => {
            const comparison = ops.compare(arena, .{ .a = invocation.rest()[0], .b = invocation.rest()[1] }) catch |err|
                return describeHistoryError(err, out);
            defer comparison.deinit();
            if (invocation.json) {
                try printHistoryJson(out, arena, history_json.writeComparison, comparison);
                return exit_ok;
            }
            try out.print("{s} \"{s}\"  ->  {s} \"{s}\"\n", .{
                shortSha(comparison.a),
                comparison.a_caption,
                shortSha(comparison.b),
                comparison.b_caption,
            });
            for (comparison.files) |file| {
                const sign: []const u8 = switch (file.change) {
                    .added => "+",
                    .removed => "-",
                    .modified => "~",
                };
                try out.print("  {s} {s}  ({d} -> {d} bytes)\n", .{ sign, file.path, file.size_a, file.size_b });
            }
            for (comparison.scenes) |scene| {
                try out.print("{s}: +{d} entities, -{d}, {d} changed\n", .{ scene.path, scene.added.len, scene.removed.len, scene.changed.len });
                if (scene.note) |note| try out.print("  ({s})\n", .{note});
                for (scene.added) |entity| try out.print("  + {s}\n", .{entity.name});
                for (scene.removed) |entity| try out.print("  - {s}\n", .{entity.name});
                for (scene.changed) |change| {
                    for (change.fields) |field| {
                        try out.print("  ~ {s}.{s}.{s}: {s} -> {s}\n", .{
                            change.name,
                            field.component,
                            field.field,
                            field.old orelse "-",
                            field.new orelse "-",
                        });
                    }
                }
            }
        },
    }
    return exit_ok;
}

/// So many files of one set are named in a terminal; `--json` has them all.
const most_listed = 50;

/// `zigame aside [dir] list|restore <id>|delete <id>`.
pub fn runAside(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = historyDir(invocation);
    const action = invocation.aside_action.?;
    const session = switch (action) {
        .restore => (try openLoaded(init, dir, out)) orelse return exit_failure,
        .list, .delete => (try openSession(init, dir, out)) orelse return exit_failure,
    };
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    var size: [32]u8 = undefined;

    switch (action) {
        .list => {
            const sets = ops.listAside(arena) catch |err| return describeHistoryError(err, out);
            defer sets.deinit();
            if (invocation.json) {
                try printHistoryJson(out, arena, history_json.writeAsideList, sets);
                return exit_ok;
            }
            for (sets.items) |set| {
                try out.print("{s}  {s} from {s}  {d} file(s), {s}\n", .{ set.id, set.reason, shortSha(set.from), set.files.len, humanSize(&size, set.bytes()) });
                const named = set.files[0..@min(set.files.len, most_listed)];
                for (named) |file| try out.print("    {s}  ({d} bytes)\n", .{ file.path, file.size });
                if (named.len < set.files.len) try out.print("    and {d} more (--json names them all)\n", .{set.files.len - named.len});
            }
            try out.print("{d} set(s) kept aside, {s}\n", .{ sets.items.len, humanSize(&size, sets.bytes()) });
        },
        .delete => {
            const id = invocation.rest()[0];
            const deleted = ops.deleteAside(arena, id) catch |err| return describeHistoryError(err, out);
            if (invocation.json) {
                try out.print("{f}\n", .{std.json.fmt(.{ .deleted = id, .files = deleted.files, .bytes = deleted.bytes }, .{})});
            } else try out.print("deleted {d} file(s), {s}, that were kept aside as {s}\n", .{ deleted.files, humanSize(&size, deleted.bytes), id });
        },
        .restore => {
            const result = ops.restoreAside(arena, invocation.rest()[0]) catch |err| return describeHistoryError(err, out);
            defer result.deinit();
            if (invocation.json) {
                try printHistoryJson(out, arena, history_json.writeRestoreResult, result);
                return exit_ok;
            }
            try out.print("restored {d} file(s)\n", .{result.restored.len});
            for (result.restored) |path| try out.print("    {s}\n", .{path});
            for (result.overwritten) |path| try out.print("    (overwrote {s})\n", .{path});
            try reportKept(out, arena, invocation, result.kept);
        },
    }
    return exit_ok;
}

/// `zigame trail <dir> [--since N] [--json]`: what the person changed in this
/// copy, oldest first (docs/HISTORY.md → "The edit trail"); the `edit_trail`
/// op, so the same answer the agent reads.
pub fn runTrail(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const json = session.ops().editTrail(arena, .{ .since = invocation.since orelse 0, .max_chars = std.math.maxInt(usize) }) catch |err| return describeOpsError(err, out);
    if (invocation.json) {
        try out.print("{s}\n", .{json});
        return exit_ok;
    }
    try edit_trail.writeText(arena, json, out);
    return exit_ok;
}
