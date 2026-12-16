//! A packaged game's start (`launcher.zig`): what plays, what is the plain
//! engine, and what a player is TOLD when the game cannot start — a line on
//! stdout and, unless the run is headless, one message box titled with the
//! game's name. The box is always a `Recorder` here: a test never shows a
//! real one. Core tier, no GPU: part of `zig build test`.
const std = @import("std");
const launcher = @import("launcher.zig");
const bundle = @import("bundle.zig");
const single_file = @import("single_file.zig");
const launch = @import("launch.zig");
const project_mod = @import("../project/project.zig");
const support = @import("signing_test_support.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── Refusals a player sees ──────────────────────────────────────────────────

test "a damaged single file started as a launcher shows one box with the damage's words" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.singleFile();
    defer allocator.free(single);
    try damagePayload(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = single,
        .games = games,
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = true },
    });
    defer if (started == .play) started.play.deinit(allocator);

    try expect(started == .refused);
    try expectEqual(@as(usize, 1), recorder.count);
    try expectEqualStrings("My Game", recorder.title());
    try expectEqualStrings(single_file.Damage.digest_mismatch.describe(), recorder.message());
    // The same words on stdout, for a terminal or a pipe.
    const line = try std.fmt.allocPrint(allocator, "My Game: {s}\n", .{single_file.Damage.digest_mismatch.describe()});
    defer allocator.free(line);
    try expectEqualStrings(line, output.written());
    // Nothing was unpacked from the damaged file.
    try expect(!Sandbox.has(games, &.{}));
}

test "a single file cut short says so in the box, under its own name" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.singleFile();
    defer allocator.free(single);
    // A download cut short half way, renamed by the player.
    const renamed = try sandbox.sub("Moon Run (1).exe");
    defer allocator.free(renamed);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, single, allocator, .limited(1 << 26));
    defer allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = renamed, .data = bytes[0 .. bytes.len / 2] });
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = renamed,
        .games = games,
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = true },
    });
    try expect(started == .refused);
    try expectEqual(@as(usize, 1), recorder.count);
    try expectEqualStrings("Moon Run _1", recorder.title());
    try expectEqualStrings(single_file.Damage.truncated.describe(), recorder.message());
}

test "a headless start prints why and shows no box" {
    // Nobody watches `--headless`; a modal box there would hang CI.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.singleFile();
    defer allocator.free(single);
    try damagePayload(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = single,
        .games = games,
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = false },
    });
    try expect(started == .refused);
    try expectEqual(@as(usize, 0), recorder.count);
    try expect(std.mem.indexOf(u8, output.written(), "Download it again") != null);
}

test "a launch file that is not ours is a box, never the editor" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const folder = try sandbox.sub("Broken");
    defer allocator.free(folder);
    try std.Io.Dir.cwd().createDirPath(io, folder);
    const exe = try std.fs.path.join(allocator, &.{ folder, "Broken.exe" });
    defer allocator.free(exe);
    try support.writeMinimalPe(allocator, io, exe);
    const launch_path = try std.fs.path.join(allocator, &.{ folder, launch.file_name });
    defer allocator.free(launch_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = launch_path, .data = "{}" });

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = exe,
        .games = folder,
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = true },
    });
    try expect(started == .refused);
    try expectEqual(@as(usize, 1), recorder.count);
    try expectEqualStrings("Broken", recorder.title());
    try expect(std.mem.indexOf(u8, recorder.message(), "zigame-launch.json cannot be used (NotALaunchFile)") != null);
}

test "a folder bundle whose game folder was left behind names what is missing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var built = try sandbox.folderBundle();
    defer built.deinit();
    // The player copied the executable and the launch file, not `game/`.
    const game_dir = try std.fs.path.join(allocator, &.{ built.root, bundle.game_dir });
    defer allocator.free(game_dir);
    try std.Io.Dir.cwd().deleteTree(io, game_dir);
    const exe = try std.fs.path.join(allocator, &.{ built.root, built.executable_name });
    defer allocator.free(exe);

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = exe,
        .games = built.root,
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = true },
    });
    try expect(started == .refused);
    try expectEqual(@as(usize, 1), recorder.count);
    // Titled with the launch file's title — the window it would have opened.
    try expectEqualStrings("My Game", recorder.title());
    try expect(std.mem.indexOf(u8, recorder.message(), "files are missing") != null);
    try expect(std.mem.indexOf(u8, recorder.message(), game_dir) != null);
}

// ─── What plays, and what is the engine ──────────────────────────────────────

test "a good folder bundle plays, and no one is told anything" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var built = try sandbox.folderBundle();
    defer built.deinit();
    const exe = try std.fs.path.join(allocator, &.{ built.root, built.executable_name });
    defer allocator.free(exe);

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = exe,
        .games = built.root,
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = true },
    });
    try expect(started == .play);
    defer started.play.deinit(allocator);
    try expectEqualStrings("My Game", started.play.title());
    try expect(started.play.unpacked == null);
    try expectEqual(@as(usize, 0), recorder.count);
    try expectEqual(@as(usize, 0), output.written().len);
}

test "a good single file unpacks and plays from its folder" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.singleFile();
    defer allocator.free(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = single,
        .games = games,
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = true },
    });
    try expect(started == .play);
    defer started.play.deinit(allocator);
    try expect(started.play.unpacked.?.extracted);
    try expect(std.mem.startsWith(u8, started.play.found.dir, games));
    try expectEqual(@as(usize, 0), recorder.count);
}

test "an executable with neither a payload nor a launch file is the engine" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const exe = try sandbox.sub("zigame.exe");
    defer allocator.free(exe);
    try support.writeMinimalPe(allocator, io, exe);

    var recorder = launcher.Recorder{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const started = try launcher.start(.{
        .allocator = allocator,
        .io = io,
        .exe_path = exe,
        .games = sandbox.path(),
        .teller = .{ .out = &output.writer, .notice = recorder.notice(), .interactive = true },
    });
    try expect(started == .engine);
    try expectEqual(@as(usize, 0), recorder.count);
    try expectEqual(@as(usize, 0), output.written().len);
}

// ─── The box's text ──────────────────────────────────────────────────────────

test "the box's text becomes UTF-16 that fits, whatever a title says" {
    var wide: [8]u16 = undefined;
    // ASCII, one unit each.
    try expectEqual(@as(usize, 4), launcher.toWide(&wide, "Moon"));
    try std.testing.expectEqualSlices(u16, &.{ 'M', 'o', 'o', 'n' }, wide[0..4]);
    // Beyond the BMP: a surrogate pair.
    try expectEqual(@as(usize, 3), launcher.toWide(&wide, "a\u{1F680}"));
    try std.testing.expectEqualSlices(u16, &.{ 'a', 0xD83D, 0xDE80 }, wide[0..3]);
    // Not UTF-8: every high byte a `?`, never a refusal.
    try expectEqual(@as(usize, 3), launcher.toWide(&wide, "a\xffb"));
    try std.testing.expectEqualSlices(u16, &.{ 'a', '?', 'b' }, wide[0..3]);
    // Longer than the buffer: cut, and a pair is never split.
    try expectEqual(@as(usize, 8), launcher.toWide(&wide, "0123456789"));
    try expectEqual(@as(usize, 7), launcher.toWide(&wide, "0123456\u{1F680}"));
}

test "a refusal's title is the executable's own name through the name rule" {
    var buffer: [@import("name.zig").max_len]u8 = undefined;
    try expectEqualStrings("My Game", launcher.exeTitle(&buffer, "/games/My Game.exe"));
    try expectEqualStrings("My Game", launcher.exeTitle(&buffer, "/games/My Game"));
    try expectEqualStrings("Moon Run _1", launcher.exeTitle(&buffer, "/downloads/Moon Run (1).EXE"));
    try expectEqualStrings("zigame", launcher.exeTitle(&buffer, "/games/***.exe"));
    if (@import("builtin").os.tag == .windows) {
        try expectEqualStrings("My Game", launcher.exeTitle(&buffer, "C:\\Games\\My Game.exe"));
    }
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// Flip one byte in the middle of a single file's payload.
fn damagePayload(single: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, single, .{ .mode = .read_write });
    defer file.close(io);
    const buffer = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(buffer);
    var reader = file.reader(io, buffer);
    const trailer = (try single_file.readTrailer(&reader)).?;
    const at = trailer.offset + trailer.length / 2;
    var byte: [1]u8 = undefined;
    try expectEqual(@as(usize, 1), try file.readPositionalAll(io, &byte, at));
    byte[0] ^= 0xFF;
    try file.writePositionalAll(io, &byte, at);
}

/// A temp directory with its absolute path, a "My Game" project and a
/// PE-shaped stand-in for the engine (the real one is tens of megabytes).
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// An absolute path under the sandbox. Caller frees.
    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), relative });
    }

    fn has(root: []const u8, parts: []const []const u8) bool {
        var joined: std.ArrayList([]const u8) = .empty;
        defer joined.deinit(allocator);
        joined.append(allocator, root) catch return false;
        joined.appendSlice(allocator, parts) catch return false;
        const full = std.fs.path.join(allocator, joined.items) catch return false;
        defer allocator.free(full);
        std.Io.Dir.cwd().access(io, full, .{}) catch return false;
        return true;
    }

    fn build(self: *const Sandbox, single: bool) !bundle.Result {
        const executable = try self.sub("zigame.exe");
        defer allocator.free(executable);
        try support.writeMinimalPe(allocator, io, executable);
        const project_dir = try self.sub("project");
        defer allocator.free(project_dir);
        var created = try project_mod.Project.createWithOptions(allocator, project_dir, "sandbox3d", "My Game", .{ .git = false });
        created.deinit();
        const out_dir = try self.sub("dist");
        defer allocator.free(out_dir);
        return bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .out_dir = out_dir,
            .executable = executable,
            .customize_windows_executable = false,
            .single_file = single,
        }, null);
    }

    /// The folder bundle `<sandbox>/dist/My Game/`.
    fn folderBundle(self: *const Sandbox) !bundle.Result {
        return self.build(false);
    }

    /// `<sandbox>/dist/My Game-single/My Game.exe` (caller frees).
    fn singleFile(self: *const Sandbox) ![]u8 {
        var result = try self.build(true);
        defer result.deinit();
        return allocator.dupe(u8, result.single_file.?.path);
    }
};
