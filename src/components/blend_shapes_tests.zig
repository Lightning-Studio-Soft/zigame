//! Tests for `blend_shapes.zig`: the rows, and the order they stand in.
const std = @import("std");
const blend_shapes = @import("blend_shapes.zig");

const BlendShapes = blend_shapes.BlendShapes;
const testing = std.testing;

fn expectRows(shapes: *const BlendShapes, names: []const []const u8, weights: []const f32) !void {
    try testing.expectEqual(names.len, shapes.list().len);
    for (shapes.list(), names, weights) |*row, name, weight| {
        try testing.expectEqualStrings(name, row.getShape());
        try testing.expectEqual(weight, row.weight);
    }
}

test "whatever order shapes are set in, the component holds the same" {
    const Row = struct { []const u8, f32 };
    const wanted = [_]Row{ .{ "jawOpen", 0.5 }, .{ "browUp", 1 }, .{ "3", 0.25 }, .{ "smile", -0.5 }, .{ "blink", 0.75 } };
    var random = std.Random.DefaultPrng.init(0x5a9e);
    var first: ?BlendShapes = null;
    for (0..50) |_| {
        var order = wanted;
        random.random().shuffle(Row, &order);
        var shapes = BlendShapes{};
        for (order) |row| {
            // On the way there, others come and go.
            try shapes.set("later", 0.1);
            try shapes.set(row[0], 9);
            try shapes.set(row[0], row[1]);
        }
        try shapes.set("later", 0);
        try expectRows(&shapes, &.{ "3", "blink", "browUp", "jawOpen", "smile" }, &.{ 0.25, 0.75, 1, 0.5, -0.5 });
        if (first) |known| try testing.expectEqual(known, shapes) else first = shapes;
    }
}

test "0 takes a shape off, and a shape nobody set is worn by 0" {
    var shapes = BlendShapes{};
    try shapes.set("smile", 0);
    try testing.expectEqual(@as(usize, 0), shapes.list().len);
    try shapes.set("smile", 0.5);
    try testing.expectEqual(@as(f32, 0.5), shapes.weight("smile"));
    try testing.expectEqual(@as(f32, 0), shapes.weight("frown"));
    try shapes.set("smile", 0);
    try testing.expectEqual(BlendShapes{}, shapes);
}

test "255 shapes are worn at a time; one more, a name too long and a weight that is no number are refused and change nothing" {
    var shapes = BlendShapes{};
    var buffer: [16]u8 = undefined;
    for (0..blend_shapes.max_shapes) |index| try shapes.set(try std.fmt.bufPrint(&buffer, "s{d:0>3}", .{index}), 1);
    const full = shapes;
    try testing.expectError(error.TooManyShapes, shapes.set("one more", 1));
    const too_long: [blend_shapes.max_name + 1]u8 = @splat('n');
    try testing.expectError(error.NameTooLong, shapes.set(&too_long, 1));
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32) }) |weight| try testing.expectError(error.NotANumber, shapes.set("s001", weight));
    // One that is worn already may still change, and one that is not may be taken off.
    try shapes.set("one more", 0);
    try testing.expectEqual(full, shapes);
    try shapes.set("s254", 0.5);
    try testing.expectEqual(@as(f32, 0.5), shapes.weight("s254"));
    try shapes.set(too_long[1..], 0);
    shapes.clear();
    try testing.expectEqual(BlendShapes{}, shapes);
}

test "rows a file lists in any order, and one of them twice, are read as they are and put in order when one is set" {
    var shapes = BlendShapes{ .shape_count = 4 };
    for ([_][]const u8{ "smile", "blink", "smile", "jaw" }, [_]f32{ 0.1, 0.2, 0.3, 0.4 }, shapes.shapes[0..4]) |name, weight, *row| {
        row.setShape(name);
        row.weight = weight;
    }
    try testing.expectEqual(@as(f32, 0.3), shapes.weight("smile"));
    try shapes.set("jaw", 1);
    try expectRows(&shapes, &.{ "blink", "jaw", "smile" }, &.{ 0.2, 1, 0.3 });
}

test "a row whose name is nothing but digits says a number" {
    try testing.expectEqual(@as(?u32, 130), blend_shapes.numberOf("130"));
    try testing.expectEqual(@as(?u32, 7), blend_shapes.numberOf("007"));
    for ([_][]const u8{ "", "-1", "+3", "1_0", "12a", " 3", "99999999999" }) |text| try testing.expectEqual(@as(?u32, null), blend_shapes.numberOf(text));
}

test "ten faces make a kept tick 16 KB a face longer, and a world without one no byte" {
    const World = @import("../ecs/world.zig").World;
    const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
    var world = World.init(testing.allocator);
    defer world.deinit();
    var entities: [10]@import("../ecs/sparse_set.zig").Entity = undefined;
    for (&entities) |*entity| entity.* = try world.createEntity();
    var bytes: [2]usize = undefined;
    for (&bytes, 0..) |*length, faces| {
        if (faces == 1) for (entities) |entity| try world.setComponent(entity, BlendShapes, .{});
        var then = try WorldSnapshot.capture(testing.allocator, &world);
        defer then.deinit(testing.allocator);
        length.* = then.len();
    }
    std.debug.print("\n[shapes] ten entities kept for a tick: {d} bytes, with a face each {d}\n", .{ bytes[0], bytes[1] });
    try testing.expect(bytes[1] - bytes[0] < 10 * (16 * 1024 + 256));
}
