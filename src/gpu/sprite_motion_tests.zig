//! Which sprites get motion vectors, and from where (`sprite_motion.zig`), on
//! the CPU. What the vectors do to a picture: `flat_render_tests.zig`.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const sprite_basis = @import("sprite_basis.zig");
const sprite_order = @import("sprite_order.zig");
const velocity_pass = @import("velocity_pass.zig");
const SpriteInstance = @import("gpu_types.zig").SpriteInstance;
const sprite_motion = @import("sprite_motion.zig");
const SpriteMotion = sprite_motion.SpriteMotion;

const allocator = std.testing.allocator;

/// A sprite that shows all of its picture.
const whole = sprite_motion.Shown{ .uv_rect = .{ 0, 0, 1, 1 }, .picture = null };

/// The quad of something `half` wide and high whose middle is at `position`.
fn quad(position: math.Vec, half: f32) SpriteInstance {
    return .init(position, math.vec3(half, 0, 0), math.vec3(0, half, 0), false, .{ 0, 0 }, .{ 1, 1 }, math.vec4(1, 1, 1, 1));
}

fn at(x: f32, y: f32) math.Mat {
    return Transform.ident.translate(math.vec3(x, y, 0)).toMat4();
}

/// From this frame's clip space to the last one's, for a camera that went from
/// `before` to `now` and looks straight down its own z.
fn went(before: math.Vec, now: math.Vec, projection: math.Mat) math.Mat {
    const Seen = struct {
        fn from(eye: math.Vec, through: math.Mat) math.Mat {
            return zm.mul(zm.lookAtRh(eye, eye - math.vec3(0, 0, 1), math.vec3(0, 1, 0)), through);
        }
    };
    return velocity_pass.reprojection(Seen.from(now, projection), Seen.from(before, projection));
}

fn flat() math.Mat {
    return zm.orthographicRh(8, 4.5, 0.1, 100);
}

fn deep() math.Mat {
    return zm.perspectiveFovRh(1.0, 16.0 / 9.0, 0.1, 100);
}

test "a flat picture that scrolls needs a vector only where something moved by itself" {
    var motion = SpriteMotion{};
    defer motion.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scrolls = went(math.vec3(0, 0, 5), math.vec3(0.3, 0.1, 5), flat());
    const quads = [_]SpriteInstance{ quad(math.vec3(0, 0, 0), 1), quad(math.vec3(2, 0, 0), 0.5), quad(math.vec3(4, 0, 0), 1) };

    motion.begin(false);
    for (0..3) |index| try motion.sprite(allocator, @intCast(index), index, &at(2 * @as(f32, @floatFromInt(index)), 0), &at(2 * @as(f32, @floatFromInt(index)), 0), .{ 0, 0 }, .{ 1, 1 }, whole);
    try motion.place(allocator, arena.allocator(), &quads, &.{});
    try std.testing.expectEqual(@as(?usize, null), motion.from(scrolls));

    // The second one walks: it is drawn, and so is the third, which may lie over it.
    motion.begin(false);
    try motion.sprite(allocator, 0, 0, &at(0, 0), &at(0, 0), .{ 0, 0 }, .{ 1, 1 }, whole);
    try motion.sprite(allocator, 1, 1, &at(2, 0), &at(1.75, 0.5), .{ 0, 0 }, .{ 0.5, 0.5 }, whole);
    try motion.sprite(allocator, 2, 2, &at(4, 0), &at(4, 0), .{ 0, 0 }, .{ 1, 1 }, whole);
    try motion.place(allocator, arena.allocator(), &quads, &.{});
    try std.testing.expectEqual(@as(?usize, 1), motion.from(scrolls));
    try std.testing.expectEqual([4]f32{ 1.75, 0.5, 0, 0 }, motion.before.items[1].center);
    try std.testing.expectEqual([4]f32{ 0.5, 0, 0, 0 }, motion.before.items[1].right);
    try std.testing.expectEqual(quads[2], motion.before.items[2]);
}

test "seen in depth, every sprite needs one when the camera moves, and none when it stands" {
    var motion = SpriteMotion{};
    defer motion.deinit(allocator);
    motion.begin(false);
    const still = math.vec3(0, 0, 5);
    try std.testing.expectEqual(@as(?usize, null), motion.from(went(still, still, deep())));
    try std.testing.expectEqual(@as(?usize, 0), motion.from(went(still, math.vec3(0.2, 0, 5), deep())));
    try std.testing.expectEqual(@as(?usize, null), motion.from(went(still, math.vec3(0.2, 0, 5), flat())));
}

test "a sprite is found again where the frame's order put it, and a map's tiles go with their map" {
    var motion = SpriteMotion{};
    defer motion.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Two sprites collected first, then a map of two tiles; the map lies behind.
    const collected = [_]SpriteInstance{ quad(math.vec3(0, 0, 0), 1), quad(math.vec3(1, 0, 0), 1), quad(math.vec3(10, 2, 0), 0.5), quad(math.vec3(11, 2, 0), 0.5) };
    const order = [_]sprite_order.Keyed{ .{ .key = 0, .index = 2 }, .{ .key = 0, .index = 3 }, .{ .key = 1, .index = 0 }, .{ .key = 1, .index = 1 } };
    var drawn: [4]SpriteInstance = undefined;
    for (&drawn, order) |*instance, keyed| instance.* = collected[keyed.index];

    motion.begin(false);
    try motion.sprite(allocator, 1, 1, &at(1, 0), &at(0.5, 0), .{ 0, 0 }, .{ 1, 1 }, whole);
    try motion.place(allocator, arena.allocator(), &drawn, &order);
    try std.testing.expectEqual(@as(usize, 3), motion.first);
    try std.testing.expectEqual(@as(f32, 0.5), motion.before.items[3].center[0]);

    motion.begin(false);
    try motion.tiles(allocator, 2, 2, &at(6, 0), &at(5.75, 0.25));
    try motion.place(allocator, arena.allocator(), &drawn, &order);
    try std.testing.expectEqual(@as(usize, 0), motion.first);
    try std.testing.expectEqual([4]f32{ 9.75, 2.25, 0, 0 }, motion.before.items[0].center);
    try std.testing.expectEqual([4]f32{ 10.75, 2.25, 0, 0 }, motion.before.items[1].center);
    try std.testing.expectEqual(drawn[0].right, motion.before.items[0].right);
    try std.testing.expectEqual(drawn[2], motion.before.items[2]);
}

test "a map that turns takes its tiles back with it, and one squashed to nothing comes from nowhere" {
    var motion = SpriteMotion{};
    defer motion.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const turned = Transform{ .position = math.vec3(1, 0, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), 0.5), .scale = math.splat3(2) };
    const upright = Transform{ .position = math.vec3(1, 0, 0), .scale = math.splat3(2) };
    const now = turned.toMat4();
    const before = upright.toMat4();
    const cell = sprite_basis.fromMatrix(now, .{ 3, 1 }, .{ 0.5, 0.5 });
    const was = sprite_basis.fromMatrix(before, .{ 3, 1 }, .{ 0.5, 0.5 });
    const tile = [_]SpriteInstance{.init(cell.center, cell.right, cell.up, false, .{ 0, 0 }, .{ 1, 1 }, math.vec4(1, 1, 1, 1))};
    motion.begin(false);
    try motion.tiles(allocator, 0, 1, &now, &before);
    try motion.place(allocator, arena.allocator(), &tile, &.{});
    inline for (0..3) |axis| {
        try std.testing.expectApproxEqAbs(was.center[axis], motion.before.items[0].center[axis], 1e-5);
        try std.testing.expectApproxEqAbs(was.right[axis], motion.before.items[0].right[axis], 1e-5);
        try std.testing.expectApproxEqAbs(was.up[axis], motion.before.items[0].up[axis], 1e-5);
    }
    motion.begin(false);
    const nothing = (Transform{ .scale = math.splat3(0) }).toMat4();
    try motion.tiles(allocator, 0, 1, &nothing, &before);
    try motion.place(allocator, arena.allocator(), &tile, &.{});
    try std.testing.expectEqual(@as(usize, 0), motion.before.items.len);
}

test "a sprite that turns a page says which page it was on, and one that was not there that it showed nothing" {
    var motion = SpriteMotion{};
    defer motion.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const quads = [_]SpriteInstance{ quad(math.vec3(0, 0, 0), 1), quad(math.vec3(2, 0, 0), 1) };
    const pages = [_][4]f32{ .{ 0, 0, 0.5, 1 }, .{ 0.5, 0, 0.5, 1 } };
    // The second sprite comes in on the last frame. Nothing moves.
    for ([_]usize{ 0, 0, 1, 1 }, [_]bool{ false, true, true, true }, [_]usize{ 1, 1, 1, 2 }, [_]?usize{ null, null, 0, 1 }) |page, continues, sprites, first| {
        motion.begin(continues);
        for (0..sprites) |index| {
            const place = at(2 * @as(f32, @floatFromInt(index)), 0);
            try motion.sprite(allocator, @intCast(7 + index), index, &place, &place, .{ 0, 0 }, .{ 1, 1 }, .{ .uv_rect = pages[page], .picture = null });
        }
        try motion.place(allocator, arena.allocator(), quads[0..sprites], &.{});
        const last = went(math.vec3(0, 0, 5), math.vec3(0, 0, 5), flat());
        try std.testing.expectEqual(first, motion.from(last));
        const at_first = first orelse continue;
        try std.testing.expectEqual(if (at_first == 0) pages[0] else @as([4]f32, @splat(0)), motion.before.items[at_first].uv_rect);
        try std.testing.expectEqual(quads[at_first].center, motion.before.items[at_first].center);
    }
}
