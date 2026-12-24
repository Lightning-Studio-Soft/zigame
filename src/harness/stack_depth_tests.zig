const std = @import("std");
const stack_depth = @import("stack_depth.zig");

const expect = std.testing.expect;
const kib = 1024;

/// A function with `bytes` on its stack, all of them written.
fn taking(comptime bytes: usize) fn (void) error{}!void {
    return struct {
        fn work(_: void) error{}!void {
            var area: [bytes]u8 = undefined;
            const cells: [*]volatile u8 = &area;
            for (0..bytes) |index| cells[index] = 1;
        }
    }.work;
}

test "what a call takes of its stack is counted, down to the deepest function under it" {
    const small = try stack_depth.of(1024 * kib, {}, taking(64 * kib));
    try expect(small >= 64 * kib and small < 128 * kib);

    // Two functions, one under the other, take the sum.
    const both = try stack_depth.of(1024 * kib, {}, struct {
        fn work(_: void) !void {
            var area: [128 * kib]u8 = undefined;
            const cells: [*]volatile u8 = &area;
            for (0..area.len) |index| cells[index] = 1;
            try @call(.never_inline, taking(64 * kib), .{{}});
            cells[0] = 2;
        }
    }.work);
    try expect(both >= 192 * kib and both < 320 * kib);
}

test "a call that goes deeper than the room is said to take all of it, and its error is handed on" {
    try std.testing.expectEqual(@as(usize, 64 * kib), try stack_depth.of(64 * kib, {}, taking(256 * kib)));
    try std.testing.expectError(error.NotToday, stack_depth.of(64 * kib, {}, struct {
        fn work(_: void) !void {
            return error.NotToday;
        }
    }.work));
}
