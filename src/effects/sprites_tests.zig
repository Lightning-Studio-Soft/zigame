//! The list of built-in pictures.
const std = @import("std");
const sprites = @import("sprites.zig");
const testing = std.testing;

test "effects: every built-in picture is found by its name and is no file" {
    for (&sprites.all, 0..) |*facts, index| {
        try testing.expectEqual(@as(?usize, index), sprites.indexOf(facts.name));
        try testing.expect(!sprites.isFile(facts.name));
        try testing.expect(facts.about.len > 5);
    }
    try testing.expect(sprites.factsOf("assets/smoke.png") == null);
    try testing.expect(sprites.isFile("assets/smoke.png"));
}
