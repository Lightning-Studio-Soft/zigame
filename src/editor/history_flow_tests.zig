//! The editor's history end to end, against real `git` in a throwaway project:
//! the model the strip draws, the confirmation card, and **the exact path the
//! card's own button takes** into `ops`.
//!
//! What is proved here is what neither half can prove alone: that the card
//! `planRollback` produces names the file the rollback would delete, that the
//! op refuses the choices the card has not collected yet, that confirming with
//! `Confirm.choices()` does the right thing, and that "Return to latest" aims
//! at the checkpoint the model computed rather than at a guess.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const cards = @import("history_cards.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// The clock the relative times are measured against; the value does not
/// matter, only that every row gets the same one.
const now: i64 = 1_760_000_000;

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

    fn checkpoint(self: *Fixture, summary: []const u8, kind: api.CheckpointKind) ![]u8 {
        const result = try self.ops().checkpoint(allocator, .{ .summary = summary, .kind = kind });
        return @constCast(result.commit);
    }

    /// The model the strip and the sheet draw, built into `arena`.
    fn model(self: *Fixture, arena: std.mem.Allocator) !cards.Model {
        const log = try self.ops().history(allocator, .{ .limit = cards.list_limit });
        defer log.deinit();
        return cards.build(arena, log, now);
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

/// A crate, then a script (so rolling back past it deletes a file), then a
/// lamp as a person's direct edit — the same three the ops tests use.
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

test "the strip's model classifies three real checkpoints and marks where the tree is" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();

    const model = try fixture.model(arena_state.allocator());
    try expectEqual(@as(usize, 4), model.rows.len);
    try expectEqualStrings("nudge the lamp", model.rows[0].caption);
    try expectEqual(cards.RowKind.direct_edit, model.rows[0].kind);
    try expectEqualStrings("Your edit", cards.kindLabel(model.rows[0].kind));
    try expectEqual(cards.RowKind.agent_turn, model.rows[1].kind);
    // The project's own first commit is `other`, never a parse failure.
    try expectEqual(cards.RowKind.other, model.rows[3].kind);

    try expect(model.rows[0].is_head);
    try expect(model.rows[0].is_current);
    try expect(!model.rolled_back);
    try expect(model.returnTarget() == null);
    try expectEqualStrings("nudge the lamp", model.current_caption);
    // HEAD's subject carries its prefix, which is what the strip's Undo reads.
    try expectEqual(Session.CommitDirection.applies, Session.commitDirection(model.head_subject));

    // The strip reads oldest to newest and shows at most `strip_rows`.
    try expectEqual(@min(@as(usize, 4), cards.strip_rows), model.strip_indices.len);
    try expect(model.strip_indices[model.strip_indices.len - 1] == 0);
}

test "the card names the script a rollback would delete, and the op refuses until it is answered" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = fixture.ops();

    const model = try fixture.model(arena);
    // "add a crate" — one before the script was added.
    const target = model.rows[2];
    try expectEqualStrings("add a crate", target.caption);

    const plan = try ops.planRollback(allocator, target.id);
    defer plan.deinit();
    var card = try cards.buildConfirm(arena, plan, .rollback, target.id);

    // The whole point of the card: the file is NAMED, not counted.
    try expect(card.needs_deleted);
    var found_script = false;
    for (card.deleted) |path| {
        if (std.mem.indexOf(u8, path, "spin.lua") != null) found_script = true;
    }
    try expect(found_script);
    try expect(!card.ready());

    // The button is disabled, and the op agrees: pressing it anyway would only
    // earn this refusal, and nothing would have changed.
    try expectError(error.DeletedChoiceRequired, ops.rollback(allocator, .{ .id = target.id, .choices = card.choices() }));
    try expect(fixture.exists("scripts/spin.lua"));

    // Keep them aside, then confirm — through exactly the path the card's own
    // button takes.
    card.deleted_choice = .keep_aside;
    try expect(card.ready());
    const result = try ops.rollback(allocator, .{ .id = card.target, .choices = card.choices() });
    defer result.deinit();
    try expect(result.changed());
    try expectEqualStrings("add a crate", result.target_caption);
    try expect(!fixture.exists("scripts/spin.lua"));
    try expect(result.aside != null);
    // The world followed the files: the lamp that arrived later is gone.
    try expect(fixture.session.findEntityByName("Lamp") == null);
    try expect(fixture.session.findEntityByName("Crate") != null);
}

test "the kept-aside set becomes a row and a card that asks nothing" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = fixture.ops();

    const model = try fixture.model(arena);
    const target = model.rows[2].id;
    const rolled = try ops.rollback(allocator, .{ .id = target, .choices = .{ .deleted = .keep_aside } });
    defer rolled.deinit();

    const sets = try ops.listAside(allocator);
    defer sets.deinit();
    try expectEqual(@as(usize, 1), sets.items.len);
    const rows = try cards.buildAside(arena, sets, now);
    try expectEqual(@as(usize, 1), rows.len);
    try expectEqualStrings("1 file kept from a rollback", rows[0].summary);
    try expect(std.mem.indexOf(u8, rows[0].files, "spin.lua") != null);

    const card = try cards.buildAsideConfirm(arena, sets.items[0], .restore_aside);
    try expect(card.ready());
    try expect(!card.needs_deleted);
    try expect(!card.needs_dirty);

    const restored = try ops.restoreAside(allocator, card.target);
    defer restored.deinit();
    try expect(fixture.exists("scripts/spin.lua"));
}

test "Return to latest aims at the checkpoint the model computed" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = fixture.ops();

    const before = try fixture.model(arena);
    const head_before = before.rows[0].id;
    const rolled = try ops.rollback(allocator, .{ .id = before.rows[2].id, .choices = .{ .deleted = .delete } });
    defer rolled.deinit();

    var after_state: std.heap.ArenaAllocator = .init(allocator);
    defer after_state.deinit();
    const after = try fixture.model(after_state.allocator());
    try expect(after.rolled_back);
    try expectEqual(cards.RowKind.rollback, after.rows[0].kind);
    // The two checkpoints above the tree are greyed.
    try expect(after.rows[1].newer_than_current);
    try expect(after.rows[2].newer_than_current);
    // And the target is where the line was, not the newest row and not HEAD.
    const target = after.returnTarget() orelse return error.NoReturnTarget;
    try expectEqualStrings(head_before, target);

    // The card is planned against that very checkpoint, and the op then walks
    // to it by its own rule — the two must agree.
    const plan = try ops.planRollback(allocator, target);
    defer plan.deinit();
    const card = try cards.buildConfirm(arena, plan, .return_to_latest, target);
    try expect(card.ready());
    try expect(!card.isNoop());

    const returned = try ops.returnToLatest(allocator, card.choices());
    defer returned.deinit();
    try expectEqualStrings(head_before, returned.target);
    try expect(fixture.exists("scripts/spin.lua"));
    try expect(fixture.session.findEntityByName("Lamp") != null);

    var final_state: std.heap.ArenaAllocator = .init(allocator);
    defer final_state.deinit();
    const final = try fixture.model(final_state.allocator());
    try expect(!final.rolled_back);
    try expect(final.returnTarget() == null);
}

test "a version, a fork and a compare all become rows the sheet can draw" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = fixture.ops();

    const model = try fixture.model(arena);
    const older = model.rows[2].id;

    // The name the inline field starts with is the checkpoint's own caption.
    var name_buffer: [64]u8 = @splat(0);
    const default_name = cards.defaultVersionName(&name_buffer, model.rows[2].caption);
    try expectEqualStrings("add a crate", default_name);
    const slug = try ops.saveVersion(allocator, .{ .name = default_name, .at = older });
    defer allocator.free(slug);

    const versions = try ops.listVersions(allocator);
    defer versions.deinit();
    const version_rows = try cards.buildVersions(arena, versions, now);
    try expectEqual(@as(usize, 1), version_rows.len);
    try expectEqualStrings("add a crate", version_rows[0].name);
    try expectEqualStrings(older[0..7], version_rows[0].commit_short);

    const fork_slug = try ops.fork(allocator, .{ .name = "Try it", .from = older });
    defer allocator.free(fork_slug);
    const forks = try ops.listForks(allocator);
    defer forks.deinit();
    const fork_rows = try cards.buildForks(arena, forks, now);
    try expectEqual(@as(usize, 1), fork_rows.len);
    try expectEqualStrings("try-it", fork_rows[0].slug);
    try expectEqualStrings("fork/try-it", fork_rows[0].branch);
    try expect(!fork_rows[0].is_current);
    // Two commits behind the main line, none ahead of it.
    try expectEqualStrings("2 behind", fork_rows[0].ahead_behind);

    // Compare that checkpoint with where the tree is: the script arrives and
    // the scene gains the lamp.
    const comparison = try ops.compare(allocator, .{ .a = older, .b = model.effective_head });
    defer comparison.deinit();
    const compare_card = try cards.buildComparison(arena, comparison);
    try expect(!compare_card.identical);
    var saw_script = false;
    for (compare_card.files) |file| {
        if (std.mem.indexOf(u8, file.path, "spin.lua") != null) {
            saw_script = true;
            try expectEqual(api.FileDiff.Change.added, file.change);
        }
    }
    try expect(saw_script);
    try expect(compare_card.scenes.len >= 1);
    var saw_lamp = false;
    for (compare_card.scenes) |scene| {
        for (scene.added) |entity| {
            if (std.mem.indexOf(u8, entity, "Lamp") != null) saw_lamp = true;
        }
    }
    try expect(saw_lamp);
}

test "a working-tree write refuses while the game is playing, and the card can say so" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = fixture.ops();

    const model = try fixture.model(arena);
    const target = model.rows[2].id;
    try ops.setPlayState(.playing);
    // Planning is read-only and still answers — the card can be drawn while
    // the game runs; only the button's call is refused.
    const plan = try ops.planRollback(allocator, target);
    defer plan.deinit();
    var card = try cards.buildConfirm(arena, plan, .rollback, target);
    card.deleted_choice = .delete;
    try expect(card.ready());
    try expectError(error.PlayInProgress, ops.rollback(allocator, .{ .id = card.target, .choices = card.choices() }));
    try expect(fixture.exists("scripts/spin.lua"));

    try ops.setPlayState(.stopped);
    const result = try ops.rollback(allocator, .{ .id = card.target, .choices = card.choices() });
    defer result.deinit();
    try expect(!fixture.exists("scripts/spin.lua"));
}

test "an undo and its redo are two different rows, not one icon twice" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try seeded();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();

    const undone = try fixture.session.undoLastCheckpoint(allocator);
    Session.freeUndoResult(allocator, undone);
    {
        var undo_arena: std.heap.ArenaAllocator = .init(allocator);
        defer undo_arena.deinit();
        const model = try fixture.model(undo_arena.allocator());
        try expectEqual(cards.RowKind.undo, model.rows[0].kind);
        try expectEqualStrings("Undo", cards.kindLabel(model.rows[0].kind));
    }

    const redone = try fixture.session.redoLastUndo(allocator);
    Session.freeRedoResult(allocator, redone);
    const model = try fixture.model(arena_state.allocator());
    // git writes `Reapply "Revert "…""` for a revert of a revert, which is the
    // same `.undo` KIND as the undo it puts back — only the direction differs,
    // and the strip's chip reads the row's kind.
    try expectEqual(cards.RowKind.redo, model.rows[0].kind);
    try expectEqualStrings("Redo", cards.kindLabel(model.rows[0].kind));
}
