//! A process that only waits for another one, by `tests/stand_in/main.zig`.
const std = @import("std");
const builtin = @import("builtin");
const exit_code = @import("exit_code.zig");
const stand_in = @import("stand_in_testing.zig");

test "a process that stands for another ends as that one ended, on Windows with all 32 bits of its code" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try stand_in.path(arena.allocator(), io);
    // 0xC0000005 is how a crash ends there. Elsewhere a program has eight bits.
    const codes: []const []const u8 = if (builtin.os.tag == .windows) &.{ "0", "7", "255", "256", "70000", "0xC0000005" } else &.{ "0", "7", "255" };
    for (codes) |code| {
        errdefer std.debug.print("in the case of {s}\n", .{code});
        var child = try std.process.spawn(io, .{ .argv = &.{ program, "stands_for", code }, .stdin = .ignore, .create_no_window = true });
        try std.testing.expectEqual(try std.fmt.parseInt(u32, code, 0), try exit_code.wait(io, &child));
    }
}
