//! The real program is started in `open_file_limit_e2e_tests.zig`.
const std = @import("std");
const open_file_limit = @import("open_file_limit.zig");

const testing = std.testing;
const posix = std.posix;

test "a program asks for 4,096 open files, for fewer where the system allows fewer, and gives up none it has" {
    // A Mac's Finder, whose system names no limit, and a Linux desktop.
    try testing.expectEqual(4096, open_file_limit.better(256, std.math.maxInt(u64)));
    try testing.expectEqual(4096, open_file_limit.better(1024, 524_288));
    try testing.expectEqual(2048, open_file_limit.better(256, 2048));
    try testing.expectEqual(null, open_file_limit.better(256, 256));
    try testing.expectEqual(null, open_file_limit.better(65_536, 1_048_576));
}

test "a program that may have 256 files open may have more once it asked, and still ask for as many as before" {
    if (comptime posix.rlimit_resource == void) return error.SkipZigTest;
    const before = try posix.getrlimit(.NOFILE);
    try posix.setrlimit(.NOFILE, .{ .cur = @min(256, before.max), .max = before.max });
    open_file_limit.raise();
    const after = posix.getrlimit(.NOFILE);
    try posix.setrlimit(.NOFILE, before);
    try testing.expectEqual(@min(open_file_limit.wanted, before.max), (try after).cur);
    try testing.expectEqual(before.max, (try after).max);
}

test "every program that a person starts asks for it: zigame, its server and a game with its own main" {
    // A test binary runs at the build root.
    for ([_][]const u8{ "src/main.zig", "src/server_main.zig", "src/game.zig" }) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(source);
        errdefer std.debug.print("{s} does not\n", .{path});
        try testing.expect(std.mem.indexOf(u8, source, "\n    open_file_limit.raise();\n") != null);
    }
}
