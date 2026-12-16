//! Undo and redo (docs/TESTING.md). These tests run real
//! `git` in a temporary project, which is what makes them worth having: the
//! contract is "history stays linear and a redo is itself undoable", and only
//! git can confirm that.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// A git-initialised project with its default scene loaded.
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
        // The git objects git writes are read-only on Windows; a failed cleanup
        // must not fail the test.
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// The scene file's bytes right now. Caller frees.
    fn sceneBytes(self: *Fixture) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.root, "scenes/main.json" });
        defer allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
    }
};

/// True when this machine has a usable `git` (CI and the dev box do; a bare
/// container may not). A test that cannot run git is skipped, not failed.
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

test "undo then redo restores the scene byte for byte, and the digest with it" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();

    const before_bytes = try fixture.sceneBytes();
    defer allocator.free(before_bytes);
    const before_digest = fixture.session.stateDigest();

    _ = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    const checkpoint = try ops.checkpoint(allocator, .{ .summary = "add a crate" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    try expect(checkpoint.commit.len > 0);
    const after_bytes = try fixture.sceneBytes();
    defer allocator.free(after_bytes);
    const after_digest = fixture.session.stateDigest();
    try expect(!std.mem.eql(u8, before_bytes, after_bytes));

    // Undo: the file and the live world go back.
    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    const undone_bytes = try fixture.sceneBytes();
    defer allocator.free(undone_bytes);
    try expectEqualStrings(before_bytes, undone_bytes);
    try expectEqual(before_digest, fixture.session.stateDigest());

    // Redo: byte for byte back to the checkpoint, and the same digest.
    const redone = try fixture.session.redoLastUndo(allocator);
    defer Session.freeRedoResult(allocator, redone);
    try expect(std.mem.startsWith(u8, redone.subject, Session.checkpoint_prefix));
    try expect(std.mem.indexOf(u8, redone.subject, "add a crate") != null);
    const redone_bytes = try fixture.sceneBytes();
    defer allocator.free(redone_bytes);
    try expectEqualStrings(after_bytes, redone_bytes);
    try expectEqual(after_digest, fixture.session.stateDigest());
}

test "a redo is itself undoable, so Ctrl+Z and Ctrl+Y go back and forth" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const before = fixture.session.stateDigest();

    _ = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{}}" });
    const checkpoint = try ops.checkpoint(allocator, .{ .summary = "add a crate" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    const after = fixture.session.stateDigest();

    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    const redone = try fixture.session.redoLastUndo(allocator);
    defer Session.freeRedoResult(allocator, redone);
    try expectEqual(after, fixture.session.stateDigest());

    // The redo commit is a `Revert "Revert "agent: …""`, which is itself an
    // undo — so undoing again takes the crate away one more time.
    const second_undo = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, second_undo);
    try expectEqual(before, fixture.session.stateDigest());
}

test "redo refuses when the last commit is not an undo" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();

    // HEAD is the project's own first commit.
    try expectError(error.NotAnUndo, fixture.session.redoLastUndo(allocator));

    // …and after a checkpoint it is that checkpoint, which is also not an undo.
    _ = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{}}" });
    const checkpoint = try ops.checkpoint(allocator, .{ .summary = "add a crate" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    try expectError(error.NotAnUndo, fixture.session.redoLastUndo(allocator));
}

test "redo refuses when the working tree is dirty, and changes nothing" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    _ = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{}}" });
    const checkpoint = try ops.checkpoint(allocator, .{ .summary = "add a crate" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);

    // A hand edit to a tracked file: a revert over it would stop in a conflict.
    const path = try std.fs.path.join(allocator, &.{ fixture.root, "scenes/main.json" });
    defer allocator.free(path);
    const original = try fixture.sceneBytes();
    defer allocator.free(original);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "{\"zigame_scene\":1,\"entities\":[]}\n" });

    try expectError(error.WorkingTreeDirty, fixture.session.redoLastUndo(allocator));
    // Nothing was touched: the hand edit is still there, no revert in progress.
    const still = try fixture.sceneBytes();
    defer allocator.free(still);
    try expectEqualStrings("{\"zigame_scene\":1,\"entities\":[]}\n", still);
}

// ─── The stack, three deep ───────────────────────────────────────
//
// One undo is a `git revert`, so HEAD after it is a `Revert "…"` — which is
// exactly why reading HEAD alone made Ctrl+Z alternate with Ctrl+Y instead of
// repeating. These tests hold the stack contract: N undos walk back N
// checkpoints, N redos walk forward again, and a new checkpoint ends the redo
// run.

/// Spawn one entity and checkpoint it as a direct edit; answer the scene file
/// as it stands afterwards (caller frees).
fn edit(fixture: *Fixture, name: []const u8) ![]u8 {
    _ = try fixture.ops().spawn(.{ .name = name, .components_json = "{\"Transform\":{}}" });
    const checkpoint = try fixture.ops().checkpoint(allocator, .{ .summary = name, .kind = .direct_edit });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    try expect(checkpoint.commit.len > 0);
    return fixture.sceneBytes();
}

test "three checkpoints undo three times, each landing on the state before it" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const scene_0 = try fixture.sceneBytes();
    defer allocator.free(scene_0);
    const scene_1 = try edit(&fixture, "Alpha");
    defer allocator.free(scene_1);
    const scene_2 = try edit(&fixture, "Beta");
    defer allocator.free(scene_2);
    const scene_3 = try edit(&fixture, "Gamma");
    defer allocator.free(scene_3);
    const digest_3 = fixture.session.stateDigest();

    // Three undos. The second and third are the ones that used to report
    // "nothing to undo", because HEAD was the revert the first one wrote.
    for ([_][]const u8{ scene_2, scene_1, scene_0 }, [_][]const u8{ "Gamma", "Beta", "Alpha" }) |expected, caption| {
        const undone = try fixture.session.undoLastCheckpoint(allocator);
        defer Session.freeUndoResult(allocator, undone);
        try expectEqualStrings(caption, undone.caption());
        const now = try fixture.sceneBytes();
        defer allocator.free(now);
        try expectEqualStrings(expected, now);
    }
    try expect(fixture.session.findEntityByName("Alpha") == null);

    // A fourth is refused: the walk reaches the project's first commit.
    try expectError(error.NotAnAgentCheckpoint, fixture.session.undoLastCheckpoint(allocator));

    // Three redos put them back in the order they were undone.
    for ([_][]const u8{ scene_1, scene_2, scene_3 }, [_][]const u8{ "Alpha", "Beta", "Gamma" }) |expected, caption| {
        const redone = try fixture.session.redoLastUndo(allocator);
        defer Session.freeRedoResult(allocator, redone);
        try expectEqualStrings(caption, redone.caption());
        const now = try fixture.sceneBytes();
        defer allocator.free(now);
        try expectEqualStrings(expected, now);
    }
    try expectEqual(digest_3, fixture.session.stateDigest());
    try expectError(error.NotAnUndo, fixture.session.redoLastUndo(allocator));
}

test "a new checkpoint after undoing ends the redo run, and undo follows the new line" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const scene_0 = try fixture.sceneBytes();
    defer allocator.free(scene_0);
    const scene_1 = try edit(&fixture, "Alpha");
    defer allocator.free(scene_1);
    const scene_2 = try edit(&fixture, "Beta");
    defer allocator.free(scene_2);

    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try expectEqualStrings("Beta", undone.caption());

    // A fresh edit on top of the undo: Beta is gone for good.
    const scene_3 = try edit(&fixture, "Delta");
    defer allocator.free(scene_3);
    try expectError(error.NotAnUndo, fixture.session.redoLastUndo(allocator));

    // Undo still walks the new line: Delta, then Alpha (Beta is already undone).
    const undo_delta = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undo_delta);
    try expectEqualStrings("Delta", undo_delta.caption());
    const after_delta = try fixture.sceneBytes();
    defer allocator.free(after_delta);
    try expectEqualStrings(scene_1, after_delta);

    const undo_alpha = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undo_alpha);
    try expectEqualStrings("Alpha", undo_alpha.caption());
    const after_alpha = try fixture.sceneBytes();
    defer allocator.free(after_alpha);
    try expectEqualStrings(scene_0, after_alpha);
}

test "a rollback ends the run: undo stops at it, and starts again above it" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();

    const scene_1 = try edit(&fixture, "Alpha");
    defer allocator.free(scene_1);
    _ = allocator.free(try edit(&fixture, "Beta"));

    // Roll back to Alpha's checkpoint: a NEW commit restoring an older tree.
    const log = try ops.history(allocator, .{});
    defer log.deinit();
    const alpha = log.checkpoints[1].id;
    const rolled = try ops.rollback(allocator, .{ .id = alpha, .choices = .{ .deleted = .delete } });
    defer rolled.deinit();

    // Undo cannot reach across it — the tree was replaced wholesale, and a
    // reverse patch of Alpha's checkpoint would not apply to it.
    try expectError(error.NotAnAgentCheckpoint, fixture.session.undoLastCheckpoint(allocator));
    try expectError(error.NotAnUndo, fixture.session.redoLastUndo(allocator));

    // A checkpoint made after the rollback is undoable again, and exactly once.
    const scene_after = try edit(&fixture, "Epsilon");
    defer allocator.free(scene_after);
    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try expectEqualStrings("Epsilon", undone.caption());
    try expectError(error.NotAnAgentCheckpoint, fixture.session.undoLastCheckpoint(allocator));

    // And the redo above the rollback still works.
    const redone = try fixture.session.redoLastUndo(allocator);
    defer Session.freeRedoResult(allocator, redone);
    try expectEqualStrings("Epsilon", redone.caption());
}

test "history lists an undo and a redo with the caption of what moved, and which way" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();

    _ = allocator.free(try edit(&fixture, "Alpha"));
    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    const redone = try fixture.session.redoLastUndo(allocator);
    defer Session.freeRedoResult(allocator, redone);

    const log = try fixture.ops().history(allocator, .{});
    defer log.deinit();
    // Newest first: the redo, then the undo, then the checkpoint.
    try expectEqual(api.HistoryKind.undo, log.checkpoints[0].kind);
    try expectEqual(api.HistoryDirection.applies, log.checkpoints[0].direction);
    try expectEqualStrings("Alpha", log.checkpoints[0].caption);
    try expectEqual(api.HistoryKind.undo, log.checkpoints[1].kind);
    try expectEqual(api.HistoryDirection.reverts, log.checkpoints[1].direction);
    try expectEqual(api.HistoryKind.direct_edit, log.checkpoints[2].kind);

    // And the log answers where the two keys point, so the strip's buttons and
    // the keys read the same thing: nothing to redo, Alpha to undo.
    const stack = try log.stack(allocator);
    try expectEqual(@as(?usize, 0), stack.undo);
    try expectEqual(@as(?usize, null), stack.redo);
}
