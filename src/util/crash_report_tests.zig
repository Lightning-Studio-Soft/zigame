//! **Opt-in crash reports** (`crash_report.zig`, docs/PRIVACY.md): off by
//! default, and a report says what crashed without saying anything about the
//! project — measured by planting a project path and looking for it.
const std = @import("std");
const crash_report = @import("crash_report.zig");
const blocking_io = @import("blocking_io.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A project somebody would not want named in a file they send: the folder
/// says who they are and what they are making.
const planted_root = "C:\\Users\\Alice\\games\\SecretBossRush";
const planted_home = "C:\\Users\\Alice";

fn report(facts: crash_report.Facts, scrubs: []const crash_report.Scrub) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try crash_report.writeReport(&text.writer, facts, scrubs);
    return text.toOwnedSlice();
}

test "crash reports are off in a fresh process, and an off switch writes nothing" {
    crash_report.resetForTest();
    defer crash_report.resetForTest();
    try expect(!crash_report.isEnabled());
    // Even with a folder named, off means off.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const folder = try std.fs.path.join(allocator, &.{ buffer[0..length], crash_report.folder_name });
    defer allocator.free(folder);
    crash_report.configure(.{ .enabled = false, .directory = folder });
    try expect(crash_report.onPanic("index out of bounds", null, null) == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(blocking_io.io(), folder, .{}));
}

test "a report names the engine, the OS, the time, the message and the stack" {
    const text = try report(.{
        .message = "attempt to unwrap error: OutOfMemory",
        .engine_version = "0.1.0",
        .os = "windows 10.0.26200 x86_64",
        .when = "2026-09-26T12:34:56Z",
        .stack = "src/editor/chat_pane.zig:120:5: 0x7ff6 in draw (zigame.exe)\n",
    }, &.{});
    defer allocator.free(text);
    try expect(std.mem.startsWith(u8, text, "zigame crash report\n"));
    try expect(std.mem.indexOf(u8, text, "engine: 0.1.0\n") != null);
    try expect(std.mem.indexOf(u8, text, "os: windows 10.0.26200 x86_64\n") != null);
    try expect(std.mem.indexOf(u8, text, "when: 2026-09-26T12:34:56Z\n") != null);
    try expect(std.mem.indexOf(u8, text, "message: attempt to unwrap error: OutOfMemory\n") != null);
    try expect(std.mem.indexOf(u8, text, "stack:\nsrc/editor/chat_pane.zig:120:5") != null);
    try expect(std.mem.indexOf(u8, text, "Nothing was sent anywhere") != null);
}

test "a planted project path appears nowhere in the report, in either slash or any case" {
    const scrubs = [_]crash_report.Scrub{
        .{ .find = planted_root, .replace = "<project>" },
        .{ .find = planted_home, .replace = "~" },
    };
    const text = try report(.{
        .message = "cannot load C:\\Users\\Alice\\games\\SecretBossRush\\scenes\\level3.json",
        .os = "windows",
        .when = "now",
        // The same folder as a stack might spell it: forward slashes, lower case.
        .stack = "c:/users/alice/games/secretbossrush/scripts/boss.lua:12\nC:\\Users\\Alice\\zigame\\src\\main.zig:4\n",
    }, &scrubs);
    defer allocator.free(text);
    try expect(std.ascii.findIgnoreCase(text, "SecretBossRush") == null);
    try expect(std.ascii.findIgnoreCase(text, "Alice") == null);
    try expect(std.mem.indexOf(u8, text, "<project>\\scenes\\level3.json") != null);
    try expect(std.mem.indexOf(u8, text, "<project>/scripts/boss.lua:12") != null);
    // A path under the home but outside the project keeps its shape, minus
    // who the home belongs to.
    try expect(std.mem.indexOf(u8, text, "~\\zigame\\src\\main.zig:4") != null);
}

test "the longest match wins, so a project inside the home is <project>, not ~/games/…" {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    // Home listed FIRST on purpose: order must not decide.
    try crash_report.writeScrubbed(&text.writer, "C:\\Users\\Alice\\games\\SecretBossRush\\x", &.{
        .{ .find = planted_home, .replace = "~" },
        .{ .find = planted_root, .replace = "<project>" },
    });
    try expectEqualStrings("<project>\\x", text.written());
}

test "switched on, a crash writes one file into the folder — and a planted project path is not in it" {
    crash_report.resetForTest();
    defer crash_report.resetForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const folder = try std.fs.path.join(allocator, &.{ buffer[0..length], crash_report.folder_name });
    defer allocator.free(folder);
    crash_report.configure(.{ .enabled = true, .directory = folder, .project_root = planted_root, .home = planted_home });
    try expect(crash_report.isEnabled());
    try expectEqualStrings(folder, crash_report.folder());

    const written = crash_report.onPanic("reached unreachable code while saving C:/Users/Alice/games/SecretBossRush/scenes/main.json", null, null) orelse return error.NoReport;
    try expect(std.mem.startsWith(u8, written, folder));
    try expect(std.mem.endsWith(u8, written, ".txt"));
    try expect(std.mem.indexOf(u8, std.fs.path.basename(written), "crash-") != null);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), written, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    try expect(std.ascii.findIgnoreCase(bytes, "SecretBossRush") == null);
    try expect(std.mem.indexOf(u8, bytes, "message: reached unreachable code while saving <project>/scenes/main.json") != null);
    try expect(std.mem.indexOf(u8, bytes, "engine: ") != null);
    try expect(std.mem.indexOf(u8, bytes, "\nstack:\n") != null);
    // A crash while reporting a crash writes nothing more.
    try expect(crash_report.onPanic("again", null, null) == null);
}

test "report file names sort by time, and the time is UTC" {
    var buffer: [48]u8 = undefined;
    try expectEqualStrings("crash-20260926-123456-789.txt", crash_report.fileName(&buffer, 1790426096789));
    var when: [32]u8 = undefined;
    try expectEqualStrings("2026-09-26T12:34:56Z", crash_report.isoTime(&when, 1790426096789));
    var os: [96]u8 = undefined;
    try expect(crash_report.describeOs(&os).len > 0);
}
