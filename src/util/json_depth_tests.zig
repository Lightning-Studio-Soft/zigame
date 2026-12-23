const std = @import("std");
const json_depth = @import("json_depth.zig");

fn nested(allocator: std.mem.Allocator, depth: usize) ![]u8 {
    const text = try allocator.alloc(u8, depth * 2);
    @memset(text[0..depth], '[');
    @memset(text[depth..], ']');
    return text;
}

test "a text is measured by the arrays and objects it opens inside each other" {
    try std.testing.expect(!json_depth.exceeds("{\"a\":[1,{\"b\":[]}]}", 4));
    try std.testing.expect(json_depth.exceeds("{\"a\":[1,{\"b\":[[]]}]}", 4));
    // Siblings do not add up: depth, not count.
    try std.testing.expect(!json_depth.exceeds("[[],[],[],[],[]]", 2));
}

test "brackets inside strings, escaped quotes included, are text" {
    try std.testing.expect(!json_depth.exceeds("[\"[[[[[[\"]", 1));
    try std.testing.expect(!json_depth.exceeds("[\"\\\"[[[[\"]", 1));
    try std.testing.expect(!json_depth.exceeds("[\"\\\\\"]", 1));
}

test "a hostile depth is found without parsing it" {
    const deep = try nested(std.testing.allocator, 100_000);
    defer std.testing.allocator.free(deep);
    try std.testing.expect(json_depth.exceeds(deep, json_depth.max_depth));
    const fine = try nested(std.testing.allocator, json_depth.max_depth);
    defer std.testing.allocator.free(fine);
    try std.testing.expect(!json_depth.exceeds(fine, json_depth.max_depth));
}

test "a free-form value is read up to the depth every walker takes, and refused past it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fine = try json_depth.parseLeaky(arena, try nested(arena, json_depth.max_depth), .{});
    _ = try std.json.Stringify.valueAlloc(arena, fine, .{});
    try std.testing.expectError(error.NestedTooDeep, json_depth.parseLeaky(arena, try nested(arena, json_depth.max_depth + 1), .{}));
    try std.testing.expectError(error.SyntaxError, json_depth.parseLeaky(arena, "[}", .{}));
}
