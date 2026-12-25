//! The blocks of an effect file, as declared.
const std = @import("std");
const definition_mod = @import("definition.zig");
const testing = std.testing;

test "effects: a name longer than its place is refused, not cut" {
    const Name = definition_mod.Name;
    try testing.expect(Name.of("flames") != null);
    try testing.expectEqualStrings("flames", Name.of("flames").?.slice());
    try testing.expectEqual(@as(?Name, null), Name.of(&@as([32]u8, @splat('a'))));
}

test "effects: the plain definition has no part" {
    const plain: definition_mod.Definition = .{};
    try testing.expectEqual(@as(usize, 0), plain.partCount());
}
