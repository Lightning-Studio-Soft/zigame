//! **A generated head with as many named shapes as a test asks for**: a ball in
//! place of a face, each shape a bump of its own somewhere on it, with a neck that
//! turns, a clip that speaks, and a second part that shares some of the names
//! (docs/RENDERING.md → "Animation" → "Morph targets"). For tests and benches.
const std = @import("std");
const glb_writer = @import("glb_writer.zig");

const Allocator = std.mem.Allocator;

pub const radius: f32 = 0.5;
/// The middle of the head, over its feet.
pub const middle = [3]f32{ 0, 1, 0 };
/// How far a shape's bump stands out at its middle.
pub const bump: f32 = 0.2;
/// How far `Options.far` carries everything, along X.
pub const carried: f32 = 6;

pub const Options = struct {
    shapes: usize = 200,
    /// Rings of the ball; twice as many columns.
    detail: u32 = 24,
    /// The cosine of how wide a bump is: nearer 1 is narrower.
    narrow: f32 = 0.9,
    /// Two bones, of which the clips `Turn` moves the upper one.
    skinned: bool = true,
    /// Shapes turn normals too.
    normals: bool = true,
    /// A second part, a band over the brow, that has shapes of the last two names
    /// as well, in the other order, which widen it, and one of its own that moves
    /// nothing.
    band: bool = false,
    /// What the file itself wears, by number.
    worn: ?usize = null,
    /// The shape that the clip `Speak` brings from 0 to 1 in a second.
    speaks: ?usize = null,
    /// The shape that carries the whole head away instead of raising a bump.
    far: ?usize = null,
    /// Leave the names out of the file.
    unnamed: bool = false,
};

/// `Shape001` for shape 0 and so on. `buffer` holds the text.
pub fn nameOf(buffer: *[16]u8, shape: usize) []const u8 {
    return std.fmt.bufPrint(buffer, "Shape{d:0>3}", .{shape + 1}) catch unreachable;
}

/// Where on the head shape `index` of `count` has its middle, as a direction:
/// spread evenly over the ball.
pub fn direction(index: usize, count: usize) [3]f32 {
    const at = (@as(f32, @floatFromInt(index)) + 0.5) / @as(f32, @floatFromInt(count));
    const height = 1 - 2 * at;
    const around = @as(f32, @floatFromInt(index)) * std.math.pi * (3 - @sqrt(5.0));
    const across = @sqrt(@max(0, 1 - height * height));
    return .{ across * @sin(around), height, across * @cos(around) };
}

const Ball = struct {
    positions: [][3]f32,
    normals: [][3]f32,
    uvs: [][2]f32,
    indices: []u32,

    fn of(arena: Allocator, rings: u32, size: f32, from: f32, to: f32) !Ball {
        const columns = rings * 2;
        const count = (rings + 1) * (columns + 1);
        const out = Ball{
            .positions = try arena.alloc([3]f32, count),
            .normals = try arena.alloc([3]f32, count),
            .uvs = try arena.alloc([2]f32, count),
            .indices = try arena.alloc(u32, rings * columns * 6),
        };
        for (0..rings + 1) |ring| for (0..columns + 1) |column| {
            const down = std.math.pi * (from + (to - from) * @as(f32, @floatFromInt(ring)) / @as(f32, @floatFromInt(rings)));
            const around = std.math.tau * @as(f32, @floatFromInt(column % columns)) / @as(f32, @floatFromInt(columns));
            const normal = [3]f32{ @sin(down) * @sin(around), @cos(down), @sin(down) * @cos(around) };
            const at = ring * (columns + 1) + column;
            out.normals[at] = normal;
            out.uvs[at] = .{ @as(f32, @floatFromInt(column)) / @as(f32, @floatFromInt(columns)), @as(f32, @floatFromInt(ring)) / @as(f32, @floatFromInt(rings)) };
            for (&out.positions[at], normal, middle) |*lane, part, start| lane.* = start + part * size;
        };
        var next: usize = 0;
        for (0..rings) |ring| for (0..columns) |column| {
            const corner: u32 = @intCast(ring * (columns + 1) + column);
            const below = corner + columns + 1;
            for ([6]u32{ corner, below, corner + 1, corner + 1, below, below + 1 }) |index| {
                out.indices[next] = index;
                next += 1;
            }
        };
        return out;
    }
};

fn dot(first: [3]f32, second: [3]f32) f32 {
    return first[0] * second[0] + first[1] * second[1] + first[2] * second[2];
}

/// Shape `index` over `ball`: only the points it moves.
fn targetOf(arena: Allocator, ball: *const Ball, index: usize, options: Options) !glb_writer.Target {
    var vertices: std.ArrayList(u32) = .empty;
    var positions: std.ArrayList([3]f32) = .empty;
    var normals: std.ArrayList([3]f32) = .empty;
    const towards = direction(index, options.shapes);
    const everywhere = options.far == index;
    for (ball.normals, 0..) |normal, vertex| {
        const near = (dot(normal, towards) - options.narrow) / (1 - options.narrow);
        if (!everywhere and near <= 0) continue;
        try vertices.append(arena, @intCast(vertex));
        if (everywhere) {
            try positions.append(arena, .{ carried, 0, 0 });
            try normals.append(arena, @splat(0));
            continue;
        }
        const raise = bump * near * near;
        try positions.append(arena, .{ normal[0] * raise, normal[1] * raise, normal[2] * raise });
        var turn: [3]f32 = undefined;
        for (&turn, normal, towards) |*lane, own, to| lane.* = (own - to) * near;
        try normals.append(arena, turn);
    }
    return .{ .vertices = vertices.items, .positions = positions.items, .normals = if (options.normals) normals.items else null };
}

/// A shape that moves every point of `ball` outwards.
fn wider(arena: Allocator, ball: *const Ball, by: f32, options: Options) !glb_writer.Target {
    const positions = try arena.alloc([3]f32, ball.normals.len);
    for (positions, ball.normals) |*move, normal| move.* = .{ normal[0] * by, normal[1] * by, normal[2] * by };
    const still = try arena.alloc([3]f32, ball.normals.len);
    @memset(still, @splat(0));
    return .{ .positions = positions, .normals = if (options.normals) still else null };
}

/// The head as a `.glb`. Caller frees.
pub fn glb(allocator: Allocator, options: Options) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const head = try Ball.of(arena, options.detail, radius, 0, 1);
    const targets = try arena.alloc(glb_writer.Target, options.shapes);
    const names = try arena.alloc([]const u8, options.shapes);
    const worn = try arena.alloc(f32, options.shapes);
    @memset(worn, 0);
    if (options.worn) |index| worn[index] = 1;
    for (targets, names, 0..) |*target, *name, index| {
        target.* = try targetOf(arena, &head, index, options);
        name.* = nameOf(try arena.create([16]u8), index);
    }
    var meshes: std.ArrayList(glb_writer.Mesh) = .empty;
    try meshes.append(arena, .{
        .name = "Head",
        .primitives = &.{try primitiveOf(arena, &head, targets, 0, options)},
        .target_names = if (options.unnamed) &.{} else names,
        .weights = worn,
    });
    if (options.band) {
        const band = try Ball.of(arena, 6, radius * 1.05, 0.3, 0.4);
        const last = options.shapes - 1;
        try meshes.append(arena, .{
            .name = "Band",
            .primitives = &.{try primitiveOf(arena, &band, try arena.dupe(glb_writer.Target, &.{
                try wider(arena, &band, bump, options),
                try wider(arena, &band, bump / 2, options),
                .{ .vertices = &.{}, .positions = &.{}, .normals = if (options.normals) &.{} else null },
            }), 1, options)},
            .target_names = try arena.dupe([]const u8, &.{ names[last], names[last - 1], "BandOnly" }),
            .weights = &.{ 0, 0, 0 },
        });
    }

    // The bones first, then what hangs on nothing.
    var nodes: std.ArrayList(glb_writer.Node) = .empty;
    var roots: std.ArrayList(u32) = .empty;
    if (options.skinned) {
        try nodes.append(arena, .{ .name = "Root", .children = &.{1} });
        try nodes.append(arena, .{ .name = "Neck", .translation = .{ 0, 0.5, 0 } });
        try roots.append(arena, 0);
    }
    const first_mesh: u32 = @intCast(nodes.items.len);
    for (meshes.items, 0..) |mesh, index| {
        try roots.append(arena, @intCast(nodes.items.len));
        try nodes.append(arena, .{ .name = mesh.name, .mesh = @intCast(index), .skin = if (options.skinned) 0 else null });
    }

    var clips: std.ArrayList(glb_writer.Animation) = .empty;
    if (options.speaks) |index| {
        const values = try arena.alloc(f32, options.shapes * 2);
        @memset(values, 0);
        values[options.shapes + index] = 1;
        try clips.append(arena, .{ .name = "Speak", .channels = try arena.dupe(glb_writer.Channel, &.{
            .{ .node = first_mesh, .path = .weights, .times = &.{ 0, 1 }, .values = values },
        }) });
    }
    if (options.skinned) try clips.append(arena, .{ .name = "Turn", .channels = &.{
        .{ .node = 1, .path = .rotation, .times = &.{ 0, 1 }, .values = &.{ 0, 0, 0, 1, 0, 0.7071068, 0, 0.7071068 } },
    } });

    return glb_writer.encode(allocator, &.{
        .generator = "zigame face fixture",
        .nodes = nodes.items,
        .roots = roots.items,
        .meshes = meshes.items,
        .skins = if (options.skinned) &.{.{ .name = "Bones", .joints = &.{ 0, 1 }, .inverse_bind = &.{
            .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },
            .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -0.5, 0, 1 },
        } }} else &.{},
        .materials = &.{
            .{ .name = "Skin", .base_color = .{ 0.8, 0.55, 0.42, 1 } },
            .{ .name = "Cloth", .base_color = .{ 0.1, 0.2, 0.7, 1 } },
        },
        .animations = clips.items,
    });
}

fn primitiveOf(arena: Allocator, ball: *const Ball, targets: []const glb_writer.Target, material: u32, options: Options) !glb_writer.Primitive {
    var joints: ?[][4]u16 = null;
    var weights: ?[][4]f32 = null;
    if (options.skinned) {
        joints = try arena.alloc([4]u16, ball.positions.len);
        weights = try arena.alloc([4]f32, ball.positions.len);
        for (joints.?, weights.?, ball.positions) |*joint, *weight, position| {
            // The neck takes over from the root within the lower half.
            const upper = std.math.clamp((position[1] - (middle[1] - radius)) / radius, 0, 1);
            joint.* = .{ 1, 0, 0, 0 };
            weight.* = .{ upper, 1 - upper, 0, 0 };
        }
    }
    return .{ .positions = ball.positions, .normals = ball.normals, .uvs = ball.uvs, .joints = joints, .weights = weights, .indices = ball.indices, .material = material, .targets = targets };
}

test {
    _ = @import("face_fixture_tests.zig");
}
