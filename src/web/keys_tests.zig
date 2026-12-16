const std = @import("std");
const keys = @import("keys.zig");
const action_map = @import("../runtime/action_map.zig");

test "every key a built-in action binds can be pressed from a browser" {
    // A web game plays with the project's input map; if a default binding
    // named a key this table lacks, that action would be dead in every tab.
    for (action_map.defaults.table) |row| {
        for (row.keys) |name| try expectKnown(name);
        for (row.negative_keys) |name| try expectKnown(name);
    }
}

fn expectKnown(name: []const u8) !void {
    if (keys.indexOfName(name) == null) {
        std.debug.print("no browser key for the built-in binding \"{s}\"\n", .{name});
        return error.TestUnexpectedResult;
    }
}

test "no two keys share a KeyboardEvent.code or an engine name" {
    for (keys.table, 0..) |key, index| {
        for (keys.table[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, key.code, other.code));
            try std.testing.expect(!std.ascii.eqlIgnoreCase(key.name, other.name));
        }
    }
}

test "the browser's codes map onto SDL's US-layout names" {
    const pairs = [_][2][]const u8{
        .{ "KeyW", "W" },         .{ "Space", "Space" },          .{ "Enter", "Return" },
        .{ "ArrowLeft", "Left" }, .{ "ShiftLeft", "Left Shift" }, .{ "ControlLeft", "Left Ctrl" },
        .{ "Digit1", "1" },       .{ "Escape", "Escape" },        .{ "NumpadEnter", "Keypad Enter" },
    };
    for (pairs) |pair| {
        const index = keys.indexOfCode(pair[0]) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(pair[1], keys.at(index).?.name);
    }
}

test "a name is found however a script spells it: any case, with or without the space" {
    const shift = keys.indexOfCode("ShiftLeft").?;
    try std.testing.expectEqual(shift, keys.indexOfName("Left Shift").?);
    try std.testing.expectEqual(shift, keys.indexOfName("leftshift").?);
    try std.testing.expectEqual(keys.indexOfCode("KeyD").?, keys.indexOfName("d").?);
    try std.testing.expect(keys.indexOfName("NoSuchKey") == null);
}

test "an index past the table is no key, not a crash" {
    try std.testing.expect(keys.at(keys.count) == null);
    try std.testing.expect(keys.at(std.math.maxInt(u32)) == null);
    try std.testing.expect(keys.at(keys.count - 1) != null);
}
