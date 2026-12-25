//! Tests for `morph_lists.zig`: a part's shapes point by point, and who moves it.
const std = @import("std");
const face_fixture = @import("face_fixture.zig");
const gltf = @import("gltf.zig");
const morph_lists = @import("morph_lists.zig");
const steady_memory = @import("../util/steady_memory.zig");

const testing = std.testing;

fn face(options: face_fixture.Options) !gltf.Model {
    const bytes = try face_fixture.glb(testing.allocator, options);
    defer testing.allocator.free(bytes);
    return gltf.parse(testing.allocator, bytes, null, null);
}

test "point by point the lists say what the shapes say, in the order of the shapes" {
    for ([_]bool{ true, false }) |normals| {
        var model = try face(.{ .shapes = 121, .normals = normals, .far = 7 });
        defer model.deinit();
        const primitive = &model.primitives[0];
        const morph = &primitive.morph.?;
        const vertices = primitive.mesh.vertices.len;
        var lists = try morph_lists.Lists.of(testing.allocator, morph, vertices);
        defer lists.deinit(testing.allocator);
        try testing.expectEqual(normals, lists.turns);
        try testing.expectEqual(vertices + 1, lists.first.len);
        try testing.expectEqual(morph_lists.movesOf(morph), lists.first[vertices]);
        const stride: usize = if (normals) 6 else 3;
        // Every move of the shapes is met once, walking the vertices.
        const next = try testing.allocator.alloc(usize, morph.targets.len);
        defer testing.allocator.free(next);
        @memset(next, 0);
        for (0..vertices) |vertex| {
            var before: ?u32 = null;
            for (lists.first[vertex]..lists.first[vertex + 1]) |at| {
                const shape = (lists.shapes[at / 2] >> @intCast(16 * (at % 2))) & 0xffff;
                if (before) |earlier| try testing.expect(shape > earlier);
                before = shape;
                const target = &morph.targets[shape];
                const entry = next[shape];
                next[shape] += 1;
                try testing.expectEqual(vertex, target.vertexOf(entry));
                try testing.expectEqualSlices(f32, &target.positions[entry], lists.moves[at * stride ..][0..3]);
                if (normals) try testing.expectEqualSlices(f32, &target.normals.?[entry], lists.moves[at * stride + 3 ..][0..3]);
            }
        }
        for (next, morph.targets) |met, *target| try testing.expectEqual(target.positions.len, met);
    }
}

test "a part with little to move stays with the processor, one with much goes to the card, and one too large for a buffer says so" {
    var few = try face(.{ .shapes = 3 });
    defer few.deinit();
    try testing.expectEqual(morph_lists.Way.processor, morph_lists.wayOf(&few.primitives[0]));
    var many = try face(.{ .shapes = 200 });
    defer many.deinit();
    try testing.expectEqual(morph_lists.Way.card, morph_lists.wayOf(&many.primitives[0]));
    var bare = many.primitives[0];
    bare.morph = null;
    try testing.expectEqual(morph_lists.Way.processor, morph_lists.wayOf(&bare));

    // Six million points moved, turned as well: 144 MB of one buffer. Nobody reads them here.
    const moved = 6_000_000;
    const nowhere: [*]const [3]f32 = @ptrFromInt(@alignOf([3]f32) * 1024);
    var huge = many.primitives[0];
    huge.morph = .{ .targets = &.{.{ .positions = nowhere[0..moved], .normals = nowhere[0..moved] }} };
    switch (morph_lists.wayOf(&huge)) {
        .too_large => |much| try testing.expectEqual(@as(usize, moved * 24), much.bytes),
        else => return error.NotTooLarge,
    }
}

test "no memory at any step leaves nothing behind" {
    var model = try face(.{ .shapes = 8, .detail = 8 });
    defer model.deinit();
    const morph = &model.primitives[0].morph.?;
    try testing.checkAllAllocationFailures(steady_memory.allocator, struct {
        fn run(allocator: std.mem.Allocator, shapes: *const gltf.Morph, vertices: usize) !void {
            var lists = try morph_lists.Lists.of(allocator, shapes, vertices);
            lists.deinit(allocator);
        }
    }.run, .{ morph, model.primitives[0].mesh.vertices.len });
}
