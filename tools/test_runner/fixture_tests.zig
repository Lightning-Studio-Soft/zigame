//! A small test binary built with `runner.zig` as its runner, for the
//! runner's own tests (`runner_tests.zig`) to run in shards. No build step runs
//! it by itself: one of its tests fails on purpose.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

test "fixture one" {}
test "fixture two" {}
test "fixture three" {}
test "fixture four" {}
test "fixture five" {}
test "fixture six" {}
test "fixture seven" {}

test "fixture skips" {
    return error.SkipZigTest;
}

test "fixture fails" {
    return error.FixtureFailed;
}

test "fixture world: the temp folder, home and app data are the shard's own, and no settings path comes in from outside" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // `runner_tests.zig` names the folder it gives the worlds in.
    const worlds = std.testing.environ.getAlloc(gpa, "FIXTURE_WORLDS") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(worlds);
    const names: []const []const u8 = if (is_windows)
        &.{ "TEMP", "TMP", "USERPROFILE", "APPDATA", "LOCALAPPDATA" }
    else
        &.{ "TMPDIR", "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME" };
    for (names) |name| {
        const value = try std.testing.environ.getAlloc(gpa, name);
        defer gpa.free(value);
        if (!std.mem.startsWith(u8, value, worlds)) {
            std.debug.print("{s}={s}, outside {s}\n", .{ name, value, worlds });
            return error.OutsideTheWorld;
        }
        try std.Io.Dir.accessAbsolute(io, value, .{});
    }
    try std.testing.expect(!try std.testing.environ.contains(gpa, "ZIGAME_PERMISSIONS"));

    const temp = try std.testing.environ.getAlloc(gpa, if (is_windows) "TEMP" else "TMPDIR");
    defer gpa.free(temp);
    var dir = try std.Io.Dir.openDirAbsolute(io, temp, .{});
    defer dir.close(io);
    // Left for the runner to remove with the world.
    try dir.writeFile(io, .{ .sub_path = "world-probe", .data = "here" });
    // The C runtime's copy says the same: C code and `std.c.getenv` in src/
    // read that one (POSIX `processEnviron` too).
    try std.testing.expectEqualStrings(temp, try cGetenv(if (is_windows) "TEMP" else "TMPDIR"));
    if (std.c.getenv("ZIGAME_PERMISSIONS") != null) return error.SettingsPathCameIn;

    // A shard's clock is busy: its siblings load the machine.
    const sharded = try std.testing.environ.contains(gpa, "FIXTURE_SHARDED");
    if (sharded) {
        const busy = try std.testing.environ.getAlloc(gpa, "ZIGAME_BUSY");
        defer gpa.free(busy);
        try std.testing.expectEqualStrings("1", busy);
        try std.testing.expectEqualStrings("1", try cGetenv("ZIGAME_BUSY"));
    }
}

test "fixture leaves a program running" {
    // On Windows the program inherits the runner's pipes to zig build; POSIX
    // gives it only the descriptors its options name, here none of them.
    if (!is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const root = try std.testing.environ.getAlloc(gpa, "SystemRoot");
    defer gpa.free(root);
    const ping = try std.fs.path.join(gpa, &.{ root, "System32", "PING.EXE" });
    defer gpa.free(ping);
    // About a minute, and never waited for.
    _ = try std.process.spawn(std.testing.io, .{
        .argv = &.{ ping, "-n", "60", "127.0.0.1" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

test "fixture holds on when asked" {
    // FIXTURE_HOLD_MS keeps the process alive while the rig watches what it holds.
    const gpa = std.testing.allocator;
    const text = std.testing.environ.getAlloc(gpa, "FIXTURE_HOLD_MS") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return,
        else => return err,
    };
    defer gpa.free(text);
    const milliseconds = try std.fmt.parseUnsigned(i64, text, 10);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(milliseconds), .awake);
}

/// The C runtime's value of `name`.
fn cGetenv(name: [*:0]const u8) ![]const u8 {
    const value = std.c.getenv(name) orelse return error.MissingInTheCRuntime;
    return std.mem.span(value);
}
