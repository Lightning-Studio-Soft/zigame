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
    // libc's copy says the same: C code and `processEnviron` read that one.
    if (!is_windows) try std.testing.expectEqualStrings(temp, std.mem.span(std.c.getenv("TMPDIR").?));
}
