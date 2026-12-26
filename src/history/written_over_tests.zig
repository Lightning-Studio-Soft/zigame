//! `written_over.zig`: what no checkpoint holds outlives every write of the history,
//! is named, and is back once the project is where it was. Real `git`, in a throwaway
//! project; what is lost here without a copy, Git loses without a word.
const std = @import("std");
const builtin = @import("builtin");
const history = @import("history.zig");
const merge = @import("merge.zig");
const stage = @import("cut_off_stage.zig");
const written_over = @import("written_over.zig");
const git_process = @import("../util/git_process.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");

const testing = std.testing;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const Session = ops_mod.Session;

const theirs = "of the history\n";
const own = "written by hand, and nowhere else\n";

/// Where the history has a file, and what somebody has there.
pub const Place = struct {
    /// The file of the older checkpoint.
    held: []const u8,
    /// The file on this disk alone.
    mine: []const u8,
    /// The line of `.gitignore` that names it, or "".
    ignore: []const u8,
};
pub const places = [_]Place{
    .{ .held = "notes.txt", .mine = "notes.txt", .ignore = "/notes.txt\n" },
    .{ .held = "notes.txt", .mine = "notes.txt", .ignore = "" },
    // A folder of that name, and a file where the folder has to be.
    .{ .held = "notes", .mine = "notes/today/list.txt", .ignore = "/notes\n" },
    .{ .held = "notes", .mine = "notes/list.txt", .ignore = "" },
    .{ .held = "notes/plan.txt", .mine = "notes", .ignore = "/notes\n" },
    .{ .held = "notes/plan.txt", .mine = "notes", .ignore = "" },
    .{ .held = "été/my notes.txt", .mine = "été/my notes.txt", .ignore = "" },
} ++ if (builtin.os.tag == .windows) [0]Place{} else [_]Place{
    // Git puts such a name in quotes.
    .{ .held = "\"notes\".txt", .mine = "\"notes\".txt", .ignore = "" },
};

/// A project whose last checkpoint has no `held` and the one before it has. A fork,
/// `older`, is at that one. `scripts/a.lua` is `-- 1` in it and `-- 2` in the last.
pub const Game = struct {
    tmp: testing.TmpDir,
    root: []u8,
    arena: std.heap.ArenaAllocator,
    session: *Session,

    pub fn init(place: Place) !Game {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(testing.io, &buffer)], "game" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = false });
        project.deinit();
        var self: Game = .{ .tmp = tmp, .root = root, .arena = .init(allocator), .session = undefined };
        errdefer self.arena.deinit();
        if ((try self.ask(&.{ "init", "-q" })) == null) return error.SkipZigTest;
        try self.git(&.{ "symbolic-ref", "HEAD", "refs/heads/master" });
        try self.git(&.{ "config", "core.autocrlf", "false" });
        try self.write(".gitignore", try std.mem.concat(self.arena.allocator(), u8, &.{ ".zigame/\n", place.ignore }));
        try self.commit("agent: a game");
        try self.write("scripts/a.lua", "-- 1\n");
        try self.write(place.held, theirs);
        try self.git(&.{ "add", "-f", "--", place.held });
        try self.commit("agent: with notes");
        try self.git(&.{ "branch", "fork/older" });
        try self.git(&.{ "rm", "-q", "--", place.held });
        try self.write("scripts/a.lua", "-- 2\n");
        try self.commit("agent: without notes");
        self.session = try Session.open(allocator, testing.io, root);
        return self;
    }

    pub fn deinit(self: *Game) void {
        self.session.deinit();
        self.arena.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn commit(self: *Game, subject: []const u8) !void {
        try self.git(&.{ "add", "-A" });
        try self.git(&.{ "commit", "-q", "-m", subject });
    }

    pub fn git(self: *Game, args: []const []const u8) !void {
        if ((try self.ask(args)) == null) {
            std.debug.print("git {s} failed\n", .{args[0]});
            return error.GitFailed;
        }
    }

    /// From now on a hook of the project's refuses every commit.
    fn refuseCommits(self: *Game) !void {
        try std.Io.Dir.cwd().createDirPath(testing.io, try self.path(".git/hooks"));
        try std.Io.Dir.cwd().writeFile(testing.io, .{
            .sub_path = try self.path(".git/hooks/pre-commit"),
            .data = "#!/bin/sh\nexit 1\n",
            .flags = .{ .permissions = .executable_file },
        });
    }

    /// What Git says, or null when it fails.
    pub fn ask(self: *Game, args: []const []const u8) !?[]const u8 {
        var runner: @import("git.zig").Runner = .{ .io = testing.io, .root = self.root };
        return runner.probe(self.arena.allocator(), args);
    }

    pub fn path(self: *Game, relative: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, relative });
    }

    pub fn write(self: *Game, relative: []const u8, text: []const u8) !void {
        const absolute = try self.path(relative);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(absolute).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = absolute, .data = text });
    }

    pub fn holds(self: *Game, relative: []const u8, text: []const u8) !void {
        const found = std.Io.Dir.cwd().readFileAlloc(testing.io, try self.path(relative), self.arena.allocator(), .limited(1 << 20)) catch |err| {
            std.debug.print("{s}: {s}\n", .{ relative, @errorName(err) });
            return err;
        };
        try expectEqualStrings(text, found);
    }

    pub fn has(self: *Game, relative: []const u8) bool {
        std.Io.Dir.cwd().access(testing.io, self.path(relative) catch return false, .{}) catch return false;
        return true;
    }

    /// What the file system knows the file by, whatever it is called.
    fn fileNumber(self: *Game, relative: []const u8) !std.Io.File.INode {
        return (try std.Io.Dir.cwd().statFile(testing.io, try self.path(relative), .{})).inode;
    }

    /// The sets that are kept aside for `reason`.
    fn sets(self: *Game, reason: []const u8) ![]const api.AsideSet {
        const listed = try self.session.ops().listAside(self.arena.allocator());
        var found: std.ArrayList(api.AsideSet) = .empty;
        for (listed.items) |set| if (std.mem.eql(u8, set.reason, reason)) try found.append(self.arena.allocator(), set);
        return found.items;
    }

    /// The one set there is for `reason`.
    fn theSet(self: *Game, reason: []const u8) !api.AsideSet {
        const found = try self.sets(reason);
        return if (found.len == 1) found[0] else error.NotOneSet;
    }

    /// There is one set for `reason`, called `id`, with the file `name` that says `text`.
    fn keeps(self: *Game, reason: []const u8, id: []const u8, name: []const u8, text: []const u8) !void {
        const set = try self.theSet(reason);
        try expectEqualStrings(id, set.id);
        try expectEqual(@as(usize, 1), set.files.len);
        try expectEqualStrings(name, set.files[0].path);
        try self.holds(try std.fmt.allocPrint(self.arena.allocator(), ".zigame/aside/{s}/files/{s}", .{ id, name }), text);
    }

    /// Nobody would find anything in the way that was not there before.
    fn keepsNothing(self: *Game) !void {
        for ([_][]const u8{ written_over.reason_over, written_over.reason_discarded }) |reason| try expectEqual(@as(usize, 0), (try self.sets(reason)).len);
    }

    /// In no checkpoint of any line.
    fn inNoCheckpoint(self: *Game, text: []const u8) !void {
        const found = (try self.ask(&.{ "log", "--all", "--format=%h", "-S", std.mem.trim(u8, text, "\n") })) orelse return error.GitFailed;
        try expectEqualStrings("", found);
    }
};

/// `kept` as it was, once its result is gone.
fn copied(game: *Game, kept: ?written_over.Kept) !written_over.Kept {
    const one = kept orelse return error.NothingKept;
    const arena = game.arena.allocator();
    const files = try arena.alloc([]const u8, one.files.len);
    for (one.files, files) |file, *slot| slot.* = try arena.dupe(u8, file);
    return .{ .id = try arena.dupe(u8, one.id), .files = files };
}

const lose_nothing: api.RollbackChoices = .{ .deleted = .keep_aside, .dirty = .save_first };
const throw_away: api.RollbackChoices = .{ .deleted = .delete, .dirty = .discard };

test "a rollback and a switch keep aside what no checkpoint holds, by name, and it is back when they are" {
    for (places) |place| for ([_]bool{ false, true }) |switches| {
        errdefer std.debug.print("{s} over {s}, ignored by \"{s}\", a switch: {}\n", .{ place.held, place.mine, std.mem.trim(u8, place.ignore, "\n"), switches });
        var game = try Game.init(place);
        defer game.deinit();
        const ops = game.session.ops();
        try game.write(place.mine, own);
        try game.write("scratch.txt", "in nobody's way\n");

        // The card says so before anything is written.
        const plan = if (switches) try ops.planSwitch(allocator, "older") else try ops.planRollback(allocator, "HEAD~1");
        defer plan.deinit();
        try expectEqual(@as(usize, 1), plan.written_over.len);
        try expectEqualStrings(place.mine, plan.written_over[0]);
        try expectEqual(own.len, plan.written_over_bytes);
        try expectEqual(@as(u64, 0), plan.dirty_bytes);
        for (plan.untracked) |path| try expect(std.mem.indexOf(u8, path, "notes") == null);
        try expectEqual(@as(usize, 1), plan.untracked.len);
        try game.holds(place.mine, own);

        const over = over: {
            if (switches) {
                const result = try ops.switchTo(allocator, .{ .fork = "older", .choices = lose_nothing });
                defer result.deinit();
                break :over try copied(&game, result.kept.over);
            }
            const result = try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing });
            defer result.deinit();
            break :over try copied(&game, result.kept.over);
        };
        try game.holds(place.held, theirs);
        try game.holds("scripts/a.lua", "-- 1\n");
        try expectEqual(@as(usize, 1), over.files.len);
        try game.keeps(written_over.reason_over, over.id, place.mine, own);

        if (switches)
            (try ops.switchTo(allocator, .{ .fork = "master", .choices = throw_away })).deinit()
        else
            (try ops.returnToLatest(allocator, throw_away)).deinit();
        try game.holds(place.mine, own);
        try game.holds("scripts/a.lua", "-- 2\n");
        try game.holds("scratch.txt", "in nobody's way\n");
        try game.keepsNothing();
        try game.inNoCheckpoint(own);
    };
}

test "Undo keeps aside what Git would write over without a word, and says so; Redo brings it back" {
    for (places) |place| {
        errdefer std.debug.print("{s} over {s}, ignored by \"{s}\"\n", .{ place.held, place.mine, std.mem.trim(u8, place.ignore, "\n") });
        var game = try Game.init(place);
        defer game.deinit();
        try game.write(place.mine, own);

        if (place.ignore.len == 0) {
            // Nobody was asked: this one stops an Undo, and whoever pressed it is told why.
            try expectError(error.FileInTheWay, game.session.undoLastCheckpoint(allocator));
            try game.holds(place.mine, own);
            try game.holds("scripts/a.lua", "-- 2\n");
            try game.keepsNothing();
            continue;
        }
        const undone = try game.session.undoLastCheckpoint(allocator);
        defer Session.freeUndoResult(allocator, undone);
        try game.holds(place.held, theirs);
        try game.holds("scripts/a.lua", "-- 1\n");
        try game.keeps(written_over.reason_over, undone.aside.id, place.mine, own);
        try expectEqualStrings(place.mine, undone.aside.names);
        try expectEqualStrings(
            try std.fmt.allocPrint(game.arena.allocator(), "{s} was in no checkpoint, and the history has another one there", .{place.mine}),
            undone.aside.note,
        );

        const redone = try game.session.redoLastUndo(allocator);
        defer Session.freeRedoResult(allocator, redone);
        try expectEqualStrings("", redone.aside.note);
        try game.holds(place.mine, own);
        try game.holds("scripts/a.lua", "-- 2\n");
        try game.keepsNothing();
        try game.inNoCheckpoint(own);
    }
}

test "nothing is kept aside, and nothing said, where nobody has anything of their own" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const ops = game.session.ops();
    // The same to the last byte: Git writes what is there.
    try game.write("notes.txt", theirs);
    const undone = try game.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try expectEqualStrings("", undone.aside.id);
    try game.holds("notes.txt", theirs);
    try game.keepsNothing();

    Session.freeRedoResult(allocator, try game.session.redoLastUndo(allocator));
    try game.write("notes.txt", theirs);
    const result = try ops.rollback(allocator, .{ .id = "HEAD~2", .choices = lose_nothing });
    defer result.deinit();
    try expect(!result.kept.any());
    try game.holds("notes.txt", theirs);
    try game.keepsNothing();
}

test "what Discard throws away is kept aside, and comes back when somebody asks for it" {
    for ([_]bool{ false, true }) |switches| {
        errdefer std.debug.print("a switch: {}\n", .{switches});
        var game = try Game.init(places[0]);
        defer game.deinit();
        const ops = game.session.ops();
        const changed = "-- 2, and an hour of work\n";
        try game.write("scripts/a.lua", changed);
        const discarded = discarded: {
            if (switches) {
                const result = try ops.switchTo(allocator, .{ .fork = "older", .choices = throw_away });
                defer result.deinit();
                try expect(result.kept.over == null);
                break :discarded try copied(&game, result.kept.discarded);
            }
            const result = try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = throw_away });
            defer result.deinit();
            try expect(result.kept.over == null);
            break :discarded try copied(&game, result.kept.discarded);
        };
        try game.holds("scripts/a.lua", "-- 1\n");
        try game.keeps(written_over.reason_discarded, discarded.id, "scripts/a.lua", changed);

        // They chose to be rid of it: it does not come back by itself.
        if (switches)
            (try ops.switchTo(allocator, .{ .fork = "master", .choices = throw_away })).deinit()
        else
            (try ops.returnToLatest(allocator, throw_away)).deinit();
        try game.holds("scripts/a.lua", "-- 2\n");
        try game.keeps(written_over.reason_discarded, discarded.id, "scripts/a.lua", changed);

        const restored = try ops.restoreAside(allocator, discarded.id);
        defer restored.deinit();
        try expect(restored.commit.len > 0);
        try game.holds("scripts/a.lua", changed);
        try game.keepsNothing();
    }
}

test "a file that was in no checkpoint is put back by hand into none, and the change that it replaces is kept" {
    for ([_][]const u8{ "/notes.txt\n", "" }) |ignore| {
        errdefer std.debug.print("ignored by \"{s}\"\n", .{std.mem.trim(u8, ignore, "\n")});
        var game = try Game.init(.{ .held = "notes.txt", .mine = "notes.txt", .ignore = ignore });
        defer game.deinit();
        const ops = game.session.ops();
        try game.write("notes.txt", own);
        (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
        const set = try game.theSet(written_over.reason_over);
        // Somebody has worked on the history's since.
        const worked_on = "of the history, and a line more\n";
        try game.write("notes.txt", worked_on);
        const before = (try game.ask(&.{ "rev-parse", "HEAD" })).?;

        const restored = try ops.restoreAside(allocator, set.id);
        defer restored.deinit();
        try expectEqualStrings("", restored.commit);
        try expectEqualStrings("notes.txt", restored.restored[0]);
        try game.holds("notes.txt", own);
        try expectEqualStrings(before, (try game.ask(&.{ "rev-parse", "HEAD" })).?);
        try game.inNoCheckpoint(own);
        try expectEqual(@as(usize, 0), (try game.sets(written_over.reason_over)).len);
        try game.keeps(written_over.reason_discarded, (try copied(&game, restored.kept.discarded)).id, "notes.txt", worked_on);
    }
}

test "a write of the history that Git gives up leaves what no checkpoint holds as it was" {
    const Write = enum { rollback, another_line, undo };
    for (places) |place| for (std.enums.values(Write)) |how| {
        errdefer std.debug.print("{s} over {s}, ignored by \"{s}\", {t}\n", .{ place.held, place.mine, std.mem.trim(u8, place.ignore, "\n"), how });
        var game = try Game.init(place);
        defer game.deinit();
        var opened = try history.History.open(allocator, testing.io, game.root);
        defer opened.deinit();
        try game.write(place.mine, own);
        // Another git is at work, for all that this one knows.
        try game.write(".git/index.lock", "");
        switch (how) {
            .rollback => try expectError(error.GitFailed, opened.rollback(allocator, "HEAD~1", lose_nothing)),
            .another_line => try expectError(error.GitFailed, opened.switchTo(allocator, "older", lose_nothing)),
            .undo => try expectError(if (place.ignore.len == 0) error.FileInTheWay else error.GitFailed, game.session.undoLastCheckpoint(allocator)),
        }
        try game.holds(place.mine, own);
        try game.keepsNothing();
    };
}

test "a rollback that a hook refuses, once Git has written, leaves the project as it was" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    try game.write("later.txt", theirs);
    try game.commit("agent: one more");
    try game.refuseCommits();
    try game.write("notes.txt", own);
    try expectError(error.GitFailed, game.session.ops().rollback(allocator, .{ .id = "HEAD~2", .choices = lose_nothing }));
    try game.holds("scripts/a.lua", "-- 2\n");
    try game.holds("notes.txt", own);
    try game.holds("later.txt", theirs);
    // No change that waits for the next checkpoint, and no set.
    try expectEqualStrings("", (try game.ask(&.{ "status", "--porcelain" })).?);
    try expectEqual(@as(usize, 0), (try game.session.ops().listAside(game.arena.allocator())).items.len);
}

test "a merge keeps aside what the main copy has in no checkpoint, and Undo of it brings that back" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    try game.git(&.{ "switch", "-q", "-c", "lane/notes" });
    try game.write("notes.txt", theirs);
    try game.git(&.{ "add", "-f", "--", "notes.txt" });
    try game.commit("agent: notes again");
    try game.git(&.{ "switch", "-q", "master" });
    try game.write("notes.txt", own);

    const plan = try merge.plan(arena, testing.io, game.root, .{ .lane = "notes", .branch = "lane/notes" });
    const applied = try merge.apply(arena, testing.io, game.root, &plan);
    try game.holds("notes.txt", theirs);
    const set = try game.theSet(written_over.reason_over);
    try game.keeps(written_over.reason_over, set.id, "notes.txt", own);
    try expectEqualStrings(
        try std.fmt.allocPrint(arena, "notes.txt was in no checkpoint, and the history has another one there: kept aside as {s}", .{set.id}),
        applied.kept,
    );

    Session.freeUndoResult(allocator, try game.session.undoLastCheckpoint(allocator));
    try game.holds("notes.txt", own);
    try game.keepsNothing();
}

test "what was written over goes back over nothing that is there by now, and stays kept" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    try game.write("notes.txt", own);
    const kept = (try written_over.keep(&opened, arena, &.{"notes.txt"}, written_over.reason_over, head, head)).?;
    // Git is through.
    opened.unfinished.end(&opened, arena);
    try game.write("notes.txt", "a newer one\n");
    try written_over.comeBack(&opened, arena);
    try game.holds("notes.txt", "a newer one\n");
    try game.keeps(written_over.reason_over, kept.id, "notes.txt", own);

    try std.Io.Dir.cwd().deleteFile(testing.io, try game.path("notes.txt"));
    try written_over.comeBack(&opened, arena);
    try game.holds("notes.txt", own);
    try game.keepsNothing();
}

test "Redo stops at a new file of somebody's too, and goes on once it is away" {
    var game = try Game.init(.{ .held = "notes.txt", .mine = "plan.txt", .ignore = "" });
    defer game.deinit();
    try game.write("plan.txt", theirs);
    try game.commit("agent: a plan");
    Session.freeUndoResult(allocator, try game.session.undoLastCheckpoint(allocator));
    try game.write("plan.txt", own);
    try expectError(error.FileInTheWay, game.session.redoLastUndo(allocator));
    try game.holds("plan.txt", own);
    try game.keepsNothing();
    try std.Io.Dir.cwd().deleteFile(testing.io, try game.path("plan.txt"));
    Session.freeRedoResult(allocator, try game.session.redoLastUndo(allocator));
    try game.holds("plan.txt", theirs);
}

test "what is in the way is moved, however large it is: the set has the very file, and so has the place it goes back to" {
    for ([_]bool{ false, true }) |discards| {
        errdefer std.debug.print("a change that is discarded: {}\n", .{discards});
        var game = try Game.init(places[0]);
        defer game.deinit();
        const ops = game.session.ops();
        const name = if (discards) "scripts/a.lua" else "notes.txt";
        try game.write(name, own);
        const before = try game.fileNumber(name);
        const plan = try ops.planRollback(allocator, "HEAD~1");
        defer plan.deinit();
        try expectEqual(if (discards) own.len else 0, plan.dirty_bytes);
        (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = throw_away })).deinit();
        const set = try game.theSet(if (discards) written_over.reason_discarded else written_over.reason_over);
        try expectEqual(own.len, set.bytes());
        try expectEqual(before, try game.fileNumber(try std.fmt.allocPrint(game.arena.allocator(), ".zigame/aside/{s}/files/{s}", .{ set.id, name })));
        (try ops.restoreAside(allocator, set.id)).deinit();
        try expectEqual(before, try game.fileNumber(name));
        try game.holds(name, own);
    }
}

test "a file that goes with a rollback or a switch is moved aside as well, for whoever wants it kept" {
    for ([_]bool{ false, true }) |switches| {
        errdefer std.debug.print("a switch: {}\n", .{switches});
        var game = try Game.init(places[0]);
        defer game.deinit();
        const ops = game.session.ops();
        try game.write("later.txt", theirs);
        try game.commit("agent: one more");
        const before = try game.fileNumber("later.txt");
        const id = id: {
            if (switches) {
                const result = try ops.switchTo(allocator, .{ .fork = "older", .choices = lose_nothing });
                defer result.deinit();
                break :id try game.arena.allocator().dupe(u8, result.aside orelse return error.NothingKept);
            }
            const result = try ops.rollback(allocator, .{ .id = "HEAD~2", .choices = lose_nothing });
            defer result.deinit();
            break :id try game.arena.allocator().dupe(u8, result.aside orelse return error.NothingKept);
        };
        try expect(!game.has("later.txt"));
        try expectEqual(before, try game.fileNumber(try std.fmt.allocPrint(game.arena.allocator(), ".zigame/aside/{s}/files/later.txt", .{id})));
        const restored = try ops.restoreAside(allocator, id);
        defer restored.deinit();
        try expect(restored.commit.len > 0);
        try game.holds("later.txt", theirs);
    }
}

test "a folder that Git leaves alone is asked about once, whatever is in it, and is back as it was" {
    var game = try Game.init(.{ .held = "notes", .mine = "notes/1.txt", .ignore = "/notes\n" });
    defer game.deinit();
    const arena = game.arena.allocator();
    const ops = game.session.ops();
    try game.write("notes/1.txt", own);
    // The first one also finds the repository.
    (try ops.planRollback(allocator, "HEAD~1")).deinit();
    const asked = asked: {
        const before = git_process.spawnCount();
        (try ops.planRollback(allocator, "HEAD~1")).deinit();
        break :asked git_process.spawnCount() - before;
    };
    const many = 200;
    for (2..many + 1) |number| try game.write(try std.fmt.allocPrint(arena, "notes/{d}/{d}.txt", .{ number % 7, number }), own);
    const before = git_process.spawnCount();
    const plan = try ops.planRollback(allocator, "HEAD~1");
    defer plan.deinit();
    try expectEqual(asked, git_process.spawnCount() - before);
    try expectEqual(@as(usize, many), plan.written_over.len);
    try expectEqual(@as(u64, many * own.len), plan.written_over_bytes);

    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
    try game.holds("notes", theirs);
    try expectEqual(@as(usize, many), (try game.theSet(written_over.reason_over)).files.len);
    (try ops.returnToLatest(allocator, throw_away)).deinit();
    try game.keepsNothing();
    for ([_][]const u8{ "notes/1.txt", "notes/2/2.txt", "notes/4/200.txt" }) |file| try game.holds(file, own);
}

test "where nothing can be kept aside, nothing is written over" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const before = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    try game.write("notes.txt", own);
    // A file is where the folder of the sets has to be.
    try game.write(".zigame/aside", "");
    try expectError(error.IoFailed, game.session.ops().rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing }));
    try game.holds("notes.txt", own);
    try game.holds("scripts/a.lua", "-- 2\n");
    try expectEqualStrings(before, (try game.ask(&.{ "rev-parse", "HEAD" })).?);
}

test "a set that was interrupted half-way gives back what it has, and is gone" {
    for ([_]bool{ false, true }) |by_hand| {
        errdefer std.debug.print("restored by hand: {}\n", .{by_hand});
        var game = try Game.init(places[0]);
        defer game.deinit();
        const arena = game.arena.allocator();
        var opened = try history.History.open(allocator, testing.io, game.root);
        defer opened.deinit();
        const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
        // The list names two; the computer stopped before the second one left.
        try game.write("a.txt", own);
        try game.write("b.txt", own);
        const kept = (try written_over.keep(&opened, arena, &.{ "a.txt", "b.txt" }, written_over.reason_over, head, head)).?;
        // Git is through.
        opened.unfinished.end(&opened, arena);
        try written_over.bringBack(&opened, arena, kept.id, "b.txt");
        try expect(!game.has("a.txt") and game.has("b.txt"));
        if (by_hand)
            (try game.session.ops().restoreAside(allocator, kept.id)).deinit()
        else
            try written_over.comeBack(&opened, arena);
        try game.holds("a.txt", own);
        try game.holds("b.txt", own);
        try game.keepsNothing();
    }
}

test "a set that can't be put back whole stays whole, and what was there stays there" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    try game.write("a.txt", own);
    try game.write("b.txt", own);
    const kept = (try written_over.keep(&opened, arena, &.{ "a.txt", "b.txt" }, written_over.reason_over, head, head)).?;
    // Git is through.
    opened.unfinished.end(&opened, arena);
    // A checkpoint has something else in the place of the second.
    try game.write("a.txt", "a newer one\n");
    try game.write("b.txt/inside.txt", "a folder by now\n");
    try game.git(&.{ "add", "--", "b.txt" });
    try game.git(&.{ "commit", "-q", "-m", "edit: a folder" });
    try expectError(error.IoFailed, opened.restoreAside(allocator, kept.id));
    try game.holds("a.txt", "a newer one\n");
    try game.holds("b.txt/inside.txt", "a folder by now\n");
    const set = try game.theSet(written_over.reason_over);
    try expectEqual(@as(usize, 2), set.files.len);
    for ([_][]const u8{ "a.txt", "b.txt" }) |file| try game.holds(try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/{s}", .{ kept.id, file }), own);
}

test "a restore that a hook refuses leaves the set whole, and the checkpoint's own file where it was" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const ops = game.session.ops();
    try game.write("scripts/a.lua", "-- mine\n");
    try game.write("scripts/b.lua", "-- mine too\n");
    try game.git(&.{ "add", "--", "scripts/b.lua" });
    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = throw_away })).deinit();
    // A file that was only staged stays on the disk: nobody has thrown it away.
    try game.keeps(written_over.reason_discarded, (try game.theSet(written_over.reason_discarded)).id, "scripts/a.lua", "-- mine\n");
    try game.refuseCommits();
    try expectError(error.GitFailed, ops.restoreAside(allocator, (try game.theSet(written_over.reason_discarded)).id));
    try game.holds("scripts/a.lua", "-- 1\n");
    try expectEqualStrings("", (try game.ask(&.{ "status", "--porcelain", "--untracked-files=no" })).?);
    try game.keeps(written_over.reason_discarded, (try game.theSet(written_over.reason_discarded)).id, "scripts/a.lua", "-- mine\n");
}

test "one set is deleted when somebody asks for it by name, and nothing else is" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    const ops = game.session.ops();
    try game.write("notes.txt", own);
    try game.write("scripts/a.lua", "-- mine\n");
    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = throw_away })).deinit();
    const over = try game.theSet(written_over.reason_over);
    const discarded = try game.theSet(written_over.reason_discarded);
    const listed = try ops.listAside(arena);
    try expectEqual(over.bytes() + discarded.bytes(), listed.bytes());

    const project = ".zigame/aside/no-list/manifest.json.txt";
    try game.write(project, "not a set\n");
    for ([_][]const u8{ "../..", "..", ".", "", "a/b", "nothing-here", "no-list" }) |id| {
        errdefer std.debug.print("\"{s}\"\n", .{id});
        try expectError(error.NotFound, ops.deleteAside(allocator, id));
    }
    try expect(game.has("project.json") and game.has(".git"));
    try game.holds(project, "not a set\n");

    const before = game.session.historyRevision();
    const deleted = try ops.deleteAside(allocator, over.id);
    try expectEqual(@as(u32, 1), deleted.files);
    try expectEqual(own.len, deleted.bytes);
    try expect(game.session.historyRevision() != before);
    try expect(!game.has(try std.fmt.allocPrint(arena, ".zigame/aside/{s}", .{over.id})));
    try game.keeps(written_over.reason_discarded, discarded.id, "scripts/a.lua", "-- mine\n");
    try game.holds("notes.txt", theirs);
    try expectError(error.NotFound, ops.deleteAside(allocator, over.id));
}

test "a set as long as a whole library of files is still in the list, and can be deleted" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var list: std.Io.Writer.Allocating = .init(arena);
    try list.writer.writeAll("{\"zigame_aside\":1,\"id\":\"long\",\"reason\":\"written over\",\"target\":\"a\",\"from\":\"b\",\"created\":0,\"files\":[");
    const many = 20_000;
    for (0..many) |number| try list.writer.print("{s}{{\"path\":\"library/a folder with a long name for a picture/{d}.png\",\"size\":1048576}}", .{ if (number == 0) "" else ",", number });
    try list.writer.writeAll("]}");
    try expect(list.written().len > 1 << 20);
    try game.write(".zigame/aside/long/manifest.json", list.written());
    const set = try game.theSet(written_over.reason_over);
    try expectEqual(@as(usize, many), set.files.len);
    try expectEqual(@as(u64, many << 20), set.bytes());
    try expectEqual(@as(u32, many), (try game.session.ops().deleteAside(allocator, "long")).files);
    try game.keepsNothing();
}

test "sets of one checkpoint can be many: the next one still has a name" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    for (0..150) |number| {
        const name = if (number == 0) "ffa9c72" else try std.fmt.allocPrint(arena, "ffa9c72-{d}", .{number + 1});
        try std.Io.Dir.cwd().createDirPath(testing.io, try game.path(try std.mem.concat(arena, u8, &.{ ".zigame/aside/", name })));
    }
    try expectEqualStrings("ffa9c72-151", try opened.newAsideId(arena, "ffa9c72"));
}

test "a link is kept as a link, and what it leads to is not touched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // making one needs a right
    // To a folder of the person's, and in the place of a folder of the history's.
    const folder: Place = .{ .held = "notes/plan.txt", .mine = "notes", .ignore = "/notes\n" };
    for ([_]Place{ places[0], folder }) |place| {
        errdefer std.debug.print("{s}\n", .{place.held});
        var game = try Game.init(place);
        defer game.deinit();
        const ops = game.session.ops();
        try game.write("shared/plan.txt", own);
        try std.Io.Dir.cwd().symLink(testing.io, "shared", try game.path(place.mine), .{});
        (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
        try game.holds(place.held, theirs);
        try game.holds("shared/plan.txt", own);
        const set = try game.theSet(written_over.reason_over);
        try expectEqualStrings(place.mine, set.files[0].path);
        // Deleting a set would leave it alone as well.
        (try ops.returnToLatest(allocator, throw_away)).deinit();
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("shared", buffer[0..try std.Io.Dir.cwd().readLink(testing.io, try game.path(place.mine), &buffer)]);
        try game.holds("shared/plan.txt", own);
        try game.keepsNothing();
    }
}

test "deleting a set goes through no link to somewhere else" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // making one needs a right
    const list = "{\"zigame_aside\":1,\"id\":\"x\",\"reason\":\"rollback\",\"target\":\"a\",\"from\":\"b\",\"created\":0,\"files\":[]}";
    for ([_][]const u8{ ".zigame/aside", ".zigame/aside/x" }) |link| {
        errdefer std.debug.print("{s}\n", .{link});
        var game = try Game.init(places[0]);
        defer game.deinit();
        const elsewhere = if (std.mem.endsWith(u8, link, "/x")) "elsewhere" else "elsewhere/x";
        try game.write(try std.fmt.allocPrint(game.arena.allocator(), "{s}/manifest.json", .{elsewhere}), list);
        try game.write(try std.fmt.allocPrint(game.arena.allocator(), "{s}/files/a.txt", .{elsewhere}), own);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(try game.path(link)).?);
        try std.Io.Dir.cwd().symLink(testing.io, try game.path("elsewhere"), try game.path(link), .{});
        try expectError(error.IoFailed, game.session.ops().deleteAside(allocator, "x"));
        try game.holds(try std.fmt.allocPrint(game.arena.allocator(), "{s}/files/a.txt", .{elsewhere}), own);
    }
}

test "to another disk a file is copied, and then the first goes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const from = try std.fs.path.join(allocator, &.{ root, "from" });
    defer allocator.free(from);
    const to = try std.fs.path.join(allocator, &.{ root, "to" });
    defer allocator.free(to);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "from", .data = own });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "to", .data = theirs });
    try written_over.moveAcross(stage.Flushes.watch(from), from, to);
    // The copy is on the disk by then.
    try expect(try stage.Flushes.had(to));
    const moved = try tmp.dir.readFileAlloc(testing.io, "to", allocator, .limited(100));
    defer allocator.free(moved);
    try expectEqualStrings(own, moved);
    try expectError(error.FileNotFound, tmp.dir.access(testing.io, "from", .{}));
    if (builtin.os.tag == .windows) return;
    try tmp.dir.symLink(testing.io, "nowhere", "from", .{});
    try written_over.moveAcross(testing.io, from, to);
    var link: [64]u8 = undefined;
    try expectEqualStrings("nowhere", link[0..try tmp.dir.readLink(testing.io, "to", &link)]);
}

test "the files that were kept are named, three of them and how many more" {
    const files = [_][]const u8{ "a.txt", "b.txt", "c.txt", "d.txt", "e.txt" };
    const Said = struct { files: usize, words: []const u8 };
    for ([_]Said{
        .{ .files = 1, .words = "a.txt was in no checkpoint, and the history has another one there" },
        .{ .files = 2, .words = "a.txt and b.txt were in no checkpoint, and the history has others there" },
        .{ .files = 3, .words = "a.txt, b.txt and c.txt were in no checkpoint, and the history has others there" },
        .{ .files = 5, .words = "a.txt, b.txt, c.txt and 2 more were in no checkpoint, and the history has others there" },
    }) |said| {
        const words = try std.fmt.allocPrint(allocator, "{f}", .{written_over.Both{ .over = .{ .id = "x", .files = files[0..said.files] } }});
        defer allocator.free(words);
        try expectEqualStrings(said.words, words);
    }
    const both = try std.fmt.allocPrint(allocator, "{f}", .{written_over.Both{ .over = .{ .id = "x", .files = files[0..1] }, .discarded = .{ .id = "y", .files = files[1..2] } }});
    defer allocator.free(both);
    try expectEqualStrings("a.txt was in no checkpoint, and the history has another one there; what you discarded of b.txt", both);
}

/// A repository of its own in the folder `name`, and the commit it is at.
fn repositoryIn(game: *Game, name: []const u8) ![]const u8 {
    const arena = game.arena.allocator();
    try game.write(try std.mem.concat(arena, u8, &.{ name, "/a.txt" }), "one\n");
    var inside: @import("git.zig").Runner = .{ .io = testing.io, .root = try game.path(name) };
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "-A" }, &.{ "commit", "-q", "-m", "a kit" } }) |args| {
        if (try inside.probe(arena, args) == null) return error.GitFailed;
    }
    return (try inside.probe(arena, &.{ "rev-parse", "HEAD" })).?;
}

test "a repository inside the project stays where it is when the changes in it are discarded" {
    for ([_]bool{ false, true }) |switches| {
        errdefer std.debug.print("a switch: {}\n", .{switches});
        var game = try Game.init(places[0]);
        defer game.deinit();
        _ = try repositoryIn(&game, "kit");
        try game.commit("agent: with a kit");
        try game.git(&.{ "branch", "fork/same" });
        const changed = "one, and an hour of work\n";
        try game.write("kit/a.txt", changed);
        const ops = game.session.ops();
        // Git calls the project changed as long as the repository in it is, so neither ends well.
        if (switches)
            try expectError(error.TreeNotClean, ops.switchTo(allocator, .{ .fork = "same", .choices = throw_away }))
        else
            try expectError(error.GitFailed, ops.rollback(allocator, .{ .id = "HEAD", .choices = throw_away }));
        try expect(game.has("kit/.git/HEAD"));
        try game.holds("kit/a.txt", changed);
        try game.keepsNothing();
    }
}

test "a repository in a folder that .gitignore names stays where the history has one there" {
    var game = try Game.init(.{ .held = "notes.txt", .mine = "notes.txt", .ignore = "/kit\n" });
    defer game.deinit();
    const arena = game.arena.allocator();
    const at = try repositoryIn(&game, "kit");
    try game.git(&.{ "update-index", "--add", "--cacheinfo", try std.fmt.allocPrint(arena, "160000,{s},kit", .{at}) });
    try game.git(&.{ "commit", "-q", "-m", "agent: with a kit" });
    try game.git(&.{ "branch", "fork/kit" });
    try game.git(&.{ "update-index", "--force-remove", "kit" });
    try game.git(&.{ "commit", "-q", "-m", "agent: without the kit" });
    const ops = game.session.ops();
    const plan = try ops.planSwitch(allocator, "kit");
    defer plan.deinit();
    try expectEqual(@as(usize, 0), plan.written_over.len);
    Session.freeUndoResult(allocator, try game.session.undoLastCheckpoint(allocator));
    try game.holds("kit/a.txt", "one\n");
    Session.freeRedoResult(allocator, try game.session.redoLastUndo(allocator));
    (try ops.switchTo(allocator, .{ .fork = "kit", .choices = lose_nothing })).deinit();
    try expect(game.has("kit/.git/HEAD"));
    try game.holds("kit/a.txt", "one\n");
    try game.keepsNothing();
}

test "a repository that the older checkpoint has not stays where it is when the project leaves for that one" {
    var game = try Game.init(.{ .held = "notes.txt", .mine = "notes.txt", .ignore = "" });
    defer game.deinit();
    _ = try repositoryIn(&game, "kit");
    try game.commit("agent: with a kit");
    const ops = game.session.ops();
    (try ops.switchTo(allocator, .{ .fork = "older", .choices = lose_nothing })).deinit();
    try expect(game.has("kit/.git/HEAD"));
    try game.holds("kit/a.txt", "one\n");
    (try ops.switchTo(allocator, .{ .fork = "master", .choices = lose_nothing })).deinit();
    try expect(game.has("kit/.git/HEAD"));
    try game.holds("kit/a.txt", "one\n");
}

test "many files in the way cost no more of git than one" {
    var spent: [2]usize = undefined;
    for ([_]usize{ 1, 120 }, &spent) |count, *spawned| {
        var game = try Game.init(places[0]);
        defer game.deinit();
        const arena = game.arena.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        for (0..count) |index| {
            const name = try std.fmt.allocPrint(arena, "cache/{d}.bin", .{index});
            try game.write(name, own);
            try paths.append(arena, name);
        }
        // One that git has is none of them, however they are asked for.
        try paths.append(arena, "scripts/a.lua");
        var runner: @import("git.zig").Runner = .{ .io = testing.io, .root = game.root };
        const before = git_process.spawnCount();
        const found = (try written_over.inTheWay(arena, &runner, paths.items, &.{"HEAD"})).files;
        spawned.* = git_process.spawnCount() - before;
        try expectEqual(count, found.len);
        for (found) |file| try expect(std.mem.startsWith(u8, file, "cache/"));
    }
    try expectEqual(spent[0], spent[1]);
}

test "the list of a set is written whole or not at all" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // an open file is not replaced there
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    for ([_][]const u8{ "a.txt", "b.txt" }) |name| try game.write(name, own);
    const kept = (try written_over.keep(&opened, arena, &.{ "a.txt", "b.txt" }, written_over.reason_over, head, head)).?;
    // Git is through.
    opened.unfinished.end(&opened, arena);
    const name = try std.fmt.allocPrint(arena, ".zigame/aside/{s}/manifest.json", .{kept.id});
    const before = try game.fileNumber(name);
    const held = try std.Io.Dir.cwd().openFile(testing.io, try game.path(name), .{});
    defer held.close(testing.io);
    try opened.keepOnly(arena, kept.id, &.{"b.txt"});
    // Another file took the place of the first, which is as it was.
    try expect(before != try game.fileNumber(name));
    try expect((try held.stat(testing.io)).size > 0);
}

/// A link in the project, where this computer lets one be made.
fn linkIn(game: *Game, to: []const u8, name: []const u8, is_directory: bool) !void {
    const absolute = try game.path(name);
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(absolute).?);
    std.Io.Dir.cwd().symLink(testing.io, to, absolute, .{ .is_directory = is_directory }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
}

fn isLink(game: *Game, name: []const u8) !bool {
    const stat = std.Io.Dir.cwd().statFile(testing.io, try game.path(name), .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

test "a set writes nothing into .git, and neither reads nor writes through a link" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    try game.tmp.dir.createDirPath(testing.io, "outside");
    try game.tmp.dir.writeFile(testing.io, .{ .sub_path = "outside/key.txt", .data = "somebody's key\n" });
    const outside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(game.root).?, "outside" });
    try linkIn(&game, outside, "way", true);
    const Bad = struct { file: []const u8, planted: bool = true };
    for ([_]Bad{ .{ .file = "led/key.txt", .planted = false }, .{ .file = "way/planted.txt" }, .{ .file = ".git/hooks/post-commit" }, .{ .file = "./.GIT/hooks/post-commit" } }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad.file});
        try std.Io.Dir.cwd().deleteTree(testing.io, try game.path(".zigame/aside"));
        try game.write(".zigame/aside/evil/manifest.json", try std.fmt.allocPrint(
            arena,
            "{{\"id\": \"evil\", \"reason\": \"written over\", \"target\": \"{s}\", \"from\": \"{s}\", \"created\": 1, \"files\": [{{\"path\": \"{s}\", \"size\": 1}}]}}",
            .{ head, head, bad.file },
        ));
        if (bad.planted)
            try game.write(try std.mem.concat(arena, u8, &.{ ".zigame/aside/evil/files/", bad.file }), "planted\n")
        else
            try linkIn(&game, outside, ".zigame/aside/evil/files/led", true);
        try written_over.comeBack(&opened, arena);
        try expect(!game.has(bad.file));
        try expectError(error.IoFailed, opened.restoreAside(allocator, "evil"));
        try expect(!game.has(bad.file));
        try game.tmp.dir.access(testing.io, "outside/key.txt", .{});
        _ = try game.theSet(written_over.reason_over);
    }
}

test "a link that is in the way is kept as the link it is, whatever it leads to" {
    const Lead = struct { to: []const u8, is_directory: bool = false };
    for ([_]Lead{ .{ .to = "shared.txt" }, .{ .to = "same.txt" }, .{ .to = "elsewhere", .is_directory = true }, .{ .to = "nowhere" } }) |lead| for ([_]Place{ places[0], places[4] }) |place| {
        errdefer std.debug.print("{s} over {s}, a link to {s}\n", .{ place.held, place.mine, lead.to });
        var game = try Game.init(place);
        defer game.deinit();
        const arena = game.arena.allocator();
        try game.tmp.dir.writeFile(testing.io, .{ .sub_path = "shared.txt", .data = own });
        // To a file like the one that the history has there: the link is another thing all the same.
        try game.tmp.dir.writeFile(testing.io, .{ .sub_path = "same.txt", .data = theirs });
        try game.tmp.dir.createDirPath(testing.io, "elsewhere");
        try linkIn(&game, try std.fs.path.join(arena, &.{ std.fs.path.dirname(game.root).?, lead.to }), place.mine, lead.is_directory);
        const ops = game.session.ops();
        {
            const result = try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing });
            defer result.deinit();
            const over = result.kept.over orelse return error.NothingKept;
            try expect(try isLink(&game, try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/{s}", .{ over.id, place.mine })));
        }
        try game.holds(place.held, theirs);
        (try ops.returnToLatest(allocator, throw_away)).deinit();
        try expect(try isLink(&game, place.mine));
        try game.keepsNothing();
        const shared = try game.tmp.dir.readFileAlloc(testing.io, "shared.txt", arena, .limited(100));
        try expectEqualStrings(own, shared);
    };
}

test "a history with a file called .zigame takes nobody's sets, chat or key" {
    for ([_]bool{ false, true }) |undoes| {
        errdefer std.debug.print("an undo: {}\n", .{undoes});
        var game = try Game.init(.{ .held = "notes.txt", .mine = "notes.txt", .ignore = "/.zigame\n" });
        defer game.deinit();
        const arena = game.arena.allocator();
        const blob = (try game.ask(&.{ "rev-parse", "HEAD:scripts/a.lua" })).?;
        try game.git(&.{ "update-index", "--add", "--cacheinfo", try std.fmt.allocPrint(arena, "100644,{s},.zigame", .{blob}) });
        try game.git(&.{ "commit", "-q", "-m", "agent: a strange file" });
        try game.git(&.{ "update-index", "--force-remove", ".zigame" });
        try game.git(&.{ "commit", "-q", "-m", "agent: and it is gone" });
        try game.write(".zigame/chat.jsonl", own);
        if (undoes)
            try expectError(error.GitFailed, game.session.undoLastCheckpoint(allocator))
        else
            try expectError(error.IoFailed, game.session.ops().rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing }));
        try game.holds(".zigame/chat.jsonl", own);
    }
}

test "what an old history holds of .zigame is not written over the chat that is there now" {
    for ([_]bool{ false, true }) |undoes| {
        errdefer std.debug.print("an undo: {}\n", .{undoes});
        const chat = ".zigame/chat.jsonl";
        var game = try Game.init(.{ .held = chat, .mine = chat, .ignore = "" });
        defer game.deinit();
        try game.write(chat, own);
        if (undoes)
            Session.freeUndoResult(allocator, try game.session.undoLastCheckpoint(allocator))
        else
            (try game.session.ops().rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
        try game.holds(chat, theirs);
        const set = try game.theSet(written_over.reason_over);
        try game.keeps(written_over.reason_over, set.id, chat, own);
    }
}

test "one file that cannot be put back does not keep the others from it" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    const files = [_][]const u8{ "a.txt", "b.txt" };
    for (files) |name| try game.write(name, own);
    const kept = try written_over.keep(&opened, arena, &files, written_over.reason_over, head, head);
    // Git is through.
    opened.unfinished.end(&opened, arena);
    try game.write("a.txt/of the history.txt", theirs);
    (written_over.Both{ .over = kept }).putBack(&opened, arena);
    try game.holds("b.txt", own);
    // The set is there still, for the one that it has.
    const set = try game.theSet(written_over.reason_over);
    try game.holds(try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/a.txt", .{set.id}), own);
}

test "a folder in the place of a file that goes is not taken for the file" {
    for ([_]bool{ false, true }) |switches| for ([_]api.RollbackChoices{ .{ .deleted = .keep_aside, .dirty = .discard }, throw_away }) |choices| {
        errdefer std.debug.print("a switch: {}, {s}\n", .{ switches, @tagName(choices.deleted.?) });
        var game = try Game.init(places[0]);
        defer game.deinit();
        try game.write("later", theirs);
        try game.commit("agent: one more");
        try std.Io.Dir.cwd().deleteFile(testing.io, try game.path("later"));
        try game.write("later/mine.txt", own);
        const ops = game.session.ops();
        if (switches)
            (try ops.switchTo(allocator, .{ .fork = "older", .choices = choices })).deinit()
        else
            (try ops.rollback(allocator, .{ .id = "HEAD~2", .choices = choices })).deinit();
        const back = if (switches) try ops.switchTo(allocator, .{ .fork = "master", .choices = throw_away }) else null;
        if (back) |result| result.deinit() else (try ops.returnToLatest(allocator, throw_away)).deinit();
        try game.holds("later", theirs);
        var found = false;
        for ((try ops.listAside(game.arena.allocator())).items) |set| for (set.files) |file| {
            if (std.mem.eql(u8, file.path, "later/mine.txt")) found = true;
        };
        try expect(found);
    };
}

test "a commit by hand takes in no set, whatever the project's own .gitignore says" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    try game.write(".gitignore", "/list.txt\n");
    try game.write("list.txt", theirs);
    try game.git(&.{ "add", "-f", "--", "list.txt" });
    try game.commit("agent: with a list");
    try game.git(&.{ "rm", "-q", "--", "list.txt" });
    try game.commit("agent: without it");
    try game.write("list.txt", own);
    // With nothing to save first, zigame itself makes no commit, and so writes no .zigame/.gitignore.
    (try game.session.ops().rollback(allocator, .{ .id = "HEAD~1", .choices = .{} })).deinit();
    try expect(!game.has(".zigame/.gitignore"));
    const set = try game.theSet(written_over.reason_over);
    try game.keeps(written_over.reason_over, set.id, "list.txt", own);
    try game.write("scripts/b.lua", "-- b\n");
    try game.commit("by hand");
    try game.inNoCheckpoint(own);
}

test "a restore that a hook stops writes over no file that cannot go into its set again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the rights of a folder
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    const ops = game.session.ops();
    try game.write("scripts/a.lua", own);
    (try ops.rollback(allocator, .{ .id = "HEAD", .choices = throw_away })).deinit();
    const set = try game.theSet(written_over.reason_discarded);
    try game.write("scripts/a.lua", "-- a newer change\n");
    try game.refuseCommits();
    const folder = try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/scripts", .{set.id});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try game.path(".git/hooks/pre-commit"),
        .data = try std.fmt.allocPrint(arena, "#!/bin/sh\nchmod 500 {s}\nexit 1\n", .{folder}),
        .flags = .{ .permissions = .executable_file },
    });
    try expectError(error.GitFailed, ops.restoreAside(allocator, set.id));
    var dir = try std.Io.Dir.cwd().openDir(testing.io, try game.path(folder), .{ .iterate = true });
    defer dir.close(testing.io);
    try dir.setPermissions(testing.io, .fromMode(0o755));
    // Both are somewhere: one in the project, and the other in a set.
    var found: [2]bool = .{ false, false };
    var looked: std.ArrayList([]const u8) = .empty;
    try looked.append(arena, "scripts/a.lua");
    for ((try ops.listAside(arena)).items) |one| try looked.append(arena, try std.fmt.allocPrint(arena, ".zigame/aside/{s}/files/scripts/a.lua", .{one.id}));
    for (looked.items) |name| {
        const text = std.Io.Dir.cwd().readFileAlloc(testing.io, try game.path(name), arena, .limited(1000)) catch continue;
        if (std.mem.eql(u8, text, own)) found[0] = true;
        if (std.mem.eql(u8, text, "-- a newer change\n")) found[1] = true;
    }
    try expectEqual([2]bool{ true, true }, found);
}

test "a file in a folder that is in the way may have a name that is a path on another system" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const name = "notes/with\\this.txt";
    var game = try Game.init(.{ .held = "notes", .mine = name, .ignore = "/notes\n" });
    defer game.deinit();
    try game.write(name, own);
    const ops = game.session.ops();
    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
    try game.holds("notes", theirs);
    (try ops.returnToLatest(allocator, throw_away)).deinit();
    try game.holds(name, own);
}

test "a name may hold anything a file system takes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_][]const u8{ "two\nlines.txt", " a space first.txt", "a\ttab.txt", "\xff\xfe no letters.txt", "-rf", "*.txt", "back\\slash.txt", "a -> b.txt", "e\u{301}te\u{301}.txt", "a?b[c].txt" }) |name| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(name, .lower)});
        var game = try Game.init(.{ .held = name, .mine = name, .ignore = "" });
        defer game.deinit();
        try game.write(name, own);
        const ops = game.session.ops();
        (try ops.switchTo(allocator, .{ .fork = "older", .choices = lose_nothing })).deinit();
        try game.holds(name, theirs);
        const set = try game.theSet(written_over.reason_over);
        try game.keeps(written_over.reason_over, set.id, name, own);
        (try ops.switchTo(allocator, .{ .fork = "master", .choices = throw_away })).deinit();
        try game.holds(name, own);
        try game.keepsNothing();
    }
}

test "a .env in a folder that is in the way comes back with the folder" {
    var game = try Game.init(.{ .held = "notes", .mine = "notes/.env", .ignore = "" });
    defer game.deinit();
    try game.write("notes/.env", own);
    const ops = game.session.ops();
    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
    try game.holds("notes", theirs);
    (try ops.returnToLatest(allocator, throw_away)).deinit();
    try game.holds("notes/.env", own);
    try game.inNoCheckpoint(own);
}

test "a file in the way that nobody may read is back as it was" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var game = try Game.init(places[0]);
    defer game.deinit();
    try game.write("notes.txt", own);
    const file = try std.Io.Dir.cwd().openFile(testing.io, try game.path("notes.txt"), .{});
    defer file.close(testing.io);
    try file.setPermissions(testing.io, .fromMode(0));
    const ops = game.session.ops();
    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
    try game.holds("notes.txt", theirs);
    (try ops.returnToLatest(allocator, throw_away)).deinit();
    try file.setPermissions(testing.io, .fromMode(0o644));
    try game.holds("notes.txt", own);
    try game.keepsNothing();
}

test "two rollbacks in a row, each over another file of the same name, and each is where it was after the return" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const ops = game.session.ops();
    try game.write("notes.txt", "of the last\n");
    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
    // To where there were no notes yet, and somebody makes some.
    (try ops.rollback(allocator, .{ .id = "HEAD~3", .choices = throw_away })).deinit();
    try expect(!game.has("notes.txt"));
    try game.write("notes.txt", "of the first\n");
    (try ops.rollback(allocator, .{ .id = "HEAD~3", .choices = lose_nothing })).deinit();
    try game.holds("notes.txt", theirs);
    (try ops.returnToLatest(allocator, throw_away)).deinit();
    try game.holds("notes.txt", "of the last\n");
    const left = try game.theSet(written_over.reason_over);
    try game.keeps(written_over.reason_over, left.id, "notes.txt", "of the first\n");
}

test "a file that is like the history's but for its end is another one" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    const long = try arena.alloc(u8, 40_000);
    @memset(long, 'a');
    try game.git(&.{ "switch", "-q", "fork/older" });
    try game.write("notes.txt", long);
    try game.git(&.{ "commit", "-q", "-a", "-m", "agent: long notes" });
    try game.git(&.{ "switch", "-q", "master" });
    const other = try std.mem.concat(arena, u8, &.{ long[0 .. long.len - 1], "b" });
    try game.write("notes.txt", other);
    (try game.session.ops().switchTo(allocator, .{ .fork = "older", .choices = lose_nothing })).deinit();
    try game.holds("notes.txt", long);
    const set = try game.theSet(written_over.reason_over);
    try game.keeps(written_over.reason_over, set.id, "notes.txt", other);
}

test "a file that has no place to go back to stays kept" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    try game.write("a/b.txt", own);
    const kept = (try written_over.keep(&opened, arena, &.{"a/b.txt"}, written_over.reason_over, head, head)).?;
    // Git is through.
    opened.unfinished.end(&opened, arena);
    try std.Io.Dir.cwd().deleteTree(testing.io, try game.path("a"));
    try game.write("a", "a file by now\n");
    try written_over.comeBack(&opened, arena);
    try game.holds("a", "a file by now\n");
    try game.keeps(written_over.reason_over, kept.id, "a/b.txt", own);
}

test "a rollback that saves first brings back what .gitignore names all the same" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const ops = game.session.ops();
    try game.write("notes.txt", own);
    try game.write("scripts/a.lua", "-- 2, and an hour of work\n");
    (try ops.rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing })).deinit();
    try game.holds("notes.txt", theirs);
    (try ops.returnToLatest(allocator, throw_away)).deinit();
    try game.holds("notes.txt", own);
    try game.keepsNothing();
    try game.inNoCheckpoint(own);
}

test "a set names only what is not there any more as it was" {
    var game = try Game.init(.{ .held = "notes.txt", .mine = "notes.txt", .ignore = "/notes.txt\n/list.txt\n" });
    defer game.deinit();
    try game.write("list.txt", theirs);
    try game.git(&.{ "add", "-f", "--", "list.txt" });
    try game.write("notes.txt", theirs);
    try game.git(&.{ "add", "-f", "--", "notes.txt" });
    try game.commit("agent: with both");
    try game.git(&.{ "rm", "-q", "--", "list.txt", "notes.txt" });
    try game.commit("agent: with neither");
    try game.write("list.txt", theirs);
    try game.write("notes.txt", own);
    const result = try game.session.ops().rollback(allocator, .{ .id = "HEAD~1", .choices = lose_nothing });
    defer result.deinit();
    const over = result.kept.over orelse return error.NothingKept;
    try expectEqual(@as(usize, 1), over.files.len);
    try game.keeps(written_over.reason_over, over.id, "notes.txt", own);
    try expect(!game.has(try std.fmt.allocPrint(game.arena.allocator(), ".zigame/aside/{s}/files/list.txt", .{over.id})));
}

test "of a set that comes back in part, what is back is theirs again, and only the rest stays kept" {
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    try game.write("a.txt", own);
    try game.write("b.txt", own);
    const kept = (try written_over.keep(&opened, arena, &.{ "a.txt", "b.txt" }, written_over.reason_over, head, head)).?;
    // Git is through.
    opened.unfinished.end(&opened, arena);
    try game.write("b.txt", "another one\n");
    try written_over.comeBack(&opened, arena);
    try game.holds("a.txt", own);
    try game.keeps(written_over.reason_over, kept.id, "b.txt", own);
    // They are done with it, and it does not rise from the dead.
    try std.Io.Dir.cwd().deleteFile(testing.io, try game.path("a.txt"));
    try written_over.comeBack(&opened, arena);
    try expect(!game.has("a.txt"));
}

test "a file that cannot be copied to another disk stays where it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "from", .data = own });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "full", .data = theirs });
    const from = try std.fs.path.join(arena, &.{ root, "from" });
    // A file is where its folder would have to be: nothing can be written there.
    if (written_over.moveAcross(testing.io, from, try std.fs.path.join(arena, &.{ root, "full", "to" }))) |_| return error.NothingFailed else |_| {}
    try expectEqualStrings(own, try tmp.dir.readFileAlloc(testing.io, "from", arena, .limited(1000)));
}

test "a change that git was told not to look at is kept aside where git writes over it, and named before" {
    const Way = enum { rollback, discard, restore, merge };
    for ([_][]const u8{ "--assume-unchanged", "--skip-worktree" }) |mark| for ([_]bool{ true, false }) |differs| for (std.enums.values(Way)) |way| {
        errdefer std.debug.print("{s}, another one there: {}, {t}\n", .{ mark, differs, way });
        var game = try Game.init(places[0]);
        defer game.deinit();
        const arena = game.arena.allocator();
        const ops = game.session.ops();
        const name = if (differs) "scripts/a.lua" else "scripts/b.lua";
        try game.write("scripts/b.lua", "-- 0\n");
        try game.commit("agent: b");
        if (way == .merge) {
            try game.git(&.{ "switch", "-q", "-c", "lane/notes" });
            try game.write(name, "-- of the lane\n");
            try game.commit("agent: of the lane");
            try game.git(&.{ "switch", "-q", "master" });
        }
        const discarded = if (way == .restore) discarded: {
            try game.write(name, "-- thrown away\n");
            (try ops.rollback(allocator, .{ .id = "HEAD", .choices = throw_away })).deinit();
            break :discarded (try game.theSet(written_over.reason_discarded)).id;
        } else "";
        try game.git(&.{ "update-index", mark, "--", name });
        try game.write(name, own);
        // Git leaves one that it skips where no other one comes.
        const is_left = way != .restore and way != .merge and !differs and std.mem.eql(u8, mark, "--skip-worktree");
        switch (way) {
            .rollback => {
                const plan = try ops.planRollback(allocator, if (differs) "HEAD~2" else "HEAD");
                defer plan.deinit();
                try expectEqual(@as(usize, if (is_left) 0 else 1), plan.written_over.len);
                (try ops.rollback(allocator, .{ .id = plan.target, .choices = throw_away })).deinit();
            },
            .discard => {
                try game.write("project.json", "{\"name\": \"Game\"}\n");
                (try ops.rollback(allocator, .{ .id = if (differs) "HEAD~2" else "HEAD", .choices = throw_away })).deinit();
            },
            .restore => if (std.mem.eql(u8, mark, "--skip-worktree")) {
                // Git takes no such file into a checkpoint: all is as it was.
                try expectError(error.GitFailed, ops.restoreAside(allocator, discarded));
                try game.holds(name, own);
                try game.keeps(written_over.reason_discarded, discarded, name, "-- thrown away\n");
                try expectEqual(@as(usize, 0), (try game.sets(written_over.reason_over)).len);
                continue;
            } else (try ops.restoreAside(allocator, discarded)).deinit(),
            .merge => {
                const plan = try merge.plan(arena, testing.io, game.root, .{ .lane = "notes", .branch = "lane/notes" });
                _ = try merge.apply(arena, testing.io, game.root, &plan);
            },
        }
        if (is_left) {
            try game.holds(name, own);
            try expectEqual(@as(usize, 0), (try game.sets(written_over.reason_over)).len);
            continue;
        }
        const set = try game.theSet(written_over.reason_over);
        try game.keeps(written_over.reason_over, set.id, name, own);
        (try ops.restoreAside(allocator, set.id)).deinit();
        try game.holds(name, own);
        try game.inNoCheckpoint(own);
    };
}

/// Whether files can be put into the folder `name`, and taken out of it.
fn setWritable(game: *Game, name: []const u8, writable: bool) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, try game.path(name), .{ .iterate = true });
    defer dir.close(testing.io);
    try dir.setPermissions(testing.io, .fromMode(if (writable) 0o755 else 0o500));
}

test "of a set that cannot be made whole each file is where it was" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the rights of a folder
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    const files = [_][]const u8{ "a.txt", "held/b.txt" };
    for (files) |name| try game.write(name, own);
    try setWritable(&game, "held", false);
    const kept = written_over.keep(&opened, arena, &files, written_over.reason_over, head, head);
    // Git is through.
    opened.unfinished.end(&opened, arena);
    try setWritable(&game, "held", true);
    try expectError(error.IoFailed, kept);
    for (files) |name| try game.holds(name, own);
    try game.keepsNothing();
}

test "the list of a set is there before the first file leaves" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // where a rename is a change of the file's own
    var game = try Game.init(places[0]);
    defer game.deinit();
    const arena = game.arena.allocator();
    var opened = try history.History.open(allocator, testing.io, game.root);
    defer opened.deinit();
    const head = (try game.ask(&.{ "rev-parse", "HEAD" })).?;
    // So many that the first and the last do not leave in one tick of the clock.
    var files: std.ArrayList([]const u8) = .empty;
    for (0..1500) |index| {
        try files.append(arena, try std.fmt.allocPrint(arena, "cache/{d}.bin", .{index}));
        try game.write(files.items[index], own);
    }
    const kept = (try written_over.keep(&opened, arena, files.items, written_over.reason_over, head, head)).?;
    // Git is through.
    opened.unfinished.end(&opened, arena);
    var changed: [3]i96 = undefined;
    for ([_][]const u8{ "manifest.json", "files/cache/0.bin", "files/cache/1499.bin" }, &changed) |name, *at| {
        const path = try game.path(try std.fmt.allocPrint(arena, ".zigame/aside/{s}/{s}", .{ kept.id, name }));
        at.* = (try std.Io.Dir.cwd().statFile(testing.io, path, .{})).ctime.nanoseconds;
    }
    try expect(changed[1] < changed[2]);
    try expect(changed[0] <= changed[1]);
}
