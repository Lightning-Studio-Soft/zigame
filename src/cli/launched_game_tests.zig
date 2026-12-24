//! Whose program plays on the start that swaps an update in (`launched_game.playSwapped`).
//! No program is started here; the swap itself is tested in `package/update_tests.zig`.
const std = @import("std");
const launched_game = @import("launched_game.zig");
const package = @import("../package/package.zig");

const allocator = std.testing.allocator;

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
        // It does not start: better the new version with the old engine than nothing.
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
