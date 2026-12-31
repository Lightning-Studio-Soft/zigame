const std = @import("std");
const numbered_tags = @import("numbered_tags.zig");

test "a list's tags are the prefix, the row's number and the suffix, as std.fmt writes them" {
    const rows = comptime numbered_tags.numbered("scenes.open.", 260);
    const cells = comptime numbered_tags.numberedWith("perf.row.", ".when", 12);
    var buffer: [64]u8 = undefined;
    for (rows, 0..) |tag, index| try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buffer, "scenes.open.{d}", .{index}), tag);
    for (cells, 0..) |tag, index| try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buffer, "perf.row.{d}.when", .{index}), tag);
}

test "a number of several digits is written from the left" {
    try std.testing.expectEqualStrings("0", comptime numbered_tags.digits(0));
    try std.testing.expectEqualStrings("10", comptime numbered_tags.digits(10));
    try std.testing.expectEqualStrings("40960", comptime numbered_tags.digits(40960));
}
