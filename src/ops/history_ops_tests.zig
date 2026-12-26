//! The checkpoint history through the `ops` door (docs/HISTORY.md → "How it is
//! wired"). Real `git` in a throwaway project, like `history_tests.zig` — what
//! is tested here is the part the model cannot test itself: that a session's
//! live world follows the files after a rollback, that a working-tree write
//! refuses while Play is on, and that the refusals survive the trip through
//! `api.Ops`.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const history_mod = @import("../history/history.zig");
const left_out = @import("../history/left_out.zig");
const Provider = @import("../agent/api.zig").Provider;
const mcp_tools = @import("../mcp/tools.zig");
const git_process = @import("../util/git_process.zig");
const logging = @import("../util/log.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// A git-initialised project with its default scene loaded — the same fixture
/// the undo/redo tests use.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        try test_project.createWithGit(root, "empty", "proj");
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn write(self: *Fixture, relative: []const u8, data: []const u8) !void {
        const absolute = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(absolute);
        if (std.fs.path.dirname(absolute)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = data });
    }

    fn exists(self: *Fixture, relative: []const u8) bool {
        const absolute = std.fs.path.join(allocator, &.{ self.root, relative }) catch return false;
        defer allocator.free(absolute);
        std.Io.Dir.cwd().access(std.testing.io, absolute, .{}) catch return false;
        return true;
    }

    /// One checkpoint through the ops door; returns its full sha (caller frees).
    fn checkpoint(self: *Fixture, summary: []const u8, kind: api.CheckpointKind) ![]u8 {
        const result = try self.ops().checkpoint(allocator, .{ .summary = summary, .kind = kind });
        errdefer Session.freeCheckpointResult(allocator, result);
        return @constCast(result.commit);
    }

    fn hasEntityNamed(self: *Fixture, name: []const u8) bool {
        return self.session.findEntityByName(name) != null;
    }
};

/// True when this machine has a usable `git`. A test that cannot run git is
/// skipped, not failed.
fn hasGit() bool {
    return test_project.hasGit();
}

/// The shared three-checkpoint project: a crate, then a script (so rolling back
/// past it deletes a file), then a lamp committed as a person's direct edit.
fn seeded() !Fixture {
    var fixture = try Fixture.init();
    errdefer fixture.deinit();
    const ops = fixture.ops();

    _ = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    allocator.free(try fixture.checkpoint("add a crate", .agent_turn));

    try fixture.write("scripts/spin.lua", "function update() end\n");
    allocator.free(try fixture.checkpoint("add a script", .agent_turn));

    _ = try ops.spawn(.{ .name = "Lamp", .components_json = "{\"Transform\":{\"position\":[0,4,0]}}" });
    allocator.free(try fixture.checkpoint("nudge the lamp", .direct_edit));
    return fixture;
}

test "the checkpoint list comes through ops classified by what made each one" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();

    const log = try fixture.ops().history(allocator, .{});
    defer log.deinit();

    try expectEqual(@as(usize, 4), log.checkpoints.len);
    try expectEqual(api.HistoryKind.direct_edit, log.checkpoints[0].kind);
    try expectEqualStrings("nudge the lamp", log.checkpoints[0].caption);
    try expect(log.checkpoints[0].is_head);
    try expectEqual(api.HistoryKind.agent_turn, log.checkpoints[1].kind);
    try expectEqualStrings("add a script", log.checkpoints[1].caption);
    try expectEqual(api.HistoryKind.agent_turn, log.checkpoints[2].kind);
    // The project's own first commit is `other`, not a parse failure.
    try expectEqual(api.HistoryKind.other, log.checkpoints[3].kind);
    try expectEqualStrings(log.head, log.effective_head);
}

test "a direct edit writes the edit: prefix and stays undoable" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();

    const log = try fixture.ops().history(allocator, .{});
    defer log.deinit();
    try expect(std.mem.startsWith(u8, log.checkpoints[0].subject, history_mod.prefix.direct_edit));
    try expect(std.mem.startsWith(u8, log.checkpoints[1].subject, history_mod.prefix.agent_turn));

    // Ctrl+Z has to reach it: the gizmo's own commits are the ones a person
    // undoes most (docs/HISTORY.md → "Subject prefixes").
    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try expect(std.mem.startsWith(u8, undone.subject, history_mod.prefix.direct_edit));
    try expect(!fixture.hasEntityNamed("Lamp"));
}

test "the two checkpoint prefixes are the history model's, not retyped" {
    try expectEqualStrings(history_mod.prefix.agent_turn, Session.checkpoint_prefix);
    try expectEqualStrings(history_mod.prefix.direct_edit, Session.direct_edit_prefix);
    try expectEqualStrings("agent: ", Session.checkpoint_prefix);
    try expectEqualStrings("edit: ", Session.direct_edit_prefix);
}

test "a rollback that would delete a script is refused until the choice arrives" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const target = log.checkpoints[2].id; // "add a crate": before the script

    const plan = try ops.planRollback(allocator, target);
    defer plan.deinit();
    try expect(plan.needsDeletedChoice());
    try expectEqualStrings("scripts/spin.lua", plan.deleted[0]);
    try expect(!plan.needsDirtyChoice());
    // A plan touches nothing.
    try expect(fixture.exists("scripts/spin.lua"));

    try expectError(error.DeletedChoiceRequired, ops.rollback(allocator, .{ .id = target }));
    try expect(fixture.exists("scripts/spin.lua"));

    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .delete } });
    defer rolled.deinit();
    try expect(rolled.changed());
    try expect(!fixture.exists("scripts/spin.lua"));
}

test "the live world follows the files after a rollback" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    try expect(fixture.hasEntityNamed("Lamp"));
    const entities_before = try ops.listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, entities_before);

    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const target = log.checkpoints[2].id; // "add a crate"

    const reloads_before = fixture.session.reloads;
    const revision_before = fixture.session.historyRevision();
    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .delete } });
    defer rolled.deinit();

    // The scene on disk went back, and the session re-read it without anyone
    // pumping the watcher: `list_entities` answers the rolled-back world.
    try expect(fixture.session.reloads > reloads_before);
    try expect(fixture.session.historyRevision() != revision_before);
    const entities_after = try ops.listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, entities_after);
    try expect(entities_after.len < entities_before.len);
    try expect(fixture.hasEntityNamed("Crate"));
    try expect(!fixture.hasEntityNamed("Lamp"));
}

test "keep-aside moves the file out and restore-aside brings it back" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const target = log.checkpoints[2].id;

    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .keep_aside } });
    defer rolled.deinit();
    try expect(!fixture.exists("scripts/spin.lua"));
    const set_id = rolled.aside orelse return error.NoAsideSet;

    const sets = try ops.listAside(allocator);
    defer sets.deinit();
    try expectEqual(@as(usize, 1), sets.items.len);
    try expectEqualStrings(set_id, sets.items[0].id);
    try expectEqualStrings("rollback", sets.items[0].reason);
    try expectEqualStrings("scripts/spin.lua", sets.items[0].files[0].path);

    const restored = try ops.restoreAside(allocator, set_id);
    defer restored.deinit();
    try expect(fixture.exists("scripts/spin.lua"));
    try expectEqualStrings("scripts/spin.lua", restored.restored[0]);

    // The set is consumed: the files are in git again, so the copy would rot.
    const after = try ops.listAside(allocator);
    defer after.deinit();
    try expectEqual(@as(usize, 0), after.items.len);
}

test "return to latest puts the newest checkpoint back" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const target = log.checkpoints[2].id;

    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .delete } });
    defer rolled.deinit();
    try expect(!fixture.hasEntityNamed("Lamp"));

    // The rolled-past checkpoints are greyed, not gone.
    const during = try ops.history(allocator, .{});
    defer during.deinit();
    var greyed: usize = 0;
    for (during.checkpoints) |checkpoint| {
        if (checkpoint.newer_than_current) greyed += 1;
    }
    try expect(greyed > 0);

    const returned = try ops.returnToLatest(allocator, .{ .deleted = .delete });
    defer returned.deinit();
    try expect(fixture.exists("scripts/spin.lua"));
    try expect(fixture.hasEntityNamed("Lamp"));

    // Returning again is a no-op rather than a refusal: HEAD is the rollback
    // this call just made, and its `Was-Head:` names the same checkpoint.
    const again = try ops.returnToLatest(allocator, .{});
    defer again.deinit();
    try expect(!again.changed());
}

test "a version round-trips through ops and a duplicate name is refused" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const named = try ops.saveVersion(allocator, .{ .name = "Before the boss fight" });
    defer allocator.free(named);
    try expectEqualStrings("before-the-boss-fight", named);

    const versions = try ops.listVersions(allocator);
    defer versions.deinit();
    try expectEqual(@as(usize, 1), versions.items.len);
    try expectEqualStrings("Before the boss fight", versions.items[0].name);
    try expectEqualStrings("nudge the lamp", versions.items[0].caption);

    try expectError(error.AlreadyExists, ops.saveVersion(allocator, .{ .name = "Before the boss fight" }));
    try expectError(error.InvalidName, ops.saveVersion(allocator, .{ .name = "!!!" }));

    try ops.deleteVersion(allocator, named);
    const after = try ops.listVersions(allocator);
    defer after.deinit();
    try expectEqual(@as(usize, 0), after.items.len);
}

test "a fork is made, planned, switched to and reported as current" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const from = log.checkpoints[2].id; // "add a crate"

    const branched = try ops.fork(allocator, .{ .name = "Boss fight", .from = from });
    defer allocator.free(branched);
    try expectEqualStrings("boss-fight", branched);

    const forks = try ops.listForks(allocator);
    defer forks.deinit();
    try expectEqual(@as(usize, 1), forks.items.len);
    try expectEqualStrings("Boss fight", forks.items[0].name);
    try expectEqualStrings("fork/boss-fight", forks.items[0].branch);
    try expect(!forks.items[0].is_current);
    // Forking does not switch: the two checkpoints made after it are still ahead.
    try expectEqual(@as(u32, 2), forks.items[0].behind);

    const plan = try ops.planSwitch(allocator, "boss-fight");
    defer plan.deinit();
    try expect(plan.needsDeletedChoice());

    const switched = try ops.switchTo(allocator, .{ .fork = "boss-fight", .choices = .{ .deleted = .delete } });
    defer switched.deinit();
    try expectEqualStrings("fork/boss-fight", switched.branch);
    try expect(!fixture.exists("scripts/spin.lua"));
    try expect(fixture.hasEntityNamed("Crate"));
    try expect(!fixture.hasEntityNamed("Lamp"));

    const now = try ops.listForks(allocator);
    defer now.deinit();
    try expect(now.items[0].is_current);

    // "Keep both" is a report, not an action.
    const both = try ops.keepBoth(allocator, "boss-fight");
    defer both.deinit();
    try expectEqualStrings("fork/boss-fight", both.fork_branch);
    try expect(both.main_tip.len > 0);

    const promoted = try ops.makeMainLine(allocator, "boss-fight");
    defer promoted.deinit();
    try expectEqualStrings("fork/boss-fight", promoted.promoted);
    try expect(promoted.kept_as.len > 0);
}

test "compare answers with the entity that changed, not the bytes" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const log = try ops.history(allocator, .{});
    defer log.deinit();

    const comparison = try ops.compare(allocator, .{ .a = log.checkpoints[2].id, .b = log.checkpoints[0].id });
    defer comparison.deinit();

    var saw_script = false;
    for (comparison.files) |file| {
        if (std.mem.eql(u8, file.path, "scripts/spin.lua")) {
            try expectEqual(api.FileDiff.Change.added, file.change);
            saw_script = true;
        }
    }
    try expect(saw_script);

    try expectEqual(@as(usize, 1), comparison.scenes.len);
    try expectEqualStrings("scenes/main.json", comparison.scenes[0].path);
    // The lamp arrived between the two checkpoints.
    try expectEqual(@as(usize, 1), comparison.scenes[0].added.len);
    try expectEqualStrings("Lamp", comparison.scenes[0].added[0].name);
}

test "a working-tree write is refused while the game is playing" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const target = log.checkpoints[2].id;

    try ops.setPlayState(.playing);
    try expectError(error.PlayInProgress, ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .delete } }));
    try expectError(error.PlayInProgress, ops.returnToLatest(allocator, .{ .deleted = .delete }));
    try expectError(error.PlayInProgress, ops.switchTo(allocator, .{ .fork = "nope", .choices = .{} }));
    try expectError(error.PlayInProgress, ops.restoreAside(allocator, "nope"));
    // Nothing moved, and the file is still there.
    try expect(fixture.exists("scripts/spin.lua"));

    // Reading is always allowed, and so are the ref-only writes an agent may
    // reach for mid-experiment: they touch no file.
    const during = try ops.history(allocator, .{});
    defer during.deinit();
    try expect(during.checkpoints.len > 0);
    const branched = try ops.fork(allocator, .{ .name = "mid play" });
    defer allocator.free(branched);

    try ops.setPlayState(.stopped);
    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .delete } });
    defer rolled.deinit();
    try expect(rolled.changed());
}

test "save-first turns the unsaved world into a checkpoint of its own" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();

    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const target = log.checkpoints[2].id;

    // An edit that only exists in the live world: `save_first` has to write it
    // out before git can commit it.
    _ = try ops.spawn(.{ .name = "Unsaved", .components_json = "{}" });
    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .delete, .dirty = .save_first } });
    defer rolled.deinit();
    try expect(rolled.saved_commit != null);
    try expect(!fixture.hasEntityNamed("Unsaved"));

    // The saved work is a checkpoint like any other: `edit: saved before …`.
    const after = try ops.history(allocator, .{});
    defer after.deinit();
    var saw_saved = false;
    for (after.checkpoints) |checkpoint| {
        if (checkpoint.kind == .direct_edit and std.mem.indexOf(u8, checkpoint.caption, "saved before") != null) saw_saved = true;
    }
    try expect(saw_saved);

    // And it is reachable — nothing was lost by rolling back over it. (Return
    // to latest lands on the checkpoint the line was at BEFORE the save, which
    // is what `Was-Head:` records; the saved work is one rollback away.)
    const back = try ops.rollback(allocator, .{ .id = rolled.saved_commit.?, .choices = .{ .deleted = .delete } });
    defer back.deinit();
    try expect(fixture.hasEntityNamed("Unsaved"));
}

// ─── What a refresh costs (docs/HISTORY.md) ────────
//
// A `git` process costs ~30 ms on Windows before it does anything, and ~80–120
// inside the editor's process, so the number of them IS the strip's lag. Every
// `ops` history call used to re-open the repository and re-check its health:
// nine processes for one `history`, measured 0.7 s in the editor.

/// `git` processes started since `before` (`util/git_process.zig`'s counter).
fn gitSince(before: usize) usize {
    return git_process.spawnCount() - before;
}

/// Rename a directory, retrying briefly while Windows still holds a handle on
/// it. A `git` process that has just exited, Defender or the search indexer
/// can keep `.git` open for a few milliseconds, and `MoveFileEx` then answers
/// AccessDenied: "a repository moved away" failed that way under a loaded
/// machine (the full core suite beside four compiling worktrees, 2026-09-24)
/// and passed alone. What the test measures is the history's cache, not the
/// file system's timing, so the move waits out the handle (up to ~1 s).
fn renameRetrying(from: []const u8, to: []const u8) !void {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        std.Io.Dir.renameAbsolute(from, to, std.testing.io) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied, error.FileBusy => {
                if (attempt >= 40) return err;
                std.Io.sleep(std.testing.io, .fromMilliseconds(25), .awake) catch {};
                continue;
            },
            else => return err,
        };
        return;
    }
}

/// `git <args>` in the fixture's project, the way a person at a terminal would
/// run it — NOT through the engine — with the identity fallback so a runner with
/// no `user.name` can still commit.
fn plainGit(root: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "git", "-c", "user.name=someone", "-c", "user.email=someone@localhost" });
    try argv.appendSlice(allocator, args);
    const result = try std.process.run(allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = root } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("git {s}: {s}\n", .{ args[0], result.stderr });
        return error.GitFailed;
    }
}

test "a warm session lists the history with two git processes" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();
    (try ops.history(allocator, .{})).deinit();

    const before = git_process.spawnCount();
    const log = try ops.history(allocator, .{});
    defer log.deinit();
    // `git config` for the main line and one `git log` for everything else:
    // HEAD, the branch and the health are read from the log and the git dir.
    try expectEqual(@as(usize, 2), gitSince(before));
    try expectEqual(@as(usize, 4), log.checkpoints.len);
    try expect(log.checkpoints[0].is_head);
    try expectEqualStrings(log.checkpoints[0].id, log.head);
    try expectEqualStrings("master", log.branch);
    try expectEqualStrings("master", log.main_line);
}

test "a fresh session finds the repository with one more git process" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const fresh = try Session.open(allocator, std.testing.io, fixture.root);
    defer fresh.deinit();

    const before = git_process.spawnCount();
    const log = try fresh.ops().history(allocator, .{});
    defer log.deinit();
    // `rev-parse` answers the root and the git dir in one process; nothing
    // asks for a commit identity, because nothing here commits.
    try expectEqual(@as(usize, 3), gitSince(before));
    try expectEqual(@as(usize, 4), log.checkpoints.len);
}

/// The newest row's subject, after one list (the strip's own options).
fn headSubject(ops: api.Ops, buffer: []u8) ![]const u8 {
    const log = try ops.history(allocator, .{ .main_line = false });
    defer log.deinit();
    try expect(log.checkpoints.len > 0);
    try expectEqualStrings(log.checkpoints[0].id, log.head);
    try expect(log.checkpoints[0].is_head);
    const subject = log.checkpoints[0].subject;
    const length = @min(subject.len, buffer.len);
    @memcpy(buffer[0..length], subject[0..length]);
    return buffer[0..length];
}

test "a commit made with plain git is in the next list of a warm session" {
    // Nothing is remembered but WHERE the repository is: the list itself is
    // read fresh every time, so a person committing in a terminal while the
    // editor is open is seen on the next call — exactly as before.
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();
    var buffer: [128]u8 = undefined;
    try expectEqualStrings("edit: nudge the lamp", try headSubject(ops, &buffer));

    try fixture.write("notes.txt", "from a terminal\n");
    try plainGit(fixture.root, &.{ "add", "notes.txt" });
    try plainGit(fixture.root, &.{ "commit", "-q", "-m", "a commit from a terminal" });
    try expectEqualStrings("a commit from a terminal", try headSubject(ops, &buffer));
    const log = try ops.history(allocator, .{});
    defer log.deinit();
    try expectEqual(@as(usize, 5), log.checkpoints.len);
    try expectEqual(api.HistoryKind.other, log.checkpoints[0].kind);
}

// ─── The strip sees other processes ─────────────────────
//
// `historyRevision()` is the one number the checkpoint strip polls. It used to
// move only on THIS session's history ops, so a checkpoint made by the CLI, a
// version saved by a terminal agent or a commit made with plain git stayed
// invisible to the strip until the editor happened to perform a history op of
// its own (found by the live run 2026-09-04). The watcher reads the refs now.

/// Scan twice (a change is reported once it held still for one interval) and
/// apply what was found, as the editor's top-of-frame `pump` does.
fn scanAndApply(session: *Session) !void {
    const watcher = session.watcher orelse return error.NoWatcher;
    watcher.scanOnce();
    watcher.scanOnce();
    session.applyFileChanges();
}

test "a version saved by another session on the same folder moves the revision the strip polls" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    try scanAndApply(fixture.session);
    const before = fixture.session.historyRevision();

    // `zigame version save` from a terminal: its own process, its own Session.
    {
        const other = try Session.open(allocator, std.testing.io, fixture.root);
        defer other.deinit();
        allocator.free(try other.ops().saveVersion(allocator, .{ .name = "from the terminal", .at = null }));
    }
    try scanAndApply(fixture.session);
    try expect(fixture.session.historyRevision() != before);
}

test "a checkpoint made by another session, and a commit made with plain git, each move the revision" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    try scanAndApply(fixture.session);

    var revision = fixture.session.historyRevision();
    {
        const other = try Session.open(allocator, std.testing.io, fixture.root);
        defer other.deinit();
        try other.loadDefaultScene();
        _ = try other.ops().spawn(.{ .name = "From the CLI", .components_json = "{}" });
        const made = try other.ops().checkpoint(allocator, .{ .summary = "a checkpoint from the CLI", .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, made);
    }
    try scanAndApply(fixture.session);
    try expect(fixture.session.historyRevision() != revision);

    revision = fixture.session.historyRevision();
    try fixture.write("notes.txt", "from a terminal\n");
    try plainGit(fixture.root, &.{ "add", "notes.txt" });
    try plainGit(fixture.root, &.{ "commit", "-q", "-m", "a commit from a terminal" });
    try scanAndApply(fixture.session);
    try expect(fixture.session.historyRevision() != revision);

    // A fork made elsewhere, never switched to: only a new branch ref.
    revision = fixture.session.historyRevision();
    try plainGit(fixture.root, &.{ "branch", "fork/elsewhere" });
    try scanAndApply(fixture.session);
    try expect(fixture.session.historyRevision() != revision);
}

test "the session's own history op moves the revision once, not again when the watcher sees its commit" {
    // Every checkpoint the editor makes would otherwise re-list the strip
    // twice: once for the op, once for the scan that saw the moved ref.
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    try scanAndApply(fixture.session);

    const before = fixture.session.historyRevision();
    _ = try fixture.ops().spawn(.{ .name = "Mine", .components_json = "{}" });
    allocator.free(try fixture.checkpoint("my own checkpoint", .direct_edit));
    allocator.free(try fixture.ops().saveVersion(allocator, .{ .name = "my own version", .at = null }));
    allocator.free(try fixture.ops().fork(allocator, .{ .name = "my own fork", .from = null }));
    const after_ops = fixture.session.historyRevision();
    try expectEqual(before +% 3, after_ops);

    try scanAndApply(fixture.session);
    try scanAndApply(fixture.session);
    try expectEqual(after_ops, fixture.session.historyRevision());
}

test "a switch or a detach made with plain git is seen by the next call" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();
    (try ops.history(allocator, .{})).deinit();

    // Another branch: the list names it, and the main line is still master.
    try plainGit(fixture.root, &.{ "switch", "-q", "-c", "elsewhere" });
    {
        const log = try ops.history(allocator, .{});
        defer log.deinit();
        try expectEqualStrings("elsewhere", log.branch);
        try expectEqualStrings("elsewhere", log.main_line);
    }

    // Detached: every call refuses, with the health read afresh.
    try plainGit(fixture.root, &.{ "switch", "-q", "--detach", "HEAD" });
    try expectError(error.DetachedHead, ops.history(allocator, .{}));
    try expectError(error.DetachedHead, ops.listVersions(allocator));

    // A merge left half-done: refused by name, then fine once it is gone.
    try plainGit(fixture.root, &.{ "switch", "-q", "master" });
    try fixture.write(".git/MERGE_HEAD", "0000000000000000000000000000000000000000\n");
    try expectError(error.OperationInProgress, ops.history(allocator, .{}));
    const marker = try std.fs.path.join(allocator, &.{ fixture.root, ".git", "MERGE_HEAD" });
    defer allocator.free(marker);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, marker);
    const log = try ops.history(allocator, .{});
    defer log.deinit();
    try expectEqualStrings("master", log.branch);
}

test "a repository moved away is refused again, and found again when it is back" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();
    (try ops.history(allocator, .{})).deinit();

    const dot_git = try std.fs.path.join(allocator, &.{ fixture.root, ".git" });
    defer allocator.free(dot_git);
    const away = try std.fs.path.join(allocator, &.{ fixture.root, ".git-away" });
    defer allocator.free(away);
    try renameRetrying(dot_git, away);
    try expectError(error.NotARepository, ops.history(allocator, .{}));
    try renameRetrying(away, dot_git);
    const log = try ops.history(allocator, .{});
    defer log.deinit();
    try expectEqual(@as(usize, 4), log.checkpoints.len);
}

test "every history op is in the next list, whatever the session remembers" {
    // One warm session through every door that changes what `history`
    // answers: each must move the revision the strip polls AND be in the very
    // next list. A cache that answered from memory would fail the second half.
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();
    var buffer: [128]u8 = undefined;
    var revision = fixture.session.historyRevision();

    // A checkpoint.
    _ = try ops.spawn(.{ .name = "Barrel", .components_json = "{}" });
    allocator.free(try fixture.checkpoint("add a barrel", .direct_edit));
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    try expectEqualStrings("edit: add a barrel", try headSubject(ops, &buffer));

    // Undo, then redo.
    Session.freeUndoResult(allocator, try fixture.session.undoLastCheckpoint(allocator));
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    try expect(std.mem.startsWith(u8, try headSubject(ops, &buffer), "Revert \"edit: add a barrel"));
    Session.freeRedoResult(allocator, try fixture.session.redoLastUndo(allocator));
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    try expect(read_redo: {
        const subject = try headSubject(ops, &buffer);
        break :read_redo history_mod.read(subject).direction == .applies and history_mod.read(subject).wrappers > 0;
    });

    // A version, then its deletion: the badge on HEAD's row comes and goes.
    const named = try ops.saveVersion(allocator, .{ .name = "barrel in", .at = null });
    allocator.free(named);
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    {
        const log = try ops.history(allocator, .{ .main_line = false });
        defer log.deinit();
        try expectEqual(@as(usize, 1), log.checkpoints[0].versions.len);
    }
    try ops.deleteVersion(allocator, "barrel in");
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    {
        const log = try ops.history(allocator, .{ .main_line = false });
        defer log.deinit();
        try expectEqual(@as(usize, 0), log.checkpoints[0].versions.len);
    }

    // A fork, a switch to it, a checkpoint on it, and making it the main line.
    const forked = try ops.fork(allocator, .{ .name = "try it" });
    allocator.free(forked);
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    const switched = try ops.switchTo(allocator, .{ .fork = "try-it", .choices = .{} });
    switched.deinit();
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    {
        const log = try ops.history(allocator, .{});
        defer log.deinit();
        try expectEqualStrings("fork/try-it", log.branch);
        try expectEqualStrings("master", log.main_line);
    }
    _ = try ops.spawn(.{ .name = "Crate on the fork", .components_json = "{}" });
    allocator.free(try fixture.checkpoint("crate on the fork", .agent_turn));
    revision = fixture.session.historyRevision();
    const promoted = try ops.makeMainLine(allocator, "try-it");
    promoted.deinit();
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    {
        const log = try ops.history(allocator, .{});
        defer log.deinit();
        try expectEqualStrings("master", log.branch);
        try expectEqualStrings("agent: crate on the fork", log.checkpoints[0].subject);
    }

    // A rollback, then back to the latest.
    const target = blk: {
        const log = try ops.history(allocator, .{ .main_line = false });
        defer log.deinit();
        break :blk try allocator.dupe(u8, log.checkpoints[2].id);
    };
    defer allocator.free(target);
    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .delete, .dirty = .discard } });
    rolled.deinit();
    try expect(fixture.session.historyRevision() != revision);
    revision = fixture.session.historyRevision();
    try expect(std.mem.startsWith(u8, try headSubject(ops, &buffer), history_mod.prefix.rollback));
    const returned = try ops.returnToLatest(allocator, .{ .deleted = .delete, .dirty = .discard });
    returned.deinit();
    try expect(fixture.session.historyRevision() != revision);
    const log = try ops.history(allocator, .{ .main_line = false });
    defer log.deinit();
    try expectEqual(api.HistoryKind.rollback, log.checkpoints[0].kind);
    // Back on the newest checkpoint: the tree is the promoted fork's tip.
    const newest = for (log.checkpoints) |checkpoint| {
        if (std.mem.eql(u8, checkpoint.subject, "agent: crate on the fork")) break checkpoint;
    } else return error.TestExpectedEqual;
    try expectEqualStrings(newest.id, log.effective_head);
}

test "history refuses a project that is not the root of its own repository" {
    if (!hasGit()) return error.SkipZigTest;
    // A session opens on any project folder; the history behind it does not.
    var bare = try Bare.init();
    defer bare.deinit();
    // That is how the project is, and no fault: nothing goes into the log.
    var line: [1024]u8 = undefined;
    _ = logging.last.take(&line);
    try expectError(error.NotARepository, bare.session.ops().history(allocator, .{}));
    try expectEqualStrings("", logging.last.take(&line));
}

test "a project without a history gets one that begins with what is there, and can undo from then on" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try Bare.init();
    defer bare.deinit();
    const ops = bare.session.ops();
    try bare.session.loadDefaultScene();
    _ = try ops.spawn(.{ .name = "Crate" });
    // An ignore file from before the engine's lines, and what it does not name.
    const ignore = "*.log\n";
    for ([_][2][]const u8{
        .{ ".gitignore", ignore },
        .{ "scripts/spin.lua", "-- before\n" },
        .{ ".zigame/update-key.secret", "for this computer alone" },
        .{ "dist/bare/bare.exe", "a built game" },
    }) |file| try bare.write(file[0], file[1]);

    const revision = bare.session.historyRevision();
    const first = try ops.startHistory(allocator);
    defer Session.freeCheckpointResult(allocator, first);
    try expect(bare.session.historyRevision() != revision);
    {
        const log = try ops.history(allocator, .{});
        defer log.deinit();
        try expectEqual(@as(usize, 1), log.checkpoints.len);
        try expectEqualStrings(first.commit, log.head);
        try expectEqual(api.HistoryKind.other, log.checkpoints[0].kind);
        try expectEqual(first.files_changed, @as(u32, @intCast(log.checkpoints[0].files.len)));
        const files = try bare.git(&.{ "ls-tree", "-r", "--name-only", "HEAD" });
        defer allocator.free(files);
        errdefer std.debug.print("in the first checkpoint:\n{s}\n", .{files});
        for ([_][]const u8{ "project.json", "scripts/spin.lua", ".gitignore" }) |path| try expect(left_out.hasLine(files, path));
        for ([_][]const u8{ ".zigame/update-key.secret", "dist/bare/bare.exe" }) |path| try expect(!left_out.hasLine(files, path));
    }
    // The open scene went to its file first, and no file of the project was
    // changed to leave the rest out.
    const scene = try bare.git(&.{ "show", "HEAD:scenes/main.json" });
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"Crate\"") != null);
    try bare.holds(".gitignore", ignore);

    // Undo would take every file away, so it stops here, now and after a change.
    try expectError(error.NotAnAgentCheckpoint, bare.session.undoLastCheckpoint(allocator));
    try bare.write("scripts/spin.lua", "-- after\n");
    const second = try ops.checkpoint(allocator, .{ .summary = "spin the other way" });
    defer Session.freeCheckpointResult(allocator, second);
    try expectEqual(@as(u32, 1), second.files_changed);
    const undone = try bare.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try bare.holds("scripts/spin.lua", "-- before\n");
    try expectError(error.NotAnAgentCheckpoint, bare.session.undoLastCheckpoint(allocator));
}

test "an agent that finds no history hears of start_history, and that answers with the first checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try Bare.init();
    defer bare.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: mcp_tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = bare.session.ops(), .project_dir = bare.root };

    try expect(std.mem.indexOf(u8, try callTool(ctx, "history"), "start_history") != null);
    try bare.write(".codex/config.toml", "[mcp_servers.mine.env]\n");
    const Answer = struct { commit: []const u8, files_changed: u32, kept_out: []const u8 = "" };
    const first = try std.json.parseFromSliceLeaky(Answer, arena, try callTool(ctx, "start_history"), .{});
    try expectEqualStrings("Kept out: .codex (it can hold keys)", first.kept_out);
    try expectEqual(@as(usize, 40), first.commit.len);
    try expect(first.files_changed > 0);
    try expect(std.mem.indexOf(u8, try callTool(ctx, "history"), first.commit[0..7]) != null);
    const again = try std.json.parseFromSliceLeaky(Answer, arena, try callTool(ctx, "start_history"), .{});
    try expectEqualStrings("", again.commit);
    try expectEqualStrings("", again.kept_out);
}

test "what a history that begins keeps out is said, and nothing of what the project's own .gitignore asks for" {
    if (!hasGit()) return error.SkipZigTest;
    const all = "Kept out: 2 .env files, .claude/settings.local.json, .codex (they can hold keys)";
    for ([_][2][]const u8{ .{ "*.log\n", all }, .{ "*\n!*/\n!*.*\n", "" } }) |case| for ([_]bool{ false, true }) |by_hand| {
        errdefer std.debug.print("with {s}, a git init by hand: {}\n", .{ case[0], by_hand });
        var bare = try Bare.init();
        defer bare.deinit();
        try bare.write(".gitignore", case[0]);
        for ([_][]const u8{ ".codex/config.toml", ".claude/settings.local.json", ".env", "server/.env.local" }) |path| try bare.write(path, "a server's key");
        if (by_hand) allocator.free(try bare.git(&.{ "init", "-q" }));
        const first = try bare.session.ops().startHistory(allocator);
        defer Session.freeCheckpointResult(allocator, first);
        const line = try std.fmt.allocPrint(allocator, "{f}", .{first.kept_out});
        defer allocator.free(line);
        try expectEqualStrings(case[1], line);
    };
}

test "a history that begins takes in no .env, not the checkpoint after it either, nor one that was staged by hand" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |staged| {
        errdefer std.debug.print("staged by hand: {}\n", .{staged});
        var bare = try Bare.init();
        defer bare.deinit();
        const keys = [_][]const u8{ ".env", ".env.local", "server/.env" };
        for (keys) |path| try bare.write(path, "API_KEY=for this person alone\n");
        const shared = [_][]const u8{ "server/.env.example", ".env.sample", ".env.template" };
        for (shared) |path| try bare.write(path, "API_KEY=\n");
        if (staged) for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "-A", "-f" } }) |words| allocator.free(try bare.git(words));
        const first = try bare.session.ops().startHistory(allocator);
        defer Session.freeCheckpointResult(allocator, first);
        try expectEqual(@as(usize, keys.len), first.kept_out.env_files);

        try bare.write("server/.env.production", "API_KEY=for this person alone\n");
        try bare.write("server/start.lua", "return {}\n");
        const second = try bare.session.ops().checkpoint(allocator, .{ .summary = "a server" });
        defer Session.freeCheckpointResult(allocator, second);
        const files = try bare.git(&.{ "log", "--all", "--name-only", "--format=" });
        defer allocator.free(files);
        errdefer std.debug.print("in the history:\n{s}\n", .{files});
        for ([_][]const u8{ "project.json", "server/start.lua" } ++ shared) |path| try expect(left_out.hasLine(files, path));
        for (keys ++ [_][]const u8{"server/.env.production"}) |path| {
            try expect(!left_out.hasLine(files, path));
            try expect(bare.has(path));
        }
    }
}

test "a history that begins leaves out what an agent CLI has set further down, and a .env by any of its names" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |staged| {
        errdefer std.debug.print("staged by hand: {}\n", .{staged});
        var bare = try Bare.init();
        defer bare.deinit();
        const keys = [_][]const u8{ "packages/x/.codex/config.toml", "packages/x/.claude/settings.local.json", "packages/x/.agents/mcp_config.json", ".envrc", "server/prod.env" };
        const shared = [_][]const u8{ "packages/x/.claude/commands/a.md", "scripts/_agents/helper.lua", "server/example.env" };
        for (keys ++ shared) |path| try bare.write(path, "a key\n");
        if (staged) for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "-A", "-f" } }) |words| allocator.free(try bare.git(words));
        Session.freeCheckpointResult(allocator, try bare.session.ops().startHistory(allocator));
        const files = try bare.git(&.{"ls-files"});
        defer allocator.free(files);
        errdefer std.debug.print("in the history:\n{s}\n", .{files});
        for (shared) |path| try expect(left_out.hasLine(files, path));
        for (keys) |path| {
            try expect(!left_out.hasLine(files, path));
            try expect(bare.has(path));
        }
    }
}

/// The text a tool without arguments answers with.
fn callTool(ctx: mcp_tools.Context, name: []const u8) ![]const u8 {
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try mcp_tools.call(ctx, name, null, &out, &problem);
    const Reply = struct { content: []const struct { text: []const u8 = "" } };
    const reply = try std.json.parseFromSliceLeaky(Reply, ctx.arena, document.written(), .{ .ignore_unknown_fields = true });
    return reply.content[reply.content.len - 1].text;
}

test "a project that has a history keeps it when somebody asks for one" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    const ops = fixture.ops();
    const before = try ops.history(allocator, .{});
    defer before.deinit();
    const revision = fixture.session.historyRevision();

    const answer = try ops.startHistory(allocator);
    defer Session.freeCheckpointResult(allocator, answer);
    try expectEqualStrings("", answer.commit);
    try expectEqual(revision, fixture.session.historyRevision());
    const after = try ops.history(allocator, .{});
    defer after.deinit();
    try expectEqual(before.checkpoints.len, after.checkpoints.len);
    try expectEqualStrings(before.head, after.head);
}

test "a history begins in a repository that has no commit yet, and its settings stay" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try Bare.init();
    defer bare.deinit();
    const ops = bare.session.ops();
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "symbolic-ref", "HEAD", "refs/heads/trunk" }, &.{ "config", "core.autocrlf", "input" } }) |words| {
        allocator.free(try bare.git(words));
    }
    const answer = try ops.startHistory(allocator);
    defer Session.freeCheckpointResult(allocator, answer);
    const log = try ops.history(allocator, .{});
    defer log.deinit();
    try expectEqual(@as(usize, 1), log.checkpoints.len);
    try expectEqualStrings(answer.commit, log.head);
    try expectEqualStrings("trunk", log.branch);
    const setting = try bare.git(&.{ "config", "--get", "core.autocrlf" });
    defer allocator.free(setting);
    try expectEqualStrings("input\n", setting);
}

test "a history that could not begin leaves the project without one, and nothing in the way of the next try" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try Bare.init();
    defer bare.deinit();
    const ops = bare.session.ops();
    // Git leaves everything out, so there is nothing for a first checkpoint.
    try bare.write(".gitignore", "*\n");
    try expectError(error.GitFailed, ops.startHistory(allocator));
    try expectError(error.NotARepository, ops.history(allocator, .{}));
    for ([_][]const u8{ ".git", ".zigame/beginning" }) |path| try expect(!bare.has(path));
    try bare.write(".gitignore", ".zigame/\n");
    const answer = try ops.startHistory(allocator);
    defer Session.freeCheckpointResult(allocator, answer);
    try expect(answer.files_changed > 0);
}

test "a .git that git cannot read is somebody's history: it is refused, and no other begins over it" {
    if (!hasGit()) return error.SkipZigTest;
    // What was a repository and lost its HEAD, and a working copy whose
    // repository is somewhere else now.
    for ([_][2][]const u8{
        .{ ".git/objects/pack/pack-1.pack", "years of work" },
        .{ ".git", "gitdir: ../moved/.git/worktrees/bare\n" },
    }) |file| {
        var bare = try Bare.init();
        defer bare.deinit();
        const ops = bare.session.ops();
        try bare.write(file[0], file[1]);
        try expectError(error.GitFailed, ops.history(allocator, .{}));
        try expectError(error.GitFailed, ops.startHistory(allocator));
        try bare.holds(file[0], file[1]);
        try expect(!bare.has(".git/HEAD"));
    }
}

test "a history that begins in a folder of a bigger repository leaves that one alone" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try Bare.init();
    defer bare.deinit();
    const outer = std.fs.path.dirname(bare.root).?;
    try bare.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "the bigger one\n" });
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "notes.txt" }, &.{ "commit", "-q", "-m", "notes" } }) |words| {
        allocator.free(try gitIn(outer, words));
    }
    const before = try gitIn(outer, &.{ "log", "--all", "--format=%H %s" });
    defer allocator.free(before);

    try expectError(error.NotARepository, bare.session.ops().history(allocator, .{}));
    const answer = try bare.session.ops().startHistory(allocator);
    defer Session.freeCheckpointResult(allocator, answer);

    const after = try gitIn(outer, &.{ "log", "--all", "--format=%H %s" });
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    const staged = try gitIn(outer, &.{ "diff", "--cached", "--name-only" });
    defer allocator.free(staged);
    try expectEqualStrings("", staged);
}

/// `git <words>` at `root`, its own repository or none; what it printed.
/// Caller frees.
fn gitIn(root: []const u8, words: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "git", "-c", "user.name=zigame", "-c", "user.email=zigame@localhost" });
    try argv.appendSlice(allocator, words);
    const result = try git_process.run(allocator, std.testing.io, root, argv.items);
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (!result.term.success()) {
        std.debug.print("git {s}: {s}\n", .{ words[0], result.stderr });
        return error.GitFailed;
    }
    return result.stdout;
}

/// A project with no git repository (the one state every history call refuses).
const Bare = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Bare {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "bare" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "bare", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Bare) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn git(self: *Bare, words: []const []const u8) ![]u8 {
        return gitIn(self.root, words);
    }

    fn write(self: *Bare, relative: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn has(self: *Bare, relative: []const u8) bool {
        const path = std.fs.path.join(allocator, &.{ self.root, relative }) catch return false;
        defer allocator.free(path);
        std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
        return true;
    }

    /// The file is there and says exactly `data`.
    fn holds(self: *Bare, relative: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
        defer allocator.free(text);
        try expectEqualStrings(data, text);
    }
};

test "the key that signs updates is in no checkpoint, whatever the project's own .gitignore says and whatever was staged before" {
    if (!hasGit()) return error.SkipZigTest;
    const Begun = enum { from_nothing, staged_by_hand, by_a_turn, staged_before_a_turn, staged_in_a_history };
    // "Nothing, and then what has an ending", and one that says nothing of it.
    for ([_][]const u8{ "*\n!*/\n!*.*\n", "*.log\n" }) |ignore| for (std.enums.values(Begun)) |begun| {
        errdefer std.debug.print("begun {t}, with {s}\n", .{ begun, ignore });
        var bare = try Bare.init();
        defer bare.deinit();
        const key = "for this computer alone";
        try bare.write(".gitignore", ignore);
        if (begun != .from_nothing) allocator.free(try bare.git(&.{ "init", "-q" }));
        if (begun == .staged_in_a_history) for ([_][]const []const u8{ &.{ "add", "project.json" }, &.{ "commit", "-q", "-m", "by hand" } }) |words| allocator.free(try bare.git(words));
        try bare.write(".zigame/update-key.secret", key);
        if (begun != .from_nothing and begun != .by_a_turn) allocator.free(try bare.git(&.{ "add", "-A" }));
        if (begun == .from_nothing or begun == .staged_by_hand) Session.freeCheckpointResult(allocator, try bare.session.ops().startHistory(allocator));
        try bare.write("scripts/spin.lua", "-- the next piece of work\n");
        Session.freeCheckpointResult(allocator, try bare.session.ops().checkpoint(allocator, .{ .summary = "spin" }));

        const files = try bare.git(&.{ "log", "--all", "--name-only", "--format=" });
        defer allocator.free(files);
        errdefer std.debug.print("in the history:\n{s}\n", .{files});
        try expect(left_out.hasLine(files, "scripts/spin.lua"));
        try expect(std.mem.indexOf(u8, files, ".zigame/") == null);
        try bare.holds(".zigame/update-key.secret", key);
    };
}

test "a rollback, or a way back to the latest, that saves first takes no key into the history, and leaves it on the disk" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |staged_by_hand| for ([_]bool{ false, true }) |to_the_latest| {
        errdefer std.debug.print("staged by hand: {}, to the latest: {}\n", .{ staged_by_hand, to_the_latest });
        var bare = try Bare.init();
        defer bare.deinit();
        const ops = bare.session.ops();
        // Commits that no checkpoint of this zigame made, so nothing has kept `.zigame/` out yet.
        try bare.write(".gitignore", "*\n!*/\n!*.*\n");
        allocator.free(try bare.git(&.{ "init", "-q" }));
        for ([_][]const u8{ "-- one\n", "-- two\n" }) |text| {
            try bare.write("scripts/spin.lua", text);
            for ([_][]const []const u8{ &.{ "add", "project.json", "scripts", ".gitignore" }, &.{ "commit", "-q", "-m", "agent: spin" } }) |words| allocator.free(try bare.git(words));
        }
        const first = try bare.git(&.{ "rev-parse", "HEAD~1" });
        defer allocator.free(first);
        const id = std.mem.trim(u8, first, "\r\n ");
        if (to_the_latest) (try ops.rollback(allocator, .{ .id = id, .choices = .{ .deleted = .delete, .dirty = .discard } })).deinit();
        try expect(!bare.has(".zigame/.gitignore"));

        const key = "for this computer alone";
        try bare.write(".zigame/update-key.secret", key);
        try bare.write("scripts/spin.lua", "-- three\n");
        if (staged_by_hand) allocator.free(try bare.git(&.{ "add", "-A" }));
        const save_first: api.RollbackChoices = .{ .deleted = .delete, .dirty = .save_first };
        const moved = if (to_the_latest) try ops.returnToLatest(allocator, save_first) else try ops.rollback(allocator, .{ .id = id, .choices = save_first });
        defer moved.deinit();

        const files = try bare.git(&.{ "log", "--all", "--name-only", "--format=" });
        defer allocator.free(files);
        errdefer std.debug.print("in the history:\n{s}\n", .{files});
        try expect(std.mem.indexOf(u8, files, ".zigame/") == null);
        try bare.holds(".zigame/update-key.secret", key);
        const saved = try bare.git(&.{ "log", "--all", "-S", "-- three", "--format=%s", "--", "scripts/spin.lua" });
        defer allocator.free(saved);
        try expect(std.mem.indexOf(u8, saved, "edit: saved before") != null);
    };
}

test "a history that is begun here leaves out every agent's settings, which can hold a server's key, and takes in what they share" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |staged_by_hand| {
        errdefer std.debug.print("staged by hand: {}\n", .{staged_by_hand});
        var bare = try Bare.init();
        defer bare.deinit();
        const key = "{\"env\":{\"API_KEY\":\"for this person alone\"}}";
        const settings = settings: {
            var paths: std.EnumArray(Provider, []const u8) = .initUndefined();
            for (std.enums.values(Provider)) |provider| paths.set(provider, switch (provider) {
                .claude => ".claude/settings.local.json",
                .codex => ".codex/config.toml",
                .gemini => ".gemini/settings.json",
                .antigravity => ".agents/mcp_config.json",
            });
            break :settings paths;
        };
        for (settings.values) |path| try bare.write(path, key);
        // The other names of Antigravity's folder.
        const others = [_][]const u8{ ".agent/mcp_config.json", "_agents/mcp_config.json", "_agent/mcp_config.json", ".antigravity/settings.json" };
        for (others) |path| try bare.write(path, key);
        try bare.write(".claude/commands/tidy.md", "Tidy the level.\n");
        if (staged_by_hand) {
            allocator.free(try bare.git(&.{ "init", "-q" }));
            allocator.free(try bare.git(&.{ "add", "-A" }));
        }
        Session.freeCheckpointResult(allocator, try bare.session.ops().startHistory(allocator));
        for (settings.values) |path| try bare.write(path, key ++ "\n");
        try bare.write("scripts/spin.lua", "-- the next piece of work\n");
        Session.freeCheckpointResult(allocator, try bare.session.ops().checkpoint(allocator, .{ .summary = "spin" }));

        const files = try bare.git(&.{ "log", "--all", "--name-only", "--format=" });
        defer allocator.free(files);
        errdefer std.debug.print("in the history:\n{s}\n", .{files});
        for (settings.values) |path| {
            try expect(!left_out.hasLine(files, path));
            try bare.holds(path, key ++ "\n");
        }
        for (others) |path| try expect(!left_out.hasLine(files, path));
        for ([_][]const u8{ ".claude/commands/tidy.md", "AGENTS.md", "scripts/spin.lua" }) |path| try expect(left_out.hasLine(files, path));
    }
}

test "Undo leaves the commit a history begins with, also when a turn made it" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try Bare.init();
    defer bare.deinit();
    const ops = bare.session.ops();
    // A repository without a commit, which nothing of ours began.
    allocator.free(try bare.git(&.{ "init", "-q" }));
    Session.freeCheckpointResult(allocator, try ops.checkpoint(allocator, .{ .summary = "the first turn" }));
    try expectError(error.NotAnAgentCheckpoint, bare.session.undoLastCheckpoint(allocator));
    try expect(bare.has("project.json"));
    {
        // The button says the same.
        const log = try ops.history(allocator, .{});
        defer log.deinit();
        try expectEqual(@as(?usize, null), (try log.stack(allocator)).undo);
    }
    try bare.write("scripts/spin.lua", "-- the second turn\n");
    Session.freeCheckpointResult(allocator, try ops.checkpoint(allocator, .{ .summary = "spin" }));
    Session.freeUndoResult(allocator, try bare.session.undoLastCheckpoint(allocator));
    try expect(!bare.has("scripts/spin.lua"));
    try expect(bare.has("project.json"));
    try expectError(error.NotAnAgentCheckpoint, bare.session.undoLastCheckpoint(allocator));
}

// ─── A `.env` that no checkpoint holds, in a history that held one ────────

const env_files = [_][]const u8{ ".env", "server/.env.local" };
const old_key = "API_KEY=the old one\n";
const new_key = "API_KEY=the new one\n";

/// **What somebody has who did as `zigame check` says**: a checkpoint took two
/// `.env` files, the next one let go of them, and the keys in them are new since.
/// `scripts/a.lua` is `-- 1`, `-- 2` and `-- 3` in the three checkpoints after the
/// first. Git has not been told that a `.env` stays out, as an older zigame left it.
fn heldOnce() !Bare {
    var bare = try Bare.init();
    errdefer bare.deinit();
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "symbolic-ref", "HEAD", "refs/heads/master" }, &.{ "config", "core.autocrlf", "false" } }) |words| allocator.free(try bare.git(words));
    try save(&bare, "a game");
    for (env_files) |path| try bare.write(path, old_key);
    allocator.free(try bare.git(&([_][]const u8{ "add", "-f", "--" } ++ env_files)));
    try bare.write("scripts/a.lua", "-- 1\n");
    try save(&bare, "a server");
    allocator.free(try bare.git(&([_][]const u8{ "rm", "-q", "--cached", "--" } ++ env_files)));
    try bare.write("scripts/a.lua", "-- 2\n");
    try save(&bare, "no key in the history");
    try bare.write("scripts/a.lua", "-- 3\n");
    try save(&bare, "more of the server");
    for (env_files) |path| try bare.write(path, new_key);
    try bare.write(".git/info/exclude", "# mine\n");
    return bare;
}

fn save(bare: *Bare, summary: []const u8) !void {
    Session.freeCheckpointResult(allocator, try bare.session.ops().checkpoint(allocator, .{ .summary = summary }));
}

/// The new keys are on the disk byte for byte, Git does not track them, and
/// nothing else is left half done.
fn keysStay(bare: *Bare) !void {
    for (env_files) |path| try bare.holds(path, new_key);
    for ([_][]const []const u8{ &([_][]const u8{ "ls-files", "--" } ++ env_files), &.{ "status", "--porcelain", "--untracked-files=no" } }) |words| {
        const said = try bare.git(words);
        defer allocator.free(said);
        try expectEqualStrings("", said);
    }
    try expect(!bare.has(".zigame/undo.patch"));
}

test "Undo and Redo leave a .env that no checkpoint holds as it is, whatever they take back" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try heldOnce();
    defer bare.deinit();
    for ([_][]const u8{ "-- 2\n", "-- 1\n" }) |text| {
        Session.freeUndoResult(allocator, try bare.session.undoLastCheckpoint(allocator));
        try bare.holds("scripts/a.lua", text);
        try keysStay(&bare);
        // Written again as it was, as an editor does that saves: no change to Git.
        const path = try std.fs.path.join(allocator, &.{ bare.root, "scripts/a.lua" });
        defer allocator.free(path);
        const file = try std.Io.Dir.cwd().openFile(std.testing.io, path, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s } } });
    }

    // One that Git cannot do changes nothing: this is where a revert that is
    // given up would take the file away.
    try bare.write("scripts/a.lua", "-- not in a checkpoint yet\n");
    try expectError(error.GitFailed, bare.session.undoLastCheckpoint(allocator));
    try bare.holds("scripts/a.lua", "-- not in a checkpoint yet\n");
    for (env_files) |path| try bare.holds(path, new_key);
    try bare.write("scripts/a.lua", "-- 1\n");

    Session.freeUndoResult(allocator, try bare.session.undoLastCheckpoint(allocator));
    try expect(!bare.has("scripts/a.lua"));
    try keysStay(&bare);
    for ([_][]const u8{ "-- 1\n", "-- 2\n", "-- 3\n" }) |text| {
        Session.freeRedoResult(allocator, try bare.session.redoLastUndo(allocator));
        try bare.holds("scripts/a.lua", text);
        try keysStay(&bare);
    }
}

test "a rollback and the way back leave a .env that no checkpoint holds as it is" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try heldOnce();
    defer bare.deinit();
    const ops = bare.session.ops();
    {
        const plan = try ops.planRollback(allocator, "HEAD~2");
        defer plan.deinit();
        try expectEqual(@as(usize, 0), plan.restored.len);
        try expectEqual(@as(usize, 1), plan.modified.len);
    }
    const rolled = try ops.rollback(allocator, .{ .id = "HEAD~2" });
    defer rolled.deinit();
    try expectEqual(@as(usize, 0), rolled.restored.len);
    try bare.holds("scripts/a.lua", "-- 1\n");
    try keysStay(&bare);
    const back = try ops.returnToLatest(allocator, .{});
    defer back.deinit();
    try bare.holds("scripts/a.lua", "-- 3\n");
    try keysStay(&bare);
}

test "a switch to a fork, or a restore, that would write over a .env no checkpoint holds changes nothing until it is moved away" {
    if (!hasGit()) return error.SkipZigTest;
    var bare = try heldOnce();
    defer bare.deinit();
    const ops = bare.session.ops();
    allocator.free(try ops.fork(allocator, .{ .name = "older", .from = "HEAD~2" }));
    const answers: api.RollbackChoices = .{ .deleted = .keep_aside, .dirty = .save_first };
    try expectError(error.EnvInTheWay, ops.switchTo(allocator, .{ .fork = "older", .choices = answers }));
    try bare.holds("scripts/a.lua", "-- 3\n");
    try keysStay(&bare);
    const at = try bare.git(&.{ "symbolic-ref", "HEAD" });
    defer allocator.free(at);
    try expectEqualStrings("refs/heads/master", std.mem.trim(u8, at, "\r\n "));

    try moveKeysAway(&bare);
    (try ops.switchTo(allocator, .{ .fork = "older", .choices = answers })).deinit();
    try bare.holds("scripts/a.lua", "-- 1\n");
    for (env_files) |path| try bare.holds(path, old_key);

    // Back, the fork's own are kept aside, and new ones are written.
    const back = try ops.switchTo(allocator, .{ .fork = "master", .choices = answers });
    defer back.deinit();
    for (env_files) |path| {
        try expect(!bare.has(path));
        try bare.write(path, new_key);
    }
    const aside = back.aside orelse return error.NoAsideSet;
    try expectError(error.EnvInTheWay, ops.restoreAside(allocator, aside));
    try keysStay(&bare);
    try moveKeysAway(&bare);
    const restored = try ops.restoreAside(allocator, aside);
    defer restored.deinit();
    try expectEqual(@as(usize, env_files.len), restored.restored.len);
    try expect(restored.commit.len > 0);
    for (env_files) |path| try bare.holds(path, old_key);
}

fn moveKeysAway(bare: *Bare) !void {
    for (env_files) |file| try moveAway(bare, file);
}

fn moveAway(bare: *Bare, file: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ bare.root, file });
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
}

// ─── A `.env` that was let go of, and no checkpoint made since ────────────

/// **Somebody who does as `zigame check` says, halfway**: the history holds a
/// `.env`, `git rm --cached` let go of it, and the key in it is new since. The fork
/// `older` holds the file too, as HEAD has it (`same`) or as it was before.
fn letGo(same: bool) !Bare {
    var bare = try Bare.init();
    errdefer bare.deinit();
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "symbolic-ref", "HEAD", "refs/heads/master" }, &.{ "config", "core.autocrlf", "false" } }) |words| allocator.free(try bare.git(words));
    try save(&bare, "a game");
    try bare.write(".env", old_key);
    allocator.free(try bare.git(&.{ "add", "-f", "--", ".env" }));
    try bare.write("scripts/a.lua", "-- 1\n");
    try save(&bare, "a server");
    allocator.free(try bare.session.ops().fork(allocator, .{ .name = "older", .from = "HEAD" }));
    if (!same) try bare.write(".env", "API_KEY=the second one\n");
    try bare.write("scripts/a.lua", "-- 2\n");
    try save(&bare, "more of the server");
    allocator.free(try bare.git(&.{ "rm", "-q", "--cached", "--", ".env" }));
    try bare.write(".env", new_key);
    try bare.write(".git/info/exclude", "# mine\n");
    return bare;
}

const lose_nothing: api.RollbackChoices = .{ .deleted = .keep_aside, .dirty = .save_first };

test "a switch that saves first looks once more, and writes over no .env that was let go of since the last checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]bool{ true, false }) |same| {
        errdefer std.debug.print("the fork's is the last checkpoint's: {}\n", .{same});
        var bare = try letGo(same);
        defer bare.deinit();
        const ops = bare.session.ops();
        const before = bare.session.history_changed;
        try expectError(error.EnvInTheWay, ops.switchTo(allocator, .{ .fork = "older", .choices = lose_nothing }));
        try bare.holds(".env", new_key);
        try bare.holds("scripts/a.lua", "-- 2\n");
        // What was saved first stays a checkpoint, and the list of them is read again.
        const subject = try bare.git(&.{ "log", "-1", "--format=%s", "master" });
        defer allocator.free(subject);
        try std.testing.expectStringStartsWith(subject, "edit: saved before switching to");
        try expect(bare.session.history_changed != before);

        try moveAway(&bare, ".env");
        (try ops.switchTo(allocator, .{ .fork = "older", .choices = lose_nothing })).deinit();
        try bare.holds(".env", old_key);
        try bare.holds("scripts/a.lua", "-- 1\n");
    }
}

test "a rollback that saves first, and Undo, leave a .env that was let go of since the last checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]bool{ true, false }) |same| {
        errdefer std.debug.print("the fork's is the last checkpoint's: {}\n", .{same});
        var bare = try letGo(same);
        defer bare.deinit();
        // Undo takes nothing back while something is unsaved.
        if (bare.session.undoLastCheckpoint(allocator)) |done| Session.freeUndoResult(allocator, done) else |_| {}
        try bare.holds(".env", new_key);
        (try bare.session.ops().rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
        try bare.holds(".env", new_key);
        try bare.holds("scripts/a.lua", "-- 1\n");
    }
}

test "Discard, in a switch and in a rollback, writes over no .env that is in no checkpoint as it is now" {
    if (!hasGit()) return error.SkipZigTest;
    const throw_away: api.RollbackChoices = .{ .deleted = .keep_aside, .dirty = .discard };
    // Let go of since the last checkpoint, or let go of in it and staged by hand since.
    for ([_]bool{ false, true }) |staged| for ([_]bool{ false, true }) |switches| {
        errdefer std.debug.print("staged by hand: {}, a switch: {}\n", .{ staged, switches });
        var bare = try letGo(false);
        defer bare.deinit();
        const ops = bare.session.ops();
        if (staged) {
            try save(&bare, "no key in the history");
            allocator.free(try bare.git(&.{ "add", "-f", "--", ".env" }));
        }
        const older = if (staged) "HEAD~2" else "HEAD~1";
        const before = try bare.git(&.{ "status", "--porcelain" });
        defer allocator.free(before);
        if (switches)
            try expectError(error.EnvInTheWay, ops.switchTo(allocator, .{ .fork = "older", .choices = throw_away }))
        else
            try expectError(error.EnvInTheWay, ops.rollback(allocator, .{ .id = older, .choices = throw_away }));
        try bare.holds(".env", new_key);
        try bare.holds("scripts/a.lua", "-- 2\n");
        const after = try bare.git(&.{ "status", "--porcelain" });
        defer allocator.free(after);
        try expectEqualStrings(before, after);

        // Out of the way, it stands in nobody's.
        try moveAway(&bare, ".env");
        if (switches)
            (try ops.switchTo(allocator, .{ .fork = "older", .choices = throw_away })).deinit()
        else
            (try ops.rollback(allocator, .{ .id = older, .choices = throw_away })).deinit();
        try bare.holds("scripts/a.lua", "-- 1\n");
    };
}

test "Discard writes over no .env made anew after a rename, and deletes no folder that is called so now" {
    if (!hasGit()) return error.SkipZigTest;
    const throw_away: api.RollbackChoices = .{ .deleted = .keep_aside, .dirty = .discard };
    for ([_]bool{ false, true }) |folder| for ([_]bool{ false, true }) |switches| {
        errdefer std.debug.print("a folder: {}, a switch: {}\n", .{ folder, switches });
        var bare = try letGo(false);
        defer bare.deinit();
        const ops = bare.session.ops();
        if (folder) {
            try moveAway(&bare, ".env");
            try bare.write(".env/server", new_key);
        } else {
            // As `git mv .env .env.old` leaves it.
            try bare.write(".env.old", "API_KEY=the second one\n");
            allocator.free(try bare.git(&.{ "add", "-f", "--", ".env.old" }));
        }
        if (switches)
            try expectError(error.EnvInTheWay, ops.switchTo(allocator, .{ .fork = "older", .choices = throw_away }))
        else
            try expectError(error.EnvInTheWay, ops.rollback(allocator, .{ .id = "HEAD~1", .choices = throw_away }));
        try bare.holds(if (folder) ".env/server" else ".env", new_key);
        try bare.holds("scripts/a.lua", "-- 2\n");
    };
}

test "no write of the history takes the key that signs updates from the disk, or puts an older one there" {
    if (!hasGit()) return error.SkipZigTest;
    const Write = enum { undo, redo, rollback, latest, another_line, aside };
    const key = ".zigame/update-key.secret";
    for (std.enums.values(Write)) |write| {
        errdefer std.debug.print("by {t}\n", .{write});
        var bare = try Bare.init();
        defer bare.deinit();
        const ops = bare.session.ops();
        for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "symbolic-ref", "HEAD", "refs/heads/master" } }) |words| allocator.free(try bare.git(words));
        try save(&bare, "a game");
        allocator.free(try ops.fork(allocator, .{ .name = "without", .from = "HEAD" }));
        // As somebody's `git add -f` leaves it, or an older zigame.
        try bare.write(key, "the first key");
        try bare.write("scripts/a.lua", "-- 1\n");
        allocator.free(try bare.git(&.{ "add", "-f", "--", key, "scripts/a.lua" }));
        allocator.free(try bare.git(&.{ "commit", "-q", "-m", "agent: a server" }));

        const lose: api.RollbackChoices = .{ .deleted = .delete, .dirty = .discard };
        var now: []const u8 = "the first key";
        switch (write) {
            .undo => Session.freeUndoResult(allocator, try bare.session.undoLastCheckpoint(allocator)),
            .rollback => (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose })).deinit(),
            .another_line => (try ops.switchTo(allocator, .{ .fork = "without", .choices = lose })).deinit(),
            .redo, .latest, .aside => {
                if (write == .redo) Session.freeUndoResult(allocator, try bare.session.undoLastCheckpoint(allocator));
                const back = if (write != .redo) try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = .{ .deleted = .keep_aside, .dirty = .discard } }) else null;
                defer if (back) |result| result.deinit();
                // Nobody else has this one.
                now = "a key made since";
                try bare.write(key, now);
                switch (write) {
                    .redo => Session.freeRedoResult(allocator, try bare.session.redoLastUndo(allocator)),
                    .latest => (try ops.returnToLatest(allocator, lose)).deinit(),
                    else => (try ops.restoreAside(allocator, back.?.aside orelse return error.NoAsideSet)).deinit(),
                }
            },
        }
        try bare.holds(key, now);
        try expectEqual(write == .redo or write == .latest or write == .aside, bare.has("scripts/a.lua"));
    }
}
