//! The nine switches and their two spellings (`toggles.zig`).
const std = @import("std");
const toggles = @import("toggles.zig");

const Toggles = toggles.Toggles;
const Layer = toggles.Layer;

test "nothing is on by default, and every layer can be switched alone" {
    try std.testing.expect(!Toggles.none.any());
    try std.testing.expectEqual(@as(usize, 0), (Toggles{}).count());
    try std.testing.expectEqual(toggles.layer_count, Toggles.all.count());
    for (std.meta.tags(Layer)) |layer| {
        var one: Toggles = .{};
        one.set(layer, true);
        try std.testing.expect(one.get(layer));
        try std.testing.expectEqual(@as(usize, 1), one.count());
        one.set(layer, false);
        try std.testing.expect(!one.any());
    }
}

test "a comma list reads back into the set it names" {
    const read = try Toggles.parse("colliders, triggers ,contacts", null);
    try std.testing.expect(read.colliders and read.triggers and read.contacts);
    try std.testing.expectEqual(@as(usize, 3), read.count());

    try std.testing.expect((try Toggles.parse("all", null)).eql(Toggles.all));
    try std.testing.expect((try Toggles.parse("none", null)).eql(Toggles.none));
    try std.testing.expect((try Toggles.parse("", null)).eql(Toggles.none));
    // Case does not matter and a repeat is harmless.
    const shouted = try Toggles.parse("Colliders,COLLIDERS", null);
    try std.testing.expect(shouted.colliders);
    try std.testing.expectEqual(@as(usize, 1), shouted.count());
}

test "an unknown word is refused, and the refusal names it" {
    var bad: []const u8 = "";
    try std.testing.expectError(error.UnknownLayer, Toggles.parse("colliders,colider", &bad));
    try std.testing.expectEqualStrings("colider", bad);
}

test "format writes the menu order and round-trips through parse" {
    var buffer: [toggles.max_list_len]u8 = undefined;
    try std.testing.expectEqualStrings("none", Toggles.none.format(&buffer));
    const some: Toggles = .{ .contacts = true, .colliders = true, .audio = true };
    try std.testing.expectEqualStrings("colliders,audio,contacts", some.format(&buffer));
    try std.testing.expect((try Toggles.parse(some.format(&buffer), null)).eql(some));
    // Every layer on still fits the buffer the constant promises.
    const every = Toggles.all.format(&buffer);
    try std.testing.expect((try Toggles.parse(every, null)).eql(Toggles.all));
}

test "with and without switch layers on and off over a set" {
    const start: Toggles = .{ .colliders = true, .contacts = true };
    const more = start.with(.{ .triggers = true });
    try std.testing.expect(more.colliders and more.triggers and more.contacts);
    const fewer = more.without(.{ .contacts = true });
    try std.testing.expect(fewer.colliders and fewer.triggers and !fewer.contacts);
}

test "every layer has words for the menu and a line for the docs" {
    for (std.meta.tags(Layer)) |layer| {
        try std.testing.expect(layer.label().len > 0);
        try std.testing.expect(layer.description().len > 0);
        try std.testing.expectEqual(layer, toggles.layerNamed(@tagName(layer)).?);
    }
}
