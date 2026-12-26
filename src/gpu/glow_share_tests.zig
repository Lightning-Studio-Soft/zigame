//! What counts as too small to throw its glow, thing by thing as people build them
//! (`glow_share.zig`).
const std = @import("std");
const testing = std.testing;
const glow_share = @import("glow_share.zig");
const trace_mesh = @import("trace_mesh.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const cylinder_mesh = @import("../scene/mesh/cylinder.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");

const allocator = testing.allocator;

/// One model of many parts: a mesh's triangles, each time somewhere else and in another size.
const Thing = struct {
    faces: glow_share.Faces = .{},
    low: [3]f32 = @splat(std.math.inf(f32)),
    high: [3]f32 = @splat(-std.math.inf(f32)),

    /// `part` with its middle at `at` and as large as `size`; turned by `roll` radians in
    /// the plane it is seen in from the front.
    fn put(self: *Thing, part: *const mesh_mod.Mesh, at: [3]f32, size: [3]f32, roll: f32) void {
        var index: usize = 0;
        while (index < part.indices.len) : (index += 3) {
            var corners: [3][3]f32 = undefined;
            for (&corners, part.indices[index..][0..3]) |*corner, number| {
                const vertex = part.vertices[number];
                const flat = [3]f32{ vertex.px * size[0], vertex.py * size[1], vertex.pz * size[2] };
                corner.* = .{ at[0] + flat[0] * @cos(roll) - flat[1] * @sin(roll), at[1] + flat[0] * @sin(roll) + flat[1] * @cos(roll), at[2] + flat[2] };
                for (&self.low, &self.high, corner.*) |*low, *high, lane| {
                    low.* = @min(low.*, lane);
                    high.* = @max(high.*, lane);
                }
            }
            self.faces.add(between(corners[0], corners[1]), between(corners[0], corners[2]));
        }
    }

    fn between(from: [3]f32, to: [3]f32) [3]f32 {
        return .{ to[0] - from[0], to[1] - from[1], to[2] - from[2] };
    }

    /// The part of its glow it throws, as large as it is or `larger` times as large.
    fn throws(self: *const Thing, larger: f32) f32 {
        return glow_share.share(glow_share.shown(self.faces, between(self.low, self.high), @splat(larger)));
    }
};

const Shapes = struct {
    cube: mesh_mod.Mesh,
    ball: mesh_mod.Mesh,
    drum: mesh_mod.Mesh,

    fn init() !Shapes {
        var cube = try cube_mesh.cube(allocator);
        errdefer cube.deinit();
        var ball = try sphere_mesh.sphere(allocator, 0.5, 14, 9);
        errdefer ball.deinit();
        return .{ .cube = cube, .ball = ball, .drum = try cylinder_mesh.cylinder(allocator, 0.5, 1, 24) };
    }

    fn deinit(self: *Shapes) void {
        self.cube.deinit();
        self.ball.deinit();
        self.drum.deinit();
    }

    fn box(self: *const Shapes, size: [3]f32) Thing {
        var thing: Thing = .{};
        thing.put(&self.cube, @splat(0), size, 0);
        return thing;
    }

    /// A round tube or a drum standing up.
    fn pipe(self: *const Shapes, wide: f32, high: f32) Thing {
        var thing: Thing = .{};
        thing.put(&self.drum, @splat(0), .{ wide, high, wide }, 0);
        return thing;
    }

    fn bulb(self: *const Shapes, wide: f32) Thing {
        var thing: Thing = .{};
        thing.put(&self.ball, @splat(0), @splat(wide), 0);
        return thing;
    }
};

test "glow_share: a strip, a wire, a bulb and a candle throw nothing, a panel and a screen all they have" {
    var shapes: Shapes = try .init();
    defer shapes.deinit();
    const cases = [_]struct { name: []const u8, thing: Thing, least: f32, most: f32 }{
        .{ .name = "strip of 2 cm, 1 m long", .thing = shapes.box(.{ 1, 0.02, 0.02 }), .least = 0, .most = 0 },
        .{ .name = "strip of 2 cm, 4 m long", .thing = shapes.box(.{ 4, 0.02, 0.02 }), .least = 0, .most = 0.001 },
        .{ .name = "strip of 2 cm along a street", .thing = shapes.box(.{ 60, 0.02, 0.02 }), .least = 0, .most = 0.001 },
        .{ .name = "tube of 1 cm", .thing = shapes.box(.{ 1.2, 0.01, 0.01 }), .least = 0, .most = 0 },
        .{ .name = "tube of 3 cm", .thing = shapes.box(.{ 1.2, 0.03, 0.03 }), .least = 0, .most = 0 },
        .{ .name = "strip of 5 cm, 4 m long", .thing = shapes.box(.{ 4, 0.05, 0.05 }), .least = 0.4, .most = 0.6 },
        .{ .name = "tube of 8 cm", .thing = shapes.box(.{ 1.2, 0.08, 0.08 }), .least = 0.2, .most = 0.5 },
        // What hangs in most ceilings and along many walls, and is often all the light of a
        // corridor: at the border itself, and whole.
        .{ .name = "tube of 10 cm in a ceiling", .thing = shapes.box(.{ 1.2, 0.05, 0.1 }), .least = 0.999, .most = 1 },
        .{ .name = "tube of 12 cm in a ceiling", .thing = shapes.box(.{ 1.2, 0.05, 0.12 }), .least = 1, .most = 1 },
        .{ .name = "strip 6 cm high along a wall", .thing = shapes.box(.{ 12, 0.06, 0.03 }), .least = 0.999, .most = 1 },
        .{ .name = "tube of 20 cm", .thing = shapes.box(.{ 1.2, 0.2, 0.2 }), .least = 1, .most = 1 },
        .{ .name = "panel of 60 cm, 1 cm thick", .thing = shapes.box(.{ 0.6, 0.01, 0.6 }), .least = 1, .most = 1 },
        .{ .name = "screen, 2 cm deep", .thing = shapes.box(.{ 1.6, 0.9, 0.02 }), .least = 1, .most = 1 },
        .{ .name = "television of 55 inches", .thing = shapes.box(.{ 1.22, 0.69, 0.04 }), .least = 1, .most = 1 },
        .{ .name = "monitor of 27 inches", .thing = shapes.box(.{ 0.597, 0.336, 0.01 }), .least = 1, .most = 1 },
        .{ .name = "monitor of 24 inches", .thing = shapes.box(.{ 0.53, 0.3, 0.01 }), .least = 1, .most = 1 },
        .{ .name = "screen of a small notebook", .thing = shapes.box(.{ 0.28, 0.18, 0.01 }), .least = 0, .most = 0 },
        .{ .name = "screen of a telephone", .thing = shapes.box(.{ 0.07, 0.15, 0.008 }), .least = 0, .most = 0 },
        .{ .name = "fluorescent tube", .thing = shapes.pipe(0.026, 1.2), .least = 0, .most = 0 },
        .{ .name = "lamp shade", .thing = shapes.pipe(0.3, 0.22), .least = 0, .most = 0 },
        .{ .name = "sign over a door", .thing = shapes.box(.{ 0.3, 0.15, 0.03 }), .least = 0, .most = 0 },
        .{ .name = "sign of a shop", .thing = shapes.box(.{ 1.2, 0.3, 0.08 }), .least = 1, .most = 1 },
        .{ .name = "window of frosted glass", .thing = shapes.box(.{ 0.6, 0.9, 0.01 }), .least = 1, .most = 1 },
        .{ .name = "bulb of 8 cm", .thing = shapes.bulb(0.08), .least = 0, .most = 0 },
        .{ .name = "bulb of 20 cm", .thing = shapes.bulb(0.2), .least = 0, .most = 0 },
        .{ .name = "ball of 30 cm", .thing = shapes.bulb(0.3), .least = 0, .most = 0 },
        .{ .name = "ball of 35 cm", .thing = shapes.bulb(0.35), .least = 0.2, .most = 0.5 },
        .{ .name = "ball of 40 cm", .thing = shapes.bulb(0.4), .least = 1, .most = 1 },
        .{ .name = "ball of 55 cm", .thing = shapes.bulb(0.55), .least = 1, .most = 1 },
        .{ .name = "wall whose windows are in its picture", .thing = shapes.box(.{ 9, 14, 0.3 }), .least = 1, .most = 1 },
        .{ .name = "sun a kilometre wide", .thing = shapes.bulb(1000), .least = 1, .most = 1 },
    };
    for (cases) |case| {
        const throws = case.thing.throws(1);
        errdefer std.debug.print("{s}: throws {d:.3} of its glow\n", .{ case.name, throws });
        try testing.expect(throws >= case.least and throws <= case.most);
    }
    // A flame is higher than wide.
    var flame: Thing = .{};
    flame.put(&shapes.ball, @splat(0), .{ 0.02, 0.06, 0.02 }, 0);
    try testing.expectEqual(@as(f32, 0), flame.throws(1));
    // A sheet seen from one side only is as large as one with a back.
    var plane = try plane_mesh.plane(allocator, 1);
    defer plane.deinit();
    var sheet: Thing = .{};
    sheet.put(&plane, @splat(0), .{ 0.6, 1, 0.6 }, 0);
    try testing.expectEqual(@as(f32, 1), sheet.throws(1));
}

test "glow_share: one model of many small lights counts by what glows, not by the room it takes" {
    var shapes: Shapes = try .init();
    defer shapes.deinit();
    // A string of 200 lights, 10 m long.
    var string: Thing = .{};
    for (0..200) |number| string.put(&shapes.ball, .{ @as(f32, @floatFromInt(number)) * 0.05, 2.5, 0 }, @splat(0.02), 0);
    try testing.expectEqual(@as(f32, 0), string.throws(1));
    // Two bulbs at the ends of a bar: neither is near the other.
    var bar: Thing = .{};
    for ([_]f32{ -3, 3 }) |along| bar.put(&shapes.ball, .{ along, 2.5, 0 }, @splat(0.2), 0);
    try testing.expectEqual(@as(f32, 0), bar.throws(1));
    // Twenty lanterns of 40 cm along a street, each by itself like one alone.
    var lanterns: Thing = .{};
    for (0..20) |number| lanterns.put(&shapes.ball, .{ @as(f32, @floatFromInt(number)) * 2, 3, 0 }, @splat(0.4), 0);
    try testing.expectApproxEqAbs(shapes.bulb(0.4).throws(1), lanterns.throws(1), 0.1);
    // A chandelier: 24 flames around two rings.
    var chandelier: Thing = .{};
    for (0..24) |number| {
        const around = std.math.tau * @as(f32, @floatFromInt(number)) / 12;
        const wide: f32 = if (number < 12) 0.5 else 0.3;
        chandelier.put(&shapes.ball, .{ wide * @cos(around), 2.4, wide * @sin(around) }, .{ 0.02, 0.05, 0.02 }, 0);
    }
    try testing.expectEqual(@as(f32, 0), chandelier.throws(1));
    // A console with eight rows of twelve buttons.
    var console: Thing = .{};
    for (0..96) |number| console.put(&shapes.cube, .{ @as(f32, @floatFromInt(number % 12)) * 0.12, @as(f32, @floatFromInt(number / 12)) * 0.08, 0 }, .{ 0.02, 0.02, 0.01 }, 0);
    try testing.expectEqual(@as(f32, 0), console.throws(1));
    // Letters of thin tubes, one of them slanted: a word over a door is small, however wide
    // its box, and one across a house front shows as much of itself as a panel does.
    var sign: Thing = .{};
    for (0..9) |number| sign.put(&shapes.cube, .{ @as(f32, @floatFromInt(number)) * 0.16, 2, 0 }, .{ 0.02, 0.6, 0.02 }, if (number == 8) 0.6 else 0);
    try testing.expectEqual(@as(f32, 0), sign.throws(0.8));
    try testing.expectEqual(@as(f32, 1), sign.throws(2));
}

test "glow_share: what grows gets its light by and by, turned any way and stretched along any side" {
    var shapes: Shapes = try .init();
    defer shapes.deinit();
    const tube = shapes.box(.{ 1.2, 0.01, 0.01 });
    const sides = [3]f32{ 1.2, 0.01, 0.01 };
    var before: f32 = 0;
    var most: f32 = 0;
    for (0..241) |step| {
        const wide = 1 + @as(f32, @floatFromInt(step)) / 10;
        const now = glow_share.share(glow_share.shown(tube.faces, sides, .{ 1, wide, wide }));
        try testing.expect(now >= before);
        most = @max(most, now - before);
        before = now;
    }
    try testing.expectEqual(@as(f32, 1), before);
    // A millimetre more is never a jump.
    try testing.expect(most < 0.05);
    // A cube of 1 m made into a strip along each of its sides.
    const cube = shapes.box(@splat(1));
    for ([_][3]f32{ .{ 4, 0.02, 0.02 }, .{ 0.02, 4, 0.02 }, .{ 0.02, -0.02, 4 } }) |scale| {
        try testing.expect(glow_share.share(glow_share.shown(cube.faces, @splat(1), scale)) < 0.001);
    }
    for ([_][3]f32{ .{ 0.6, 0.01, 0.6 }, .{ 0.01, 0.6, 0.6 }, .{ -0.6, 0.6, 0.01 } }) |scale| {
        try testing.expectEqual(@as(f32, 1), glow_share.share(glow_share.shown(cube.faces, @splat(1), scale)));
    }
    // A mesh that is no number keeps its light.
    try testing.expectEqual(@as(f32, 1), glow_share.share(std.math.nan(f32)));
}

test "glow_share: a mesh that rays meet knows what it shows" {
    var shapes: Shapes = try .init();
    defer shapes.deinit();
    var built = try trace_mesh.build(allocator, .{ .vertices = shapes.ball.vertices, .indices = shapes.ball.indices });
    defer built.deinit(allocator);
    const bulb = shapes.bulb(1);
    for (bulb.faces.along ++ bulb.faces.against, built.faces.along ++ built.faces.against) |whole, traced| try testing.expectApproxEqRel(whole, traced, 1e-4);
    // Half of a ball looks each way.
    try testing.expectApproxEqAbs(@as(f32, std.math.pi / 4.0), built.faces.along[1], 0.05);
}

/// How a box glows by a picture that every side of it wears.
const Painted = struct {
    /// Metres along the picture and down it.
    size: [2]f32,
    /// What of it glows: `count` parts across and down, each so many metres large.
    count: [2]f32,
    part: [2]f32,
    dim: f32 = 0,

    fn light(self: Painted, uv: [2]f32) f32 {
        for (uv, self.size, self.count, self.part) |along, size, count, part| {
            const cell = along * count;
            if (@abs(cell - @floor(cell) - 0.5) * size / count > part / 2) return self.dim;
        }
        return 1;
    }
};

test "glow_share: what is painted on a thing counts by what of it glows, close together" {
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    var mesh = try trace_mesh.build(allocator, .{ .vertices = cube.vertices, .indices = cube.indices });
    defer mesh.deinit(allocator);
    var marks: [glow_share.mark_count]glow_share.Mark = undefined;
    const area = mesh.mark(&marks);
    const cases = [_]struct { name: []const u8, picture: Painted, least: f32, most: f32 }{
        .{ .name = "panel, all of it", .picture = .{ .size = .{ 2, 1 }, .count = .{ 1, 1 }, .part = .{ 2, 1 } }, .least = 1.5, .most = 2.2 },
        .{ .name = "panel with two lines of 1 cm", .picture = .{ .size = .{ 2, 1 }, .count = .{ 1, 2 }, .part = .{ 2, 0.01 } }, .least = 0.02, .most = 0.06 },
        .{ .name = "the same with a dim picture around them", .picture = .{ .size = .{ 2, 1 }, .count = .{ 1, 2 }, .part = .{ 2, 0.01 }, .dim = 0.0005 }, .least = 0.02, .most = 0.07 },
        .{ .name = "panel with two lines of 1 cm along a corridor", .picture = .{ .size = .{ 10, 1 }, .count = .{ 1, 2 }, .part = .{ 10, 0.01 } }, .least = 0.02, .most = 0.09 },
        .{ .name = "statue with two eyes", .picture = .{ .size = .{ 0.6, 2 }, .count = .{ 2, 1 }, .part = .{ 0.03, 0.03 } }, .least = 0, .most = 0.01 },
        .{ .name = "house with 24 lit windows", .picture = .{ .size = .{ 12, 9 }, .count = .{ 6, 4 }, .part = .{ 1, 1.3 } }, .least = 1, .most = 6 },
        .{ .name = "block of flats with two lit windows", .picture = .{ .size = .{ 30, 20 }, .count = .{ 2, 1 }, .part = .{ 1.6, 1.6 } }, .least = 0.4, .most = 6 },
        .{ .name = "sign that is out", .picture = .{ .size = .{ 2, 1 }, .count = .{ 1, 1 }, .part = .{ -1, -1 } }, .least = 0, .most = 0 },
    };
    for (cases) |case| {
        var lights: [glow_share.mark_count]f32 = undefined;
        for (&lights, marks) |*light, mark| light.* = case.picture.light(mark.uv);
        const metres = glow_share.painted(&marks, &lights, area, .{ case.picture.size[0], case.picture.size[1], 0.02 });
        errdefer std.debug.print("{s}: {d:.3} square metres of it glow\n", .{ case.name, metres });
        try testing.expect(metres >= case.least and metres <= case.most);
    }
}
