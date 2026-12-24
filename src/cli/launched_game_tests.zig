//! Whose program plays on the start that swaps an update in (`launched_game.playUpdate`).
//! No program is started here; the swap itself is tested in `package/update_tests.zig`.
const std = @import("std");
const launched_game = @import("launched_game.zig");
const package = @import("../package/package.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

/// Stands in for the start of a program, and notes what it was asked for.
const Recorder = struct {
    answer: anyerror!u8,
    asked: std.ArrayList(u8) = .empty,

    pub fn start(self: *Recorder, argv: []const []const u8) anyerror!u8 {
        for (argv) |word| try self.asked.print(allocator, "{s}|", .{word});
        return self.answer;
    }
};

test "after a swap the new version's own program plays, with the same arguments" {
    const swapped: package.update.Swap = .{ .swapped = true, .settled = true };
    const Case = struct { swap: package.update.Swap, answer: anyerror!u8, asked: []const u8, code: ?u8 };
    for ([_]Case{
        .{ .swap = swapped, .answer = 7, .asked = "/games/My Game|--headless|--seconds|2|", .code = 7 },
        .{ .swap = .{}, .answer = 7, .asked = "", .code = null },
        // It would find the version still staged, swap it in and start itself, for ever.
        .{ .swap = .{ .swapped = true }, .answer = 7, .asked = "", .code = null },
        // It does not start: this process plays.
        .{ .swap = swapped, .answer = error.AccessDenied, .asked = "/games/My Game|--headless|--seconds|2|", .code = null },
    }, 0..) |case, index| {
        errdefer std.debug.print("in case {d}\n", .{index});
        var recorder: Recorder = .{ .answer = case.answer };
        defer recorder.asked.deinit(allocator);
        const given = [_][]const u8{ "My Game", "--headless", "--seconds", "2" };
        const code = launched_game.playSwapped(allocator, case.swap, "/games/My Game", &given, &recorder);
        try std.testing.expectEqual(case.code, code);
        try std.testing.expectEqualStrings(case.asked, recorder.asked.items);
    }
}

test "a version that something beside the game keeps out is told to the player, with what to do" {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var shown: package.launcher.Recorder = .{};
    const teller: package.launcher.Teller = .{ .out = &output.writer, .note = shown.notice(), .interactive = true };
    var swap: package.update.Swap = .{ .in_the_way = "game", .version_len = 5 };
    @memcpy(swap.version_buffer[0..5], "1.3.0");
    launched_game.tellKeptOut(teller, "Moon Run", "/downloads/Moon Run.exe", swap);
    try std.testing.expectEqual(@as(usize, 1), shown.count);
    try std.testing.expectEqualStrings("Moon Run", shown.title());
    for ([_][]const u8{ "1.3.0", "\"game\" in /downloads", "Move Moon Run.exe into a folder of its own" }) |words| {
        try std.testing.expect(std.mem.indexOf(u8, shown.message(), words) != null);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), words) != null);
    }
    // Nothing is in the way of any other start.
    launched_game.tellKeptOut(teller, "Moon Run", "/downloads/Moon Run.exe", .{ .swapped = true, .settled = true });
    try std.testing.expectEqual(@as(usize, 1), shown.count);
}

test "after an update whose program does not start, the player's next double click starts the old one" {
    const old = "the program that is installed";
    const new = "one that this machine cannot start";
    for ([_]anyerror!u8{ 0, error.InvalidExe }) |answer| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
        try tmp.dir.writeFile(io, .{ .sub_path = "My Game", .data = old });
        try tmp.dir.createDirPath(io, ".update/1.2.0");
        try tmp.dir.writeFile(io, .{ .sub_path = ".update/1.2.0/artefact", .data = new });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(new, &digest, .{});
        const marker = try std.fmt.allocPrint(allocator,
            \\{{"zigame_update_pending":1,"version":"1.2.0","kind":"single-file","path":".update/1.2.0/artefact","sha256":"{x}","size":{d}}}
        , .{ digest, new.len });
        defer allocator.free(marker);
        try tmp.dir.writeFile(io, .{ .sub_path = ".update/pending.json", .data = marker });

        const program = try std.fs.path.join(allocator, &.{ dir, "My Game" });
        defer allocator.free(program);
        const swap = package.update.applyPendingIn(allocator, io, dir, "My Game");
        try std.testing.expect(swap.swapped);
        var recorder: Recorder = .{ .answer = answer };
        defer recorder.asked.deinit(allocator);
        const code = launched_game.playUpdate(allocator, io, swap, program, &.{"My Game"}, &recorder);
        try std.testing.expectEqual(@as(?u8, answer catch null), code);

        const there = try tmp.dir.readFileAlloc(io, "My Game", allocator, .limited(1 << 10));
        defer allocator.free(there);
        try std.testing.expectEqualStrings(if (code == null) old else new, there);
    }
}

// ─── The whole start ─────────────────────────────────────────────────────────

const old_program = "MZ the engine it was made with";

/// A game that is installed, as one file or as a folder, with whatever waits for it.
const Installed = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    /// The folder the game lies in.
    dir: []const u8 = "",
    program: []const u8 = "",
    one_file: bool,

    const name = "Star Game";

    fn init(self: *Installed, one_file: bool) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .arena_state = .init(allocator), .one_file = one_file };
        errdefer self.deinit();
        const arena = self.arena_state.allocator();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = try arena.dupe(u8, buffer[0..try self.tmp.dir.realPath(io, &buffer)]);
        self.dir = try std.fs.path.join(arena, &.{ base, "games" });
        self.program = try std.fs.path.join(arena, &.{ self.dir, name });
        const folder = if (one_file) "made" else "games";
        try self.writeFolder(folder, old_program, "1.0.0");
        if (!one_file) return;
        try self.tmp.dir.createDirPath(io, "games");
        const made = try std.fs.path.join(arena, &.{ base, folder });
        _ = try package.single_file.pack(.{
            .allocator = allocator,
            .io = io,
            .host = try std.fs.path.join(arena, &.{ made, name }),
            .bundle_root = made,
            .launch_file = package.launch.file_name,
            .game_dir = "game",
            .out_path = self.program,
        });
    }

    fn deinit(self: *Installed) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    /// The game as a folder: its launcher, its launch file and `game/`.
    fn writeFolder(self: *Installed, folder: []const u8, launcher: []const u8, version: []const u8) !void {
        const arena = self.arena_state.allocator();
        try self.write(&.{ folder, name }, launcher);
        try self.write(&.{ folder, "game", "project.json" }, "{\"name\":\"star\"}");
        try self.write(&.{ folder, package.launch.file_name }, try package.launch.render(arena, .{
            .title = name,
            .version = version,
            .update = .{ .url = "https://example.test/latest.json", .public_key = "a key" },
        }));
    }

    fn write(self: *Installed, parts: []const []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(self.arena_state.allocator(), parts);
        try self.tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Installed, path: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(io, path, self.arena_state.allocator(), .limited(1 << 22));
    }

    /// Version 1.2.0 waits for it, with `launcher` as its program.
    fn stage(self: *Installed, kind: package.update.Kind, launcher: []const u8) !void {
        const arena = self.arena_state.allocator();
        const place = try std.mem.concat(arena, u8, &.{ package.update.dir_name, "/", if (self.one_file) name else "" });
        const version = try std.fs.path.join(arena, &.{ "games", place, "1.2.0" });
        const artefact = switch (kind) {
            .single_file => single: {
                try self.write(&.{ version, kind.stagedName() }, launcher);
                break :single kind.stagedName();
            },
            .bundle => folder: {
                try self.writeFolder(try std.fs.path.join(arena, &.{ version, "bundle" }), launcher, "1.2.0");
                break :folder "bundle";
            },
        };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(launcher, &digest, .{});
        try self.write(&.{ "games", place, package.update.pending_name }, try std.fmt.allocPrint(arena,
            \\{{"zigame_update_pending":1,"version":"1.2.0","kind":"{s}","path":"{s}/1.2.0/{s}","sha256":"{x}","size":{d}}}
        , .{ kind.text(), place, artefact, digest, launcher.len }));
    }

    /// One start of it, as a double click makes one.
    fn play(self: *Installed, on: std.Io, machine: *Machine) !?u8 {
        const games = try std.fs.path.join(self.arena_state.allocator(), &.{ std.fs.path.dirname(self.dir).?, "unpacked" });
        return launched_game.launch(.{
            .allocator = allocator,
            .io = on,
            .given = &.{name},
            .teller = .{ .out = &machine.output.writer, .notice = machine.shown.notice(), .note = machine.shown.notice(), .interactive = true },
            .exe_path = self.program,
            .games = games,
        }, machine);
    }
};

/// The player's machine: which program it was asked to start, and what it played.
const Machine = struct {
    /// What the start of the new version's program comes to.
    answer: anyerror!u8 = error.InvalidExe,
    started: usize = 0,
    played: usize = 0,
    /// Where it looked for the next version of what plays, and from which.
    asked: std.Io.Writer.Allocating,
    output: std.Io.Writer.Allocating,
    shown: package.launcher.Recorder = .{},

    fn init() Machine {
        return .{ .asked = .init(allocator), .output = .init(allocator) };
    }

    fn deinit(self: *Machine) void {
        self.asked.deinit();
        self.output.deinit();
    }

    pub fn start(self: *Machine, _: []const []const u8) anyerror!u8 {
        self.started += 1;
        return self.answer;
    }

    pub fn becomeTheGame(_: *Machine) void {}

    pub fn check(self: *Machine, home: package.update.Home, config: *const package.launch.Config) void {
        self.asked.writer.print("{s}|{s}|{s}", .{ std.fs.path.basename(home.exe_dir), home.one_file, config.version }) catch @panic("no memory");
    }

    pub fn play(self: *Machine, _: *const package.launch.Found) anyerror!void {
        self.played += 1;
    }
};

test "a game that starts looks for its next version: one file in a place of its own, a folder in the folder's" {
    for ([_]bool{ true, false }) |one_file| {
        errdefer std.debug.print("one file: {}\n", .{one_file});
        var game: Installed = undefined;
        try game.init(one_file);
        defer game.deinit();
        var machine: Machine = .init();
        defer machine.deinit();
        try std.testing.expectEqual(@as(?u8, 0), try game.play(io, &machine));
        try std.testing.expectEqual(@as(usize, 1), machine.played);
        try std.testing.expectEqual(@as(usize, 0), machine.started);
        try std.testing.expectEqualStrings(if (one_file) "games|" ++ Installed.name ++ "|1.0.0" else "games||1.0.0", machine.asked.written());
        try std.testing.expectEqual(@as(usize, 0), machine.shown.count);
    }
}

test "a start with a version waiting plays that one, or the one before when its program does not start" {
    for ([_]anyerror!u8{ 7, error.InvalidExe }) |answer| {
        var game: Installed = undefined;
        try game.init(true);
        defer game.deinit();
        const before = try game.read("games/" ++ Installed.name);
        try game.stage(.single_file, "MZ the next version");
        var machine: Machine = .init();
        defer machine.deinit();
        machine.answer = answer;
        const code = try game.play(io, &machine);
        try std.testing.expectEqual(@as(usize, 1), machine.started);
        const there = try game.read("games/" ++ Installed.name);
        if (answer) |its_code| {
            // It played all the while in that program.
            try std.testing.expectEqual(@as(?u8, its_code), code);
            try std.testing.expectEqual(@as(usize, 0), machine.played);
            try std.testing.expectEqualStrings("MZ the next version", there);
        } else |_| {
            try std.testing.expectEqual(@as(?u8, 0), code);
            try std.testing.expectEqual(@as(usize, 1), machine.played);
            try std.testing.expectEqualStrings(before, there);
        }
    }
}

/// A disk that keeps the marker of a version that is in place.
const Keeping = struct {
    var vtable: std.Io.VTable = undefined;

    fn set() std.Io {
        vtable = io.vtable.*;
        vtable.dirDeleteFile = deleteFile;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn deleteFile(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
        if (std.mem.endsWith(u8, path, package.update.pending_name)) return error.AccessDenied;
        return io.vtable.dirDeleteFile(ctx, dir, path);
    }
};

test "a start that put a program in place which carries no game says so, and does not open the editor" {
    var game: Installed = undefined;
    try game.init(true);
    defer game.deinit();
    try game.stage(.single_file, "MZ no game in it");
    var machine: Machine = .init();
    defer machine.deinit();
    try std.testing.expectEqual(@as(?u8, 1), try game.play(Keeping.set(), &machine));
    try std.testing.expectEqual(@as(usize, 0), machine.played);
    try std.testing.expectEqual(@as(usize, 1), machine.shown.count);
}

test "a start whose next version something beside the game keeps out plays, and says so once" {
    var game: Installed = undefined;
    try game.init(true);
    defer game.deinit();
    try game.stage(.bundle, "MZ the next version");
    try game.write(&.{ "games", "game", "notes.txt" }, "the player's");
    var machine: Machine = .init();
    defer machine.deinit();
    for (1..3) |starts| {
        try std.testing.expectEqual(@as(?u8, 0), try game.play(io, &machine));
        try std.testing.expectEqual(starts, machine.played);
        try std.testing.expectEqual(@as(usize, 1), machine.shown.count);
    }
    try std.testing.expect(std.mem.indexOf(u8, machine.shown.message(), "Version 1.2.0") != null);
    try std.testing.expectEqualStrings("the player's", try game.read("games/game/notes.txt"));
}
