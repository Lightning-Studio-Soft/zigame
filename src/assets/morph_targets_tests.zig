//! Tests for `morph_targets.zig`: what of a shape is kept, and whose names are whose.
const std = @import("std");
const morph_targets = @import("morph_targets.zig");

const testing = std.testing;
const Morph = morph_targets.Morph;
const MorphTarget = morph_targets.MorphTarget;

/// Moves vertex `v` by `v` along X where `every` divides it, and turns it by as
/// much along Z.
const Source = struct {
    every: usize,
    turns: bool = true,
    pub fn position(self: Source, vertex: usize) [3]f32 {
        return if (vertex > 0 and vertex % self.every == 0) .{ @floatFromInt(vertex), 0, 0 } else @splat(0);
    }
    pub fn normal(self: Source, vertex: usize) ?[3]f32 {
        if (!self.turns) return null;
        return .{ 0, 0, self.position(vertex)[0] };
    }
};

fn pack(arena: std.mem.Allocator, count: usize, source: Source) !MorphTarget {
    var packer = morph_targets.Packer{ .scratch = testing.allocator };
    defer packer.deinit();
    return packer.pack(arena, count, source);
}

test "a shape keeps the points it moves alone, where that is smaller, and says the same of every vertex" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { count: usize, every: usize, turns: bool, listed: bool };
    for ([_]Case{
        .{ .count = 1000, .every = 10, .turns = true, .listed = true },
        .{ .count = 1000, .every = 10, .turns = false, .listed = true },
        // Every one moves: a list of them all would only be longer.
        .{ .count = 1000, .every = 1, .turns = true, .listed = false },
        // A mesh this small has nothing to save.
        .{ .count = 40, .every = 10, .turns = true, .listed = false },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        const source = Source{ .every = case.every, .turns = case.turns };
        const target = try pack(arena, case.count, source);
        try testing.expectEqual(case.listed, target.vertices != null);
        try testing.expectEqual(case.turns, target.normals != null);
        try testing.expect(!target.isStill());
        if (!case.listed) try testing.expectEqual(case.count, target.positions.len);
        for (0..case.count) |vertex| try testing.expectEqual(source.position(vertex), target.moveOf(@intCast(vertex)));
        if (target.normals) |normals| for (normals, 0..) |normal, entry| try testing.expectEqual(source.normal(target.vertexOf(entry)).?, normal);
    }
}

test "a shape that moves nothing in a part keeps nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_]usize{ 0, 3, 5000 }) |count| {
        const target = try pack(arena_state.allocator(), count, .{ .every = 10_000 });
        try testing.expect(target.isStill());
        try testing.expectEqual(@as(usize, 0), target.positions.len);
        if (count > 0) try testing.expectEqual([3]f32{ 0, 0, 0 }, target.moveOf(@intCast(count - 1)));
    }
}

test "a model's names are listed once, in order, and every part knows which of them it has" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const targets: [4]MorphTarget = @splat(.still);
    var face = Morph{ .targets = &targets, .target_names = &.{ "Smile", "Blink", "", "Smile" } };
    var lashes = Morph{ .targets = targets[0..2], .target_names = &.{ "Blink", "Curl" } };
    var plain = Morph{ .targets = targets[0..1] };
    const names = try morph_targets.Names.of(arena_state.allocator(), testing.allocator, &.{ &face, &lashes, &plain });
    try testing.expectEqual(@as(usize, 3), names.list.len);
    for (names.list, [_][]const u8{ "Blink", "Curl", "Smile" }) |name, wanted| try testing.expectEqualStrings(wanted, name);
    // The second "Smile" of one part is nobody's: the first has the name.
    try testing.expectEqualSlices(u32, &.{ 2, 0, morph_targets.unnamed, morph_targets.unnamed }, face.shapes);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, lashes.shapes);
    try testing.expectEqual(@as(usize, 0), plain.shapes.len);
    try testing.expectEqual(@as(?u32, 1), names.find("Curl"));
    try testing.expectEqual(@as(?u32, null), names.find("Frown"));
}

test "parts that share one mesh share one list of whose names are whose" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const targets: [2]MorphTarget = @splat(.still);
    const same: []const []const u8 = &.{ "Smile", "Blink" };
    var left = Morph{ .targets = &targets, .target_names = same };
    var right = left;
    _ = try morph_targets.Names.of(arena_state.allocator(), testing.allocator, &.{ &left, &right });
    try testing.expectEqual(left.shapes.ptr, right.shapes.ptr);
}
