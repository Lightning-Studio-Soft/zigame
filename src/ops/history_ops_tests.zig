//! The checkpoint history through the `ops` door (docs/HISTORY.md → "How it is
//! wired"). Real `git` in a throwaway project, like `history_tests.zig` — what
//! is tested here is the part the model cannot test itself: that a session's
//! live world follows the files after a rollback, that a working-tree write
//! refuses while Play is on, and that the refusals survive the trip through
//! `api.Ops`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const history_mod = @import("../history/history.zig");
const git_process = @import("../util/git_process.zig");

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
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
        project.deinit();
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
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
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
    try expectError(error.NotARepository, bare.session.ops().history(allocator, .{}));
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
};
