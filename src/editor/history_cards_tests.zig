//! What the history cards say, driven by hand over `api` results — no dvui, no
//! `Session`, no git. Every assertion is on the exact text a person reads or on
//! the predicate that decides whether a destructive button may be pressed.
//!
//! The `api` result types own an arena so their real producer can free them in
//! one call; the fixtures below hand them a scratch arena they never free
//! through it (`deinit` is the owner's call, and here the owner is the test).
const std = @import("std");
const cards = @import("history_cards.zig");
const api = @import("../ops/api.zig");
const history = @import("../history/history.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Seconds since the epoch the fixtures pretend "now" is.
const now: i64 = 1_760_000_000;

fn checkpoint(
    id: []const u8,
    kind: api.HistoryKind,
    caption: []const u8,
    files: []const api.HistoryFileChange,
    options: struct {
        is_head: bool = false,
        newer: bool = false,
        versions: []const []const u8 = &.{},
        forks: []const []const u8 = &.{},
        age_seconds: i64 = 300,
        rollback_of: ?[]const u8 = null,
        was_head: ?[]const u8 = null,
        /// The subject AS COMMITTED, prefix and all; defaults to the caption.
        subject: ?[]const u8 = null,
        is_first: bool = false,
    },
) api.Checkpoint {
    return .{
        .id = id,
        .kind = kind,
        .caption = caption,
        .subject = options.subject orelse caption,
        .timestamp = now - options.age_seconds,
        .files = files,
        .added = 0,
        .modified = @intCast(files.len),
        .deleted = 0,
        .is_head = options.is_head,
        .is_first = options.is_first,
        .newer_than_current = options.newer,
        .versions = options.versions,
        .forks = options.forks,
        .rollback_of = options.rollback_of,
        .was_head = options.was_head,
    };
}

/// Three checkpoints with a rollback on top: HEAD is the rollback, the tree is
/// in the first one, and the two above it are greyed.
fn rolledBackLog(arena: *std.heap.ArenaAllocator) api.HistoryLog {
    const spin = [_]api.HistoryFileChange{
        .{ .status = .added, .path = "scripts/spin.lua" },
        .{ .status = .modified, .path = "scenes/main.json" },
    };
    const scene_only = [_]api.HistoryFileChange{.{ .status = .modified, .path = "scenes/main.json" }};
    const list = [_]api.Checkpoint{
        checkpoint("d0228f2fdbbced57b25089e1f70b881a3aff0744", .rollback, "to ffa9c72 - add a crate", &scene_only, .{
            .is_head = true,
            .age_seconds = 30,
            .rollback_of = "ffa9c728291535c33ac76665a1ef1da7cf659589",
            .was_head = "bb11cc22dd33ee44ff5566778899aabbccddeeff",
            .subject = "rollback: to ffa9c72 - add a crate",
        }),
        checkpoint("bb11cc22dd33ee44ff5566778899aabbccddeeff", .direct_edit, "Moved Crate by (1.50, 0.00, 0.00)", &scene_only, .{
            .newer = true,
            .age_seconds = 4000,
            .subject = "edit: Moved Crate by (1.50, 0.00, 0.00)",
        }),
        checkpoint("aa99887766554433221100ffeeddccbbaa998877", .agent_turn, "add an enemy sphere", &spin, .{ .newer = true, .versions = &.{"before-the-boss"}, .age_seconds = 7200 }),
        checkpoint("ffa9c728291535c33ac76665a1ef1da7cf659589", .agent_turn, "add a crate", &scene_only, .{ .forks = &.{"try-it"}, .age_seconds = 90_000 }),
    };
    return .{
        .arena = arena,
        .checkpoints = arena.allocator().dupe(api.Checkpoint, &list) catch unreachable,
        .head = "d0228f2fdbbced57b25089e1f70b881a3aff0744",
        .effective_head = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .branch = "master",
        .main_line = "master",
    };
}

test "the model marks where the tree is, greys what was rolled past and names the files" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const model = try cards.build(arena, rolledBackLog(&arena_state), now);
    try expectEqual(@as(usize, 4), model.rows.len);
    try expect(model.rolled_back);
    try expectEqualStrings("add a crate", model.current_caption);
    try expectEqualStrings("to ffa9c72 - add a crate", model.head_caption);

    // The rollback is HEAD but the tree is in the oldest checkpoint.
    try expect(model.rows[0].is_head);
    try expect(!model.rows[0].is_current);
    try expect(model.rows[3].is_current);
    try expect(!model.rows[3].is_head);
    try expect(model.rows[1].newer_than_current);
    try expect(model.rows[2].newer_than_current);

    try expectEqualStrings("2 files", model.rows[2].files_text);
    try expectEqualStrings("scripts/spin.lua, scenes/main.json", model.rows[2].files_detail);
    try expectEqualStrings("1 file", model.rows[3].files_text);
    try expectEqualStrings("Your edit", cards.kindLabel(model.rows[1].kind));
    try expectEqualStrings("before-the-boss", model.rows[2].versions[0]);
    try expectEqualStrings("try-it", model.rows[3].forks[0]);

    // Relative times, from the fixture's own ages.
    try expectEqualStrings("just now", model.rows[0].when);
    try expectEqualStrings("1 h ago", model.rows[1].when);
    try expectEqualStrings("1 d ago", model.rows[3].when);

    // The thumbnail path is spelled from the short sha whether or not a file
    // is there; the card draws a placeholder when it is not.
    try expectEqualStrings(".zigame/thumbs/ffa9c72.png", model.rows[3].thumb_path);
    try expectEqualStrings("ffa9c72", model.rows[3].short);
}

test "the strip reads oldest to newest and holds at most strip_rows" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const model = try cards.build(arena, rolledBackLog(&arena_state), now);
    try expectEqual(@as(usize, 4), model.strip_indices.len);
    // Newest LAST: the strip reads left to right in time.
    try expectEqual(@as(usize, 3), model.strip_indices[0]);
    try expectEqual(@as(usize, 0), model.strip_indices[3]);
    try expectEqualStrings("add a crate", model.rows[model.strip_indices[0]].caption);

    const found = model.find("aa99887") orelse return error.NotFound;
    try expectEqualStrings("add an enemy sphere", found.caption);
    const current = model.currentRow() orelse return error.NoCurrentRow;
    try expectEqualStrings("add a crate", current.caption);
}

test "Return to latest aims at what the FIRST rollback left, and the context line says so" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try cards.build(arena, rolledBackLog(&arena_state), now);

    // The rollback's own `Was-Head:`, not the newest row and not HEAD.
    const target = model.returnTarget() orelse return error.NoReturnTarget;
    try expectEqualStrings("bb11cc22dd33ee44ff5566778899aabbccddeeff", target);
    try expectEqualStrings("rollback: to ffa9c72 - add a crate", model.head_subject);

    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try cards.writeContextLine(&writer, &model);
    try expectEqualStrings(
        "at checkpoint ffa9c72 \"add a crate\" — rolled back to it; 2 newer checkpoints still in the history\n",
        writer.buffered(),
    );
}

test "with no rollback at HEAD there is nothing to return to" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var log = rolledBackLog(&arena_state);
    // Drop the rollback: HEAD is the direct edit, and the tree is in it.
    log.checkpoints = log.checkpoints[1..];
    log.head = "bb11cc22dd33ee44ff5566778899aabbccddeeff";
    log.effective_head = "bb11cc22dd33ee44ff5566778899aabbccddeeff";
    const mutable = @constCast(log.checkpoints);
    mutable[0].is_head = true;
    for (mutable) |*entry| entry.newer_than_current = false;

    const model = try cards.build(arena, log, now);
    try expect(!model.rolled_back);
    try expect(model.returnTarget() == null);
    // HEAD is a person's edit now, so Undo is the button that applies.
    try expectEqualStrings("edit: Moved Crate by (1.50, 0.00, 0.00)", model.head_subject);

    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try cards.writeContextLine(&writer, &model);
    try expectEqualStrings("at checkpoint bb11cc2 \"Moved Crate by (1.50, 0.00, 0.00)\"\n", writer.buffered());
}

test "the sheet's filter matches captions, ids, kinds, files and badges" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try cards.build(arena, rolledBackLog(&arena_state), now);

    var indices: [cards.max_sheet_rows]usize = undefined;
    try expectEqual(@as(usize, 4), cards.filter(&model, "", &indices));
    try expectEqual(@as(usize, 1), cards.filter(&model, "enemy", &indices));
    try expectEqual(@as(usize, 2), indices[0]);
    // Case-insensitive, and the short id is searchable — here it finds both
    // the checkpoint itself and the rollback whose caption names it, which is
    // what a person typing an id wants: everything about that checkpoint.
    try expectEqual(@as(usize, 2), cards.filter(&model, "FFA9C72", &indices));
    try expectEqual(@as(usize, 0), indices[0]);
    try expectEqual(@as(usize, 3), indices[1]);
    // A file path only that commit touched.
    try expectEqual(@as(usize, 1), cards.filter(&model, "spin.lua", &indices));
    // The kind's word, and a version badge.
    try expectEqual(@as(usize, 1), cards.filter(&model, "your edit", &indices));
    try expectEqual(@as(usize, 1), cards.filter(&model, "before-the-boss", &indices));
    try expectEqual(@as(usize, 0), cards.filter(&model, "nothing here", &indices));
}

test "relative time never prints a signed plus and degrades to coarser units" {
    var buffer: [24]u8 = undefined;
    try expectEqualStrings("just now", cards.writeRelativeTime(&buffer, now, now));
    try expectEqualStrings("just now", cards.writeRelativeTime(&buffer, now, now + 500));
    try expectEqualStrings("2 min ago", cards.writeRelativeTime(&buffer, now, now - 130));
    try expectEqualStrings("3 h ago", cards.writeRelativeTime(&buffer, now, now - 3 * 3600 - 5));
    try expectEqualStrings("2 d ago", cards.writeRelativeTime(&buffer, now, now - 2 * 86_400));
    try expectEqualStrings("6 w ago", cards.writeRelativeTime(&buffer, now, now - 45 * 86_400));
}

// ─── The confirmation card ──────────────────────────────────────────────────

fn deletingPlan(arena: *std.heap.ArenaAllocator) api.RollbackPlan {
    return .{
        .arena = arena,
        .target = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .target_caption = "add a crate",
        .target_kind = .agent_turn,
        .target_time = now - 90_000,
        .current = "bb11cc22dd33ee44ff5566778899aabbccddeeff",
        .current_caption = "Moved Crate by (1.50, 0.00, 0.00)",
        .modified = &.{ "scenes/main.json", "project.json" },
        .deleted = &.{ "scripts/spin.lua", "assets/enemy.png" },
        .restored = &.{"scenes/intro.json"},
        .dirty = &.{"scenes/main.json"},
        .untracked = &.{"notes.txt"},
        .written_over = &.{"list.txt"},
    };
}

test "a rollback that deletes files refuses until both choices are made" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var card = try cards.buildConfirm(arena, deletingPlan(&arena_state), .rollback, "ffa9c72");
    try expectEqualStrings("Roll back to ffa9c72 \"add a crate\"", card.headline);
    try expectEqualStrings("2 files change · 1 comes back · 1 new file (kept)", card.counts_text);
    try expectEqualStrings("Roll back", card.actionLabel());

    // Every deleted file is NAMED — that is the whole point of the card.
    try expectEqual(@as(usize, 2), card.deleted.len);
    try expectEqualStrings("scripts/spin.lua", card.deleted[0]);
    try expectEqualStrings("assets/enemy.png", card.deleted[1]);
    try expectEqual(@as(usize, 1), card.restored.len);
    try expectEqual(@as(u32, 1), card.untracked);
    // So is what is in no checkpoint and stands in the way.
    try expectEqual(@as(usize, 1), card.written_over.len);
    try expectEqualStrings("list.txt", card.written_over[0]);

    try expect(card.needs_deleted);
    try expect(card.needs_dirty);
    try expect(!card.ready());
    try expectEqual(@as(?api.DeletedChoice, null), card.choices().deleted);

    card.deleted_choice = .keep_aside;
    try expect(!card.ready()); // the unsaved edits are still unanswered
    card.dirty_choice = .save_first;
    try expect(card.ready());
    try expectEqual(api.DeletedChoice.keep_aside, card.choices().deleted.?);
    try expectEqual(api.DirtyChoice.save_first, card.choices().dirty.?);
}

test "a plan with nothing in the way is ready at once" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var plan = deletingPlan(&arena_state);
    plan.deleted = &.{};
    plan.dirty = &.{};
    plan.untracked = &.{};
    const card = try cards.buildConfirm(arena, plan, .switch_fork, "boss-fight");
    try expect(!card.needs_deleted);
    try expect(!card.needs_dirty);
    try expect(card.ready());
    try expect(!card.isNoop());
    try expectEqualStrings("Switch to the fork \"boss-fight\"", card.headline);
    try expectEqualStrings("Switch", card.actionLabel());
    try expectEqualStrings("boss-fight", card.target);
    try expectEqualStrings("2 files change · 1 comes back", card.counts_text);
}

test "an empty plan says so rather than showing an empty list" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var plan = deletingPlan(&arena_state);
    plan.modified = &.{};
    plan.deleted = &.{};
    plan.restored = &.{};
    plan.dirty = &.{};
    plan.untracked = &.{};
    const card = try cards.buildConfirm(arena, plan, .return_to_latest, "");
    try expect(card.isNoop());
    try expect(card.ready());
    try expectEqualStrings("nothing would change", card.counts_text);
    try expectEqualStrings("Return to the latest checkpoint, ffa9c72 \"add a crate\"", card.headline);
    // With no explicit target the plan's own is what the op gets.
    try expectEqualStrings("ffa9c728291535c33ac76665a1ef1da7cf659589", card.target);
}

test "restoring a kept-aside set asks nothing and lists what comes back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const files = [_]api.AsideFile{.{ .path = "scripts/spin.lua", .size = 412 }};
    const set: api.AsideSet = .{
        .id = "ffa9c72",
        .reason = "rollback",
        .target = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .from = "bb11cc22dd33ee44ff5566778899aabbccddeeff",
        .created = now - 60,
        .files = &files,
    };
    const card = try cards.buildAsideConfirm(arena, set, .restore_aside);
    try expectEqual(cards.Action.restore_aside, card.action);
    try expect(card.ready());
    try expect(!card.needs_deleted);
    try expect(!card.needs_dirty);
    try expectEqualStrings("Restore 1 file kept aside from ffa9c72", card.headline);
    try expectEqualStrings("1 file comes back", card.counts_text);
    try expectEqualStrings("scripts/spin.lua", card.restored[0]);
    try expectEqualStrings("Restore", card.actionLabel());
}

test "the card before a set is deleted says what it takes, names what goes and that nothing brings it back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const files: [20]api.AsideFile = @splat(.{ .path = "cache/world.bin", .size = 256 << 20 });
    const Said = struct { reason: []const u8, words: []const u8 };
    for ([_]Said{
        .{ .reason = "written over", .words = "In no checkpoint as they are here: this can't be undone" },
        .{ .reason = "discarded", .words = "In no checkpoint as they are here: this can't be undone" },
        .{ .reason = "rollback", .words = "This can't be undone. No checkpoint changes." },
    }) |said| {
        const set: api.AsideSet = .{ .id = "ffa9c72", .reason = said.reason, .target = "", .from = "", .created = now, .files = &files };
        const card = try cards.buildAsideConfirm(arena_state.allocator(), set, .delete_aside);
        try expectEqual(cards.Action.delete_aside, card.action);
        try expectEqualStrings("Delete 5.0 GB kept aside as ffa9c72", card.headline);
        try expectEqualStrings(said.words, card.counts_text);
        try expectEqualStrings("Delete", card.actionLabel());
        try expectEqualStrings("cache/world.bin", card.deleted[0]);
        // The first of them are named, and all are counted.
        try expectEqual(cards.max_confirm_files, card.deleted.len);
        try expectEqual(files.len, card.totals.deleted);
        try expect(card.ready());
    }
}

test "a card counts every file of a long list, and says how much would be kept aside" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var plan = deletingPlan(&arena_state);
    const names: [30][]const u8 = @splat("assets/enemy.png");
    plan.deleted = &names;
    plan.written_over = &names;
    plan.written_over_bytes = 1_503_238_554;
    plan.dirty_bytes = 1300;
    const card = try cards.buildConfirm(arena_state.allocator(), plan, .rollback, "");
    try expectEqual(cards.max_confirm_files, card.deleted.len);
    try expectEqual(cards.Confirm.Totals{ .modified = 2, .deleted = 30, .restored = 1, .dirty = 1, .written_over = 30 }, card.totals);
    try expectEqualStrings("1.4 GB", card.written_over_size);
    try expectEqualStrings("1.3 kB", card.dirty_size);
    // "Save first" takes some of them into its checkpoint, and the others are kept aside.
    const three = [_][]const u8{ "a.txt", "b.txt", "c.txt" };
    plan.written_over = &three;
    plan.written_over_bytes = 60;
    plan.saved_first = three[0..2];
    plan.saved_first_bytes = 40;
    var choosing = try cards.buildConfirm(arena_state.allocator(), plan, .rollback, "");
    for ([_]?api.DirtyChoice{ null, .discard, .save_first }) |choice| {
        choosing.dirty_choice = choice;
        const aside = choosing.keptAside();
        const saved = choosing.goIn();
        const is_saved = choice != null and choice.? == .save_first;
        try expectEqual(@as(usize, if (is_saved) 1 else 3), aside.count);
        try expectEqualStrings(if (is_saved) "c.txt" else "a.txt", aside.names[0]);
        try expectEqualStrings(if (is_saved) "20 B" else "60 B", aside.size);
        try expectEqual(@as(usize, if (is_saved) 2 else 0), saved.count);
        if (is_saved) try expectEqualStrings("40 B", saved.size);
    }
}

test "a kept-aside set is told by what is in it, not by the word for why" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const files = [_]api.AsideFile{ .{ .path = "list.txt", .size = 4 }, .{ .path = "notes.txt", .size = 5 } };
    const Said = struct { reason: []const u8, one: []const u8, two: []const u8 };
    for ([_]Said{
        .{ .reason = "rollback", .one = "1 file kept from a rollback", .two = "2 files kept from a rollback" },
        .{ .reason = "written over", .one = "1 file that was in no checkpoint", .two = "2 files that were in no checkpoint" },
        .{ .reason = "discarded", .one = "1 file with changes you discarded", .two = "2 files with changes you discarded" },
    }) |said| for ([_][]const u8{ said.one, said.two }, 1..) |words, count| {
        const set: api.AsideSet = .{ .id = "ffa9c72", .reason = said.reason, .target = "ffa9c728291535c33ac76665a1ef1da7cf659589", .from = "", .created = now, .files = files[0..count] };
        const rows = try cards.buildAside(arena_state.allocator(), .{ .arena = &arena_state, .items = &.{set} }, now);
        try expectEqualStrings(words, rows[0].summary);
        try expectEqualStrings(if (count == 1) "4 B" else "9 B", rows[0].size);
        // One says it itself; of several the sum is over them.
        try expectEqualStrings("", try cards.asideTotal(arena_state.allocator(), .{ .arena = &arena_state, .items = &.{set} }));
        const total = try cards.asideTotal(arena_state.allocator(), .{ .arena = &arena_state, .items = &.{ set, set, set } });
        try expectEqualStrings(if (count == 1) "3 sets kept aside: 12 B. They stay until you restore or delete them." else "3 sets kept aside: 27 B. They stay until you restore or delete them.", total);
    };
}

test "the note after a write of the history names what it kept, and the editor's own door to it" {
    const door = " · files kept aside: open /history and press Restore on the kept-aside row to put them back";
    const note = "list.txt was in no checkpoint, and the history has another one there";
    for ([_]cards.AsideNote{ .{}, .{ .deleted = true }, .{ .note = note }, .{ .deleted = true, .note = note } }, [_][]const u8{ "", door, " · " ++ note ++ door, " · " ++ note ++ door }) |one, said| {
        var buffer: [256]u8 = undefined;
        try expectEqualStrings(said, try std.fmt.bufPrint(&buffer, "{f}", .{one}));
    }
}

// ─── Versions, forks, compare ───────────────────────────────────────────────

test "versions and forks carry their captions and their ahead/behind" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const versions = [_]api.Version{.{
        .slug = "before-the-boss",
        .name = "Before the boss fight",
        .commit = "aa99887766554433221100ffeeddccbbaa998877",
        .caption = "add an enemy sphere",
        .created = now - 7200,
    }};
    const version_rows = try cards.buildVersions(arena, .{ .arena = &arena_state, .items = &versions }, now);
    try expectEqualStrings("Before the boss fight", version_rows[0].name);
    try expectEqualStrings("aa99887", version_rows[0].commit_short);
    try expectEqualStrings("add an enemy sphere", version_rows[0].caption);
    try expectEqualStrings("2 h ago", version_rows[0].when);

    const forks = [_]api.Fork{
        .{ .slug = "try-it", .name = "Try it", .branch = "fork/try-it", .tip = "ffa9c728291535c33ac76665a1ef1da7cf659589", .tip_caption = "add a crate", .tip_time = now - 600, .ahead = 3, .behind = 1, .created = now - 600, .is_current = false },
        .{ .slug = "level-two", .name = "Level two", .branch = "fork/level-two", .tip = "bb11cc22dd33ee44ff5566778899aabbccddeeff", .tip_caption = "second level", .tip_time = now - 60, .ahead = 0, .behind = 0, .created = now - 60, .is_current = true },
        .{ .slug = "sky", .name = "A red sky", .branch = "fork/sky", .tip = "cc11cc22dd33ee44ff5566778899aabbccddeeff", .tip_caption = "red sky", .tip_time = now - 30, .ahead = 1, .behind = 0, .created = now - 30, .is_current = false, .lane = "sky", .uploaded = "origin" },
    };
    const fork_rows = try cards.buildForks(arena, .{ .arena = &arena_state, .items = &forks, .main_line = "master" }, now);
    try expectEqualStrings("3 ahead · 1 behind", fork_rows[0].ahead_behind);
    try expectEqualStrings("up to date", fork_rows[1].ahead_behind);
    try expect(fork_rows[1].is_current);
    try expectEqualStrings("fork/try-it", fork_rows[0].branch);
    // A lane's kept copy is told apart from the person's own forks.
    try expectEqualStrings("", fork_rows[0].lane);
    try expectEqualStrings("sky", fork_rows[2].lane);
    try expectEqualStrings("origin", fork_rows[2].uploaded);
}

test "compare renders files with sizes and scene fields as old to new" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const files = [_]api.FileDiff{
        .{ .path = "scenes/main.json", .change = .modified, .size_a = 1200, .size_b = 1440 },
        .{ .path = "scripts/spin.lua", .change = .added, .size_a = 0, .size_b = 412 },
        .{ .path = "assets/old.png", .change = .removed, .size_a = 2_097_152, .size_b = 0 },
    };
    const fields = [_]api.SceneFieldChange{
        .{ .component = "Transform", .field = "position", .old = "[0, 2.6, 6.5]", .new = "[0, 4, 9]" },
        .{ .component = "Script", .field = "", .old = null, .new = "{\"path\":\"scripts/spin.lua\"}" },
    };
    const changed = [_]api.SceneEntityChange{
        .{ .id = 3, .name = "Camera", .fields = fields[0..1] },
        .{ .id = 4, .name = "Enemy", .fields = fields[1..2] },
    };
    const added = [_]api.SceneEntityRef{.{ .id = 7, .name = "Lamp" }};
    const scenes = [_]api.SceneDiff{.{
        .path = "scenes/main.json",
        .added = &added,
        .removed = &.{},
        .changed = &changed,
        .note = null,
    }};
    const card = try cards.buildComparison(arena, .{
        .arena = &arena_state,
        .a = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .b = "d0228f2fdbbced57b25089e1f70b881a3aff0744",
        .a_caption = "add a crate",
        .b_caption = "add an enemy",
        .files = &files,
        .scenes = &scenes,
    });

    try expect(!card.identical);
    try expectEqualStrings("ffa9c72 \"add a crate\"  →  d0228f2 \"add an enemy\"", card.headline);
    try expectEqualStrings("1 changed · 1 added · 1 removed", card.summary);
    try expectEqualStrings("1.2 kB → 1.4 kB", card.files[0].sizes);
    try expectEqualStrings("→ 412 B", card.files[1].sizes);
    try expectEqualStrings("2.0 MB →", card.files[2].sizes);

    try expectEqualStrings("+1 entity, -0, 2 changed", card.scenes[0].headline);
    try expectEqualStrings("Lamp · 7", card.scenes[0].added[0]);
    try expectEqualStrings("Camera · Transform.position", card.scenes[0].fields[0].where);
    try expectEqualStrings("[0, 2.6, 6.5] → [0, 4, 9]", card.scenes[0].fields[0].change);
    // A component only one side has is one row with no field name and a dash.
    try expectEqualStrings("Enemy · Script", card.scenes[0].fields[1].where);
    try expectEqualStrings("- → {\"path\":\"scripts/spin.lua\"}", card.scenes[0].fields[1].change);
}

test "an entity's own name, parent and order read without a stray dot" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `component` is "" for what is the entity's own rather than a
    // component's: its name, its parent, its place among its siblings.
    const fields = [_]api.SceneFieldChange{
        .{ .component = "", .field = "order", .old = "3", .new = "1" },
        .{ .component = "", .field = "parent", .old = "1", .new = "5" },
    };
    const changed = [_]api.SceneEntityChange{.{ .id = 4, .name = "Crate_3", .fields = &fields }};
    const scenes = [_]api.SceneDiff{.{ .path = "scenes/main.json", .added = &.{}, .removed = &.{}, .changed = &changed, .note = null }};
    const files = [_]api.FileDiff{.{ .path = "scenes/main.json", .change = .modified, .size_a = 1200, .size_b = 1230 }};
    const card = try cards.buildComparison(arena, .{
        .arena = &arena_state,
        .a = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .b = "d0228f2fdbbced57b25089e1f70b881a3aff0744",
        .a_caption = "a",
        .b_caption = "b",
        .files = &files,
        .scenes = &scenes,
    });
    try expectEqualStrings("Crate_3 · order", card.scenes[0].fields[0].where);
    try expectEqualStrings("3 → 1", card.scenes[0].fields[0].change);
    try expectEqualStrings("Crate_3 · parent", card.scenes[0].fields[1].where);
}

test "the version field starts with the checkpoint's own caption" {
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("add an enemy sphere", cards.defaultVersionName(&buffer, "  add an enemy sphere  "));
    try expectEqualStrings("", cards.defaultVersionName(&buffer, "   "));
    const long = "a caption far longer than a tag message wants to be, on and on and on";
    try expect(cards.defaultVersionName(&buffer, long).len <= 48);
}

test "thumbnails are named by the short sha and pruned to the newest max_thumbs" {
    var buffer: [64]u8 = undefined;
    try expectEqualStrings(".zigame/thumbs/ffa9c72.png", cards.thumbPath(&buffer, "ffa9c728291535c33ac76665a1ef1da7cf659589"));
    try expectEqualStrings(".zigame/thumbs/ffa9c72.png", cards.thumbPath(&buffer, "ffa9c72"));
    try expectEqual(@as(usize, 0), cards.pruneCount(cards.max_thumbs));
    try expectEqual(@as(usize, 3), cards.pruneCount(cards.max_thumbs + 3));
}

test "Esc has one owner, innermost first" {
    // Nothing open: the pane's handler must not take the key at all, or Esc
    // stops meaning "close the thing I am looking at" everywhere else.
    try expectEqual(cards.EscapeOwner.nobody, cards.escapeOwner(.{}));

    // The sheet alone closes the sheet.
    try expectEqual(cards.EscapeOwner.sheet, cards.escapeOwner(.{ .sheet_open = true }));

    // With the inline "Save version" field open, the field closes FIRST: one
    // press never takes two things away.
    try expectEqual(cards.EscapeOwner.name_field, cards.escapeOwner(.{ .sheet_open = true, .field_open = true }));

    // The completion popup outranks both, whatever else is up.
    try expectEqual(cards.EscapeOwner.popup, cards.escapeOwner(.{ .popup_open = true }));
    try expectEqual(cards.EscapeOwner.popup, cards.escapeOwner(.{
        .popup_open = true,
        .sheet_open = true,
        .field_open = true,
    }));

    // A field cannot be open without its sheet; if the state ever says so, the
    // key belongs to nobody rather than to a field nobody can see.
    try expectEqual(cards.EscapeOwner.nobody, cards.escapeOwner(.{ .field_open = true }));
}

test "a Reapply is a redo, not an undo wearing the same face" {
    // `Revert "X"` and `Reapply "X"` are BOTH `.undo` commits; only the
    // direction tells them apart, and the chip's icon and the filter's word
    // both read the row's kind.
    try expectEqual(cards.RowKind.undo, cards.rowKind(.undo, .reverts));
    try expectEqual(cards.RowKind.redo, cards.rowKind(.undo, .applies));
    try expectEqualStrings("Redo", cards.kindLabel(cards.rowKind(.undo, .applies)));
    try expectEqualStrings("Undo", cards.kindLabel(cards.rowKind(.undo, .reverts)));

    // Every other kind passes through whatever the direction says.
    try expectEqual(cards.RowKind.agent_turn, cards.rowKind(.agent_turn, .applies));
    try expectEqual(cards.RowKind.direct_edit, cards.rowKind(.direct_edit, .applies));
    try expectEqual(cards.RowKind.rollback, cards.rowKind(.rollback, .not_a_checkpoint));
    try expectEqual(cards.RowKind.other, cards.rowKind(.other, .not_a_checkpoint));
}

test "Undo has nothing to take back at the commit a history begins with, whatever it is called" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const files = [_]api.HistoryFileChange{.{ .status = .added, .path = "scenes/main.json" }};
    for ([_]bool{ false, true }) |is_first| {
        var checkpoints = [_]api.Checkpoint{
            checkpoint("c1", .agent_turn, "add the pack", &files, .{ .is_head = true, .is_first = is_first, .subject = "agent: add the pack" }),
        };
        const model = try cards.build(arena_state.allocator(), .{ .arena = &arena_state, .checkpoints = &checkpoints, .head = "c1", .effective_head = "c1", .branch = "master", .main_line = "" }, now);
        try expectEqual(@as(?usize, if (is_first) null else 0), model.stack.undo);
        try expectEqual(is_first, model.undoRow() == null);
    }
}

test "a lane merged back is a Merge row with its lane, and Undo takes it back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `merge_lane` writes `merge: <lane>: <the lane's last caption>`.
    const subject = "merge: fox-pack: make the pack smaller";
    try expectEqual(history.Kind.merge, history.classify(subject, &.{}, &.{}));
    const undo_subject = "Revert \"" ++ subject ++ "\"";
    try expectEqual(history.Kind.undo, history.classify(undo_subject, &.{}, &.{}));

    const files = [_]api.HistoryFileChange{.{ .status = .modified, .path = "scenes/main.json" }};
    var checkpoints = [_]api.Checkpoint{
        checkpoint("c2", .merge, history.captionOf(subject), &files, .{ .is_head = true, .subject = subject }),
        checkpoint("c1", .agent_turn, "add the pack", &files, .{ .subject = "agent: add the pack" }),
    };
    const model = try cards.build(arena, .{ .arena = &arena_state, .checkpoints = &checkpoints, .head = "c2", .effective_head = "c2", .branch = "master", .main_line = "" }, now);
    const merged = model.rows[0];
    try expectEqual(cards.RowKind.merge, merged.kind);
    try expectEqualStrings("Merge", cards.kindLabel(merged.kind));
    try expectEqualStrings("fox-pack", merged.lane);
    try expectEqualStrings("fox-pack: make the pack smaller", merged.caption);
    try expectEqualStrings("", model.rows[1].lane);
    // Undo reverts the merge as one checkpoint, and says it is the lane's.
    try expectEqual(@as(?usize, 0), model.stack.undo);
    var buffer: [96]u8 = undefined;
    try expectEqualStrings("the merge of fox-pack", cards.undoWhat(model.undoRow().?, &buffer));
    try expectEqualStrings("\"add the pack\"", cards.undoWhat(&model.rows[1], &buffer));
    // The filter finds it by its lane.
    var found: [4]usize = undefined;
    try expectEqual(@as(usize, 1), cards.filter(&model, "fox-pack", &found));

    // Undone, the revert still names the lane it took back.
    var undone = [_]api.Checkpoint{
        checkpoint("c3", .undo, history.captionOf(undo_subject), &files, .{ .is_head = true, .subject = undo_subject }),
        checkpoints[0],
    };
    undone[1].is_head = false;
    const after = try cards.build(arena, .{ .arena = &arena_state, .checkpoints = &undone, .head = "c3", .effective_head = "c3", .branch = "master", .main_line = "" }, now);
    try expectEqual(cards.RowKind.undo, after.rows[0].kind);
    try expectEqualStrings("fox-pack", after.rows[0].lane);
    try expectEqualStrings("fox-pack: make the pack smaller", after.rows[0].caption);
    try expectEqual(@as(?usize, 0), after.stack.redo);
}
