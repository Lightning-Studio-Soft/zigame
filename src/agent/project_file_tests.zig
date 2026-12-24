//! `project_file`: a file is judged by where its path leads.
const std = @import("std");
const project_file = @import("project_file.zig");

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

/// One of the game's own files.
const own: project_file.Place = .{ .inside = true, .starts = false };
/// One in the project that something runs programs from.
const starter: project_file.Place = .{ .inside = true, .starts = true };

/// A folder of its own with a project in it.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The folder the project lies in.
    around: []const u8,
    project: []const u8,

    /// The project's folder is `name`, one below `around` or deeper.
    fn make(self: *Fixture, name: []const u8) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        try self.tmp.dir.createDirPath(io, name);
        self.around = try self.tmp.dir.realPathFileAlloc(io, ".", self.arena.allocator());
        self.project = try std.fs.path.join(self.arena.allocator(), &.{ self.around, name });
    }

    fn end(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The parts as one text.
    fn text(self: *Fixture, parts: []const []const u8) ![]const u8 {
        return std.mem.concat(self.arena.allocator(), u8, parts);
    }

    fn placeOf(self: *const Fixture, path: []const u8) project_file.Place {
        return project_file.placeOf(io, testing.allocator, self.project, path);
    }

    /// `path`, one below the project, said whole.
    fn expectPlace(self: *Fixture, wanted: project_file.Place, path: []const u8) !void {
        errdefer std.debug.print("judged wrongly: {s}\n", .{path});
        try expectEqual(wanted, self.placeOf(try self.text(&.{ self.project, "/", path })));
    }

    /// Windows needs Developer Mode or an elevated process for a link; with
    /// neither the test is skipped.
    fn link(self: *Fixture, target: []const u8, path: []const u8, is_directory: bool) !void {
        self.tmp.dir.symLink(io, target, path, .{ .is_directory = is_directory }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
            else => return err,
        };
    }
};

/// A file system that has every file, and counts what it is asked about
/// besides the project's folder.
const Watched = struct {
    looks: usize = 0,

    const project = "/work/project";
    const vtable: std.Io.VTable = table: {
        var table = std.Io.failing.vtable.*;
        table.dirRealPathFile = realPathFile;
        break :table table;
    };

    fn realPathFile(context: ?*anyopaque, _: std.Io.Dir, path: []const u8, buffer: []u8) std.Io.Dir.RealPathFileError!usize {
        const self: *Watched = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, path, project)) self.looks += 1;
        if (path.len > buffer.len) return error.NameTooLong;
        @memcpy(buffer[0..path.len], path);
        return path.len;
    }

    fn placeOf(self: *Watched, path: []const u8) project_file.Place {
        return project_file.placeOf(.{ .userdata = self, .vtable = &vtable }, testing.allocator, project, path);
    }
};

test "a file of the game's is its own, there already or not" {
    var fixture: Fixture = undefined;
    try fixture.make("game");
    defer fixture.end();
    try fixture.tmp.dir.createDirPath(io, "game/scripts");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "game/scripts/player.lua", .data = "" });
    for ([_][]const u8{
        "scripts/player.lua",
        "scripts/./player.lua",
        "levels/two/new.lua",
        "docs/about.agents.md",
        "agents/plan.lua",
        "scripts/enemy_agents/plan.lua",
        ".agentsmith/plan.lua",
        "cartes/île.json",
    }) |path| try fixture.expectPlace(own, path);
    try expectEqual(own, fixture.placeOf(fixture.project));
}

test "a path that leaves something open, or leads out, is not into the project" {
    var fixture: Fixture = undefined;
    try fixture.make("game");
    defer fixture.end();
    const project = fixture.project;
    for ([_][]const u8{
        "/work/outside.txt",
        fixture.around,
        try fixture.text(&.{ project, "-other/a.lua" }),
        try fixture.text(&.{ project, "/../a.lua" }),
        try fixture.text(&.{ project, "/.. /a.lua" }),
        try fixture.text(&.{ project, "/scripts/../../a.lua" }),
        // An address, of a file anywhere and of one in the project.
        "file:///work/outside.txt",
        try fixture.text(&.{ "file://", project, "/a.lua" }),
        // Half a path.
        "",
        "scripts/player.lua",
        "~/a.lua",
        "$HOME/a.lua",
    }) |path| {
        errdefer std.debug.print("taken for a file of the project's: {s}\n", .{path});
        try expect(!fixture.placeOf(path).inside);
    }
}

test "nothing is looked up for a path that does not name the project, or is too long" {
    var system: Watched = .{};
    try expectEqual(own, system.placeOf("/work/project/scripts/player.lua"));
    try expectEqual(@as(usize, 1), system.looks);
    const too_long: [40_000]u8 = @splat('a');
    for ([_][]const u8{
        // Windows connects to that server, with the person's account.
        "\\\\server\\share\\a.lua",
        "//server/share/a.lua",
        "\\\\.\\pipe\\a",
        "/net/server/a.lua",
        "/work/a.lua",
        "/work/project/../../net/server/a.lua",
        // More than fits where the pinned std copies it on Windows.
        "/work/project/" ++ too_long,
    }) |path| {
        errdefer std.debug.print("looked up: {s}\n", .{path[0..@min(path.len, 60)]});
        try expect(!system.placeOf(path).inside);
        try expectEqual(@as(usize, 1), system.looks);
    }
}

test "what an agent CLI or Git runs things from is known by every name a system finds it under" {
    var fixture: Fixture = undefined;
    try fixture.make("game");
    defer fixture.end();
    for ([_][]const u8{
        ".agents/hooks.json",
        "_agent/hooks.json",
        "tools/.agents/hooks.json",
        ".gemini/settings.json",
        ".Claude/settings.json",
        ".codex/config.toml",
        ".git/hooks/pre-commit",
        ".mcp.json",
        // Windows.
        ".agents./hooks.json",
        ".agents /hooks.json",
        ".agents. ./hooks.json",
        ".git::$INDEX_ALLOCATION/config",
        ".mcp.json.",
        ".mcp.json::$DATA",
        // A Mac.
        ".agent\u{17f}/hooks.json",
        ".mcp.j\u{17f}on",
        ".g\u{200c}it/config",
    }) |path| try fixture.expectPlace(starter, path);
}

test "a link is what it leads to" {
    var fixture: Fixture = undefined;
    try fixture.make("game");
    defer fixture.end();
    try fixture.tmp.dir.createDirPath(io, "game/.agents");
    try fixture.tmp.dir.createDirPath(io, "game/shared");
    try fixture.link(".agents", "game/short", true);
    try fixture.link("shared", "game/_agents", true);
    try fixture.link("shared", "game/way-in", true);
    try fixture.link("..", "game/way-out", true);
    try fixture.link("no-such-file", "game/nowhere", false);
    try fixture.expectPlace(starter, "short/hooks.json");
    try fixture.expectPlace(starter, "_agents/hooks.json");
    try fixture.expectPlace(own, "way-in/a.lua");
    try fixture.expectPlace(.{ .inside = false, .starts = false }, "way-out/a.lua");
    try fixture.expectPlace(.{ .inside = false, .starts = false }, "nowhere");
    // The project itself may be opened by a link, and the agent say where it lies.
    try fixture.link("game", "shortcut", true);
    const project = try fixture.text(&.{ fixture.around, "/shortcut" });
    const path = try fixture.text(&.{ fixture.project, "/.claude/worktrees/night/a.lua" });
    try expectEqual(own, project_file.placeOf(io, testing.allocator, project, path));
}

test "a lane is a copy of the project, and its files count like the project's" {
    var fixture: Fixture = undefined;
    try fixture.make("game");
    defer fixture.end();
    try fixture.expectPlace(own, ".claude/worktrees/night/scripts/player.lua");
    for ([_][]const u8{
        ".claude/worktrees/night/.agents/hooks.json",
        ".claude/worktrees/night/.claude/settings.json",
        ".claude/worktrees/night",
        ".claude/settings.json",
        "tools/.claude/worktrees/night/a.lua",
    }) |path| try fixture.expectPlace(starter, path);
    for ([_][]const u8{
        ".claude/worktrees/../settings.json",
        ".claude/worktrees/night/../../settings.json",
        ".claude/worktrees/night/.. /.. /settings.json",
    }) |path| try fixture.expectPlace(.{ .inside = false, .starts = true }, path);
}

test "the folders above a project are none of its own, whatever they are called" {
    var fixture: Fixture = undefined;
    try fixture.make(".claude/worktrees/game");
    defer fixture.end();
    try fixture.expectPlace(own, "scripts/player.lua");
    try fixture.expectPlace(starter, ".agents/hooks.json");
}

test "with no memory left, or no project, a file is nobody's own" {
    const unknown: project_file.Place = .{ .inside = false, .starts = true };
    try expectEqual(unknown, project_file.placeOf(io, testing.failing_allocator, "/work/project", "/work/project/a.lua"));
    try expect(!project_file.placeOf(io, testing.allocator, "", "/work/project/a.lua").inside);
}

test "a folder lies in another whatever name either goes by" {
    var fixture: Fixture = undefined;
    try fixture.make("game");
    defer fixture.end();
    const arena = fixture.arena.allocator();
    const around = fixture.around;
    const game = fixture.project;
    try fixture.tmp.dir.createDirPath(io, "game-two");
    try expect(try project_file.isIn(io, arena, around, game));
    try expect(try project_file.isIn(io, arena, game, game));
    try expect(!try project_file.isIn(io, arena, game, around));
    try expect(!try project_file.isIn(io, arena, game, try fixture.text(&.{ game, "-two" })));
    try expect(!try project_file.isIn(io, arena, try fixture.text(&.{ around, "/gone" }), game));
    try testing.expectError(error.OutOfMemory, project_file.isIn(io, testing.failing_allocator, around, game));
    try fixture.link(".", "again", true);
    const again = try fixture.text(&.{ around, "/again" });
    try expect(try project_file.isIn(io, arena, again, game));
    try expect(try project_file.isIn(io, arena, around, try fixture.text(&.{ again, "/again/game" })));
}
