//! `cut_off.zig`: what a write of the history had moved aside is back when the project is
//! opened after a crash, and no window puts back what another one is just moving.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../ops/api.zig");
const cut_off = @import("cut_off.zig");
const history = @import("history.zig");
const ops_mod = @import("../ops/ops.zig");
const patient_lock = @import("../util/patient_lock.zig");
const shared_file = @import("../util/shared_file.zig");
const stage = @import("cut_off_stage.zig");
const written_over = @import("written_over.zig");
const written_over_tests = @import("written_over_tests.zig");

const testing = std.testing;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Dir = std.Io.Dir;
const Game = written_over_tests.Game;
const io = testing.io;

const own = "written by hand, and nowhere else\n";
const later = "of the last checkpoint\n";
const changed = "-- by hand\n";

/// What is on the disk and in no checkpoint before each operation, but for `later.txt`.
const mine = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "notes.txt", .text = own },
    .{ .name = "scripts/a.lua", .text = changed },
    .{ .name = "later.txt", .text = later },
};

/// An operation that writes over `mine`, and the crash after so many of its sets.
const Cut = struct {
    does: enum { rollback, discard, switches },
    after: usize,

    fn do(self: Cut, ops: api.Ops) !void {
        const choices: api.RollbackChoices = .{ .deleted = .keep_aside, .dirty = .discard };
        switch (self.does) {
            .rollback => (try ops.rollback(allocator, .{ .id = "HEAD~2", .choices = choices })).deinit(),
            .discard => (try ops.rollback(allocator, .{ .id = "HEAD", .choices = choices })).deinit(),
            .switches => (try ops.switchTo(allocator, .{ .fork = "older", .choices = choices })).deinit(),
        }
    }
};

/// `written_over_tests.Game` with a checkpoint more and `mine` in it.
fn gameOfMine() !Game {
    var game = try Game.init(written_over_tests.places[0]);
    errdefer game.deinit();
    try game.write("later.txt", later);
    try game.commit("agent: later");
    try game.write("notes.txt", own);
    try game.write("scripts/a.lua", changed);
    // Without this one there is no project to open.
    const project = try readOf(&game, game.root, "project.json");
    try game.write("project.json", try std.mem.concat(game.arena.allocator(), u8, &.{ project, "\n" }));
    return game;
}

fn readOf(game: *Game, root: []const u8, name: []const u8) ![]const u8 {
    const arena = game.arena.allocator();
    return Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ root, name }), arena, .limited(1 << 20)) catch |err| {
        if (err != error.FileNotFound) std.debug.print("{s}: {s}\n", .{ name, @errorName(err) });
        return err;
    };
}

/// Do `cut` in the project `root`, and take what a crash in it leaves as `name` beside it.
fn crashIn(game: *Game, root: []const u8, cut: Cut, name: []const u8) ![]const u8 {
    const arena = game.arena.allocator();
    const copy = try std.fs.path.join(arena, &.{ std.fs.path.dirname(game.root).?, name });
    var crash: stage.Crash = .{ .arena = arena, .root = root, .copy = copy, .after = cut.after };
    const session = if (std.mem.eql(u8, root, game.root)) game.session else try ops_mod.Session.open(allocator, io, root);
    defer if (session != game.session) session.deinit();
    crash.begin();
    const did = cut.do(session.ops());
    try crash.end();
    try did;
    return copy;
}

fn setsIn(game: *Game, root: []const u8) ![]const api.AsideSet {
    var opened = try history.History.open(allocator, io, root);
    defer opened.deinit();
    return (try opened.listAside(game.arena.allocator())).items;
}

test "what is moved aside when a rollback, a Discard or a switch is cut off is back when the project is opened" {
    for ([_]Cut{
        // What the checkpoint deletes, what is in the way, what is discarded.
        .{ .does = .rollback, .after = 1 },
        .{ .does = .rollback, .after = 2 },
        .{ .does = .rollback, .after = 3 },
        .{ .does = .discard, .after = 1 },
        .{ .does = .switches, .after = 1 },
        .{ .does = .switches, .after = 2 },
    }) |cut| {
        errdefer std.debug.print("{t}, after {d} set(s)\n", .{ cut.does, cut.after });
        var game = try gameOfMine();
        defer game.deinit();
        const arena = game.arena.allocator();
        const project = try readOf(&game, game.root, "project.json");
        const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
        const copy = try crashIn(&game, game.root, cut, "crashed");

        // There is something to put back, and the project can be opened.
        var gone: usize = 0;
        for (mine) |file| if (readOf(&game, copy, file.name)) |_| {} else |err| {
            try expectEqual(error.FileNotFound, err);
            gone += 1;
        };
        try expect(gone > 0);
        try expectEqualStrings(project, try readOf(&game, copy, "project.json"));

        const mended = cut_off.mend(arena, io, copy) orelse return error.NothingMended;
        for (mine) |file| try expectEqualStrings(file.text, try readOf(&game, copy, file.name));
        try expectEqualStrings(project, try readOf(&game, copy, "project.json"));
        // `project.json` never left.
        try expectEqual(gone, mended.back.len);
        try expectEqual(@as(usize, 0), mended.left.len);
        try expectEqual(@as(usize, 0), (try setsIn(&game, copy)).len);
        var runner: history.Runner = .{ .io = io, .root = copy };
        try expectEqualStrings(head, (try runner.probe(arena, &.{ "rev-parse", "HEAD" })).?);
        try expectEqual(null, cut_off.mend(arena, io, copy));

        // The one that was not cut off is done, and nothing of it is put back.
        try expectEqual(null, cut_off.mend(arena, io, game.root));
    }
}

test "what is there by now stays, the other one stays kept aside, and one line says both" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const copy = try crashIn(&game, game.root, .{ .does = .rollback, .after = 3 }, "crashed");
    const newer = "written after the crash\n";
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ copy, "notes.txt" }), .data = newer });

    const mended = cut_off.mend(arena, io, copy) orelse return error.NothingMended;
    try expectEqualStrings(newer, try readOf(&game, copy, "notes.txt"));
    try expectEqualStrings(changed, try readOf(&game, copy, "scripts/a.lua"));
    try expectEqualStrings(later, try readOf(&game, copy, "later.txt"));
    const sets = try setsIn(&game, copy);
    try expectEqual(@as(usize, 1), sets.len);
    try expectEqualStrings(own, try readOf(&game, copy, try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/notes.txt", .{sets[0].id})));
    const words = try std.fmt.allocPrint(arena, "{f}", .{mended});
    try expect(std.mem.startsWith(u8, words, "zigame was stopped while it wrote files of the history. Back where they were: "));
    try expect(std.mem.endsWith(u8, words, try std.fmt.allocPrint(arena, " Kept aside as {s}, for there is another one in its place: notes.txt.", .{sets[0].id})));
    try expect(std.mem.indexOfScalar(u8, words, '\n') == null);
    // It is a set like any other from now on.
    try expectEqual(null, cut_off.mend(arena, io, copy));
    var opened = try history.History.open(allocator, io, copy);
    defer opened.deinit();
    (try opened.restoreAside(allocator, sets[0].id)).deinit();
    try expectEqualStrings(own, try readOf(&game, copy, "notes.txt"));
}

test "after two crashes in a row the later file is back, and the earlier one is kept" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const first = try crashIn(&game, game.root, .{ .does = .rollback, .after = 3 }, "crashed");
    // Whoever opened it was another window's neighbour, or another program: nothing was put back.
    const newer = "written after the crash\n";
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ first, "notes.txt" }), .data = newer });
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ first, "later.txt" }), .data = later });
    const second = try crashIn(&game, first, .{ .does = .rollback, .after = 2 }, "crashed again");
    try expectEqual(error.FileNotFound, readOf(&game, second, "notes.txt"));

    _ = cut_off.mend(arena, io, second) orelse return error.NothingMended;
    try expectEqualStrings(newer, try readOf(&game, second, "notes.txt"));
    try expectEqualStrings(changed, try readOf(&game, second, "scripts/a.lua"));
    try expectEqualStrings(later, try readOf(&game, second, "later.txt"));
    const sets = try setsIn(&game, second);
    try expectEqual(@as(usize, 1), sets.len);
    try expectEqualStrings(own, try readOf(&game, second, try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/notes.txt", .{sets[0].id})));
}

test "of two sets with a file of one name the later one's is back, in whatever order the folder is read" {
    for ([_][2]u32{ .{ 1000, 2000 }, .{ 2000, 1000 } }) |made| {
        var game = try gameOfMine();
        defer game.deinit();
        const arena = game.arena.allocator();
        const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
        try Dir.cwd().deleteFile(io, try game.path("notes.txt"));
        var opened = try history.History.open(allocator, io, game.root);
        defer opened.deinit();
        for ([_][]const u8{ "a", "b" }, made) |id, when| {
            try game.write(try std.fmt.allocPrint(arena, ".zigame/aside/{s}/unfinished", .{id}), head);
            try game.write(try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/notes.txt", .{id}), id);
            try opened.writeAsideManifest(arena, .{
                .id = id,
                .reason = written_over.reason_over,
                .target = head,
                .from = head,
                .created = 1_700_000_000,
                .created_ns = when,
                .files = &.{.{ .path = "notes.txt", .size = 1 }},
            });
        }
        const mended = cut_off.mend(arena, io, game.root) orelse return error.NothingMended;
        try game.holds("notes.txt", if (made[0] > made[1]) "a" else "b");
        try expectEqual(@as(usize, 1), mended.left.len);
    }
}

/// Goes on for a moment after the crash, and then writes what the checkpoint has.
const SlowGit = struct {
    root: []const u8,
    /// Where it puts the project.
    commit: ?[]const u8 = null,
    failed: ?anyerror = null,

    fn run(self: *SlowGit) void {
        self.write() catch |err| {
            self.failed = err;
        };
    }

    fn write(self: *SlowGit) !void {
        var project = try Dir.cwd().openDir(io, self.root, .{});
        defer project.close(io);
        try std.Io.sleep(io, .fromMilliseconds(300), .awake);
        if (self.commit) |commit| {
            try project.writeFile(io, .{ .sub_path = ".git/refs/heads/master", .data = commit });
        } else try project.writeFile(io, .{ .sub_path = "notes.txt", .data = "of the history\n" });
        try project.deleteFile(io, ".git/index.lock");
    }
};

test "a git that goes on after the crash writes over nothing that was put back" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const copy = try crashIn(&game, game.root, .{ .does = .rollback, .after = 3 }, "crashed");
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ copy, ".git", "index.lock" }), .data = "" });
    var slow: SlowGit = .{ .root = copy };
    const thread = try std.Thread.spawn(.{}, SlowGit.run, .{&slow});
    const mended = cut_off.mend(arena, io, copy);
    thread.join();
    if (slow.failed) |err| return err;

    try expectEqualStrings("of the history\n", try readOf(&game, copy, "notes.txt"));
    const sets = try setsIn(&game, copy);
    try expectEqual(@as(usize, 1), sets.len);
    try expectEqualStrings(own, try readOf(&game, copy, try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/notes.txt", .{sets[0].id})));
    try expectEqualStrings(changed, try readOf(&game, copy, "scripts/a.lua"));
    try expectEqualStrings(later, try readOf(&game, copy, "later.txt"));
    try expectEqual(@as(usize, 1), mended.?.left.len);
}

test "where the project is is asked once git is through: a commit that it was at counts" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const copy = try crashIn(&game, game.root, .{ .does = .rollback, .after = 3 }, "crashed");
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ copy, ".git", "index.lock" }), .data = "" });
    // The game went on: the rollback is its HEAD.
    var slow: SlowGit = .{ .root = copy, .commit = (try game.ask(&.{ "rev-parse", "HEAD~2" })).? };
    const thread = try std.Thread.spawn(.{}, SlowGit.run, .{&slow});
    const mended = cut_off.mend(arena, io, copy);
    thread.join();
    if (slow.failed) |err| return err;
    try expectEqual(@as(usize, 0), mended.?.back.len + mended.?.left.len);
    try expect(mended.?.stay.len > 0);
    try expectEqual(error.FileNotFound, readOf(&game, copy, "later.txt"));
}

test "while git does not get through, all stays kept aside and is said, and it comes back later" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const patience = cut_off.git_ms;
    cut_off.git_ms = 60;
    defer cut_off.git_ms = patience;
    const copy = try crashIn(&game, game.root, .{ .does = .rollback, .after = 3 }, "crashed");
    const index_lock = try std.fs.path.join(arena, &.{ copy, ".git", "index.lock" });
    try Dir.cwd().writeFile(io, .{ .sub_path = index_lock, .data = "" });

    for (0..2) |_| {
        const mended = cut_off.mend(arena, io, copy) orelse return error.NothingMended;
        try expectEqual(error.FileNotFound, readOf(&game, copy, "notes.txt"));
        try expectEqual(@as(usize, 0), mended.back.len + mended.left.len);
        try expect(mended.waiting.len > 0);
        const words = try std.fmt.allocPrint(arena, "{f}", .{mended});
        for (mended.waiting) |one| try expect(std.mem.indexOf(u8, words, one.id) != null);
        for ([_][]const u8{ "notes.txt", "index.lock" }) |name| try expect(std.mem.indexOf(u8, words, name) != null);
    }
    try Dir.cwd().deleteFile(io, index_lock);
    _ = cut_off.mend(arena, io, copy) orelse return error.NothingMended;
    for (mine) |file| try expectEqualStrings(file.text, try readOf(&game, copy, file.name));
    try expectEqual(@as(usize, 0), (try setsIn(&game, copy)).len);
}

test "a crash once git is through puts nothing back, and says what is kept aside" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const copy = try crashIn(&game, game.root, .{ .does = .rollback, .after = 3 }, "crashed");
    var runner: history.Runner = .{ .io = io, .root = copy };
    try expect(try runner.succeeds(arena, &.{ "commit", "-q", "--allow-empty", "-m", "rollback: the older one" }));
    const sets = try setsIn(&game, copy);
    const mended = cut_off.mend(arena, io, copy) orelse return error.NothingMended;
    try expectEqual(@as(usize, 0), mended.back.len + mended.left.len);
    try expectEqual(error.FileNotFound, readOf(&game, copy, "notes.txt"));
    try expectEqual(sets.len, (try setsIn(&game, copy)).len);
    // Whoever rolled back was not told any more.
    const words = try std.fmt.allocPrint(arena, "{f}", .{mended});
    for (sets) |set| {
        try expect(std.mem.indexOf(u8, words, try std.fmt.allocPrint(arena, " Kept aside as {s}: ", .{set.id})) != null);
        for (set.files) |file| try expect(std.mem.indexOf(u8, words, file.path) != null);
    }
    try expect(mended.keeps());
    try expectEqual(null, cut_off.mend(arena, io, copy));
}

test "a set without its list is not taken away while there is a file in it" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    // Stopped before the list, and a list that nobody can read.
    try game.write(".zigame/aside/early/unfinished", head);
    try game.write(".zigame/aside/torn/unfinished", head);
    try game.write(".zigame/aside/torn/manifest.json", "{\"zigame_aside\":");
    try game.write(".zigame/aside/torn/files/a.txt", own);
    try expect(!(cut_off.mend(arena, io, game.root) orelse return error.NothingMended).any());
    try expect(!game.has(".zigame/aside/early"));
    try game.holds(".zigame/aside/torn/files/a.txt", own);
}

test "a set that another window is just making is not restored and not deleted, and one of a window that stopped is" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    var maker = try history.History.open(allocator, io, game.root);
    defer maker.deinit();
    var other = try history.History.open(allocator, io, game.root);
    defer other.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    var ids: [2][]const u8 = undefined;
    for ([_][]const u8{ "notes.txt", "later.txt" }, &ids) |file, *id| id.* = (try written_over.keep(&maker, arena, &.{file}, written_over.reason_over, head, head)).?.id;
    // Its git comes next, and would write over what is there.
    for (ids) |id| {
        try testing.expectError(error.IoFailed, other.restoreAside(allocator, id));
        try testing.expectError(error.IoFailed, other.deleteAside(allocator, id));
    }
    try expect(!game.has("notes.txt"));
    try expect(!game.has("later.txt"));
    try expectEqual(@as(usize, 2), (try setsIn(&game, game.root)).len);

    // It stopped: the marks are there, and nobody has the lock.
    maker.unfinished.lock.?.close(io);
    maker.unfinished = .{};
    (try other.restoreAside(allocator, ids[0])).deinit();
    try game.holds("notes.txt", own);
    _ = try other.deleteAside(allocator, ids[1]);
    try expectEqual(@as(usize, 0), (try setsIn(&game, game.root)).len);
}

test "a set whose mark is torn goes back like any other" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    const copy = try crashIn(&game, game.root, .{ .does = .rollback, .after = 3 }, "crashed");
    for (try setsIn(&game, copy)) |set| try Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ copy, ".zigame/aside", set.id, "unfinished" }),
        .data = "",
    });
    _ = cut_off.mend(arena, io, copy) orelse return error.NothingMended;
    for (mine) |file| try expectEqualStrings(file.text, try readOf(&game, copy, file.name));
    try expectEqual(@as(usize, 0), (try setsIn(&game, copy)).len);
}

test "a set's mark and its list are on the disk before the first file leaves" {
    var game = try gameOfMine();
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, stage.Flushes.watch(try game.path("notes.txt")), game.root);
    defer opened.deinit();
    const kept = (try written_over.keep(&opened, arena, &.{ "notes.txt", "scripts/a.lua" }, written_over.reason_over, "HEAD", "HEAD")).?;
    for ([_][]const u8{ "unfinished", "manifest.json" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try expect(try stage.Flushes.had(try game.path(try std.fmt.allocPrint(arena, ".zigame/aside/{s}/{s}", .{ kept.id, name }))));
    }
    opened.unfinished.end(&opened, arena);
}

test "nothing is moved while another zigame puts files back and does not get on" {
    var game = try gameOfMine();
    defer game.deinit();
    try game.write(".zigame/aside/.lock", "");
    const held = try shared_file.create(.cwd(), io, try game.path(".zigame/aside/.lock"), .{});
    defer held.close(io);
    if (!(held.tryLock(io, .exclusive) catch return error.SkipZigTest)) return error.NotMine;
    const patience = patient_lock.quiet_ms;
    patient_lock.quiet_ms = 60;
    defer patient_lock.quiet_ms = patience;
    const cut: Cut = .{ .does = .rollback, .after = 1 };
    try testing.expectError(error.IoFailed, cut.do(game.session.ops()));
    for (mine) |file| try game.holds(file.name, file.text);
    try expectEqual(@as(usize, 0), (try setsIn(&game, game.root)).len);
}

test "nothing is kept aside through a link: the operation does not begin" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // making one needs a right
    for ([_][]const u8{ ".zigame", ".zigame/aside" }) |name| {
        errdefer std.debug.print("{s} is a link\n", .{name});
        var game = try gameOfMine();
        defer game.deinit();
        const elsewhere = try std.fs.path.join(game.arena.allocator(), &.{ std.fs.path.dirname(game.root).?, "elsewhere" });
        try Dir.cwd().createDirPath(io, elsewhere);
        try Dir.cwd().deleteTree(io, try game.path(name));
        try Dir.cwd().symLink(io, elsewhere, try game.path(name), .{});
        const cut: Cut = .{ .does = .rollback, .after = 1 };
        try testing.expectError(error.IoFailed, cut.do(game.session.ops()));
        for (mine) |file| try game.holds(file.name, file.text);
        // Other things of `.zigame/` may be in there.
        for ([_][]const u8{ "aside", ".lock", ".gitignore", "files" }) |left| {
            errdefer std.debug.print("{s} is there\n", .{left});
            try testing.expectError(error.FileNotFound, Dir.cwd().access(io, try std.fs.path.join(game.arena.allocator(), &.{ elsewhere, left }), .{}));
        }
    }
}

test "of two sets of one second the later one is first, also once a part of it is back" {
    var game = try Game.init(written_over_tests.places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, io, game.root);
    defer opened.deinit();
    const files = [_]history.AsideFile{ .{ .path = "a.txt", .size = 1 }, .{ .path = "b.txt", .size = 1 } };
    // By name alone "c" would be first or last.
    for ([_][]const u8{ "b", "c", "a" }, 1..) |id, order| try opened.writeAsideManifest(arena, .{
        .id = id,
        .reason = written_over.reason_discarded,
        .target = "",
        .from = "",
        .created = 1_700_000_000,
        .created_ns = @intCast(order * 1000),
        .files = &files,
    });
    try opened.keepOnly(arena, "c", &.{"b.txt"});
    const listed = try opened.listAside(arena);
    for ([_][]const u8{ "a", "c", "b" }, listed.items) |id, set| try expectEqualStrings(id, set.id);
    try expectEqual(@as(i64, 1_700_000_000), listed.items[1].created);
    try expectEqual(@as(usize, 1), listed.items[1].files.len);
}
