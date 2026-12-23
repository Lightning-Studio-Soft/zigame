//! What `world_motion.zig` remembers from one frame to the next, without a
//! device: which particle a slot's past belongs to, and when nothing can be
//! measured from. What it hands the GPU is drawn in `velocity_render_tests.zig`.
const std = @import("std");
const world_motion = @import("world_motion.zig");
const math = @import("../math/vec.zig");

const Motion = world_motion.Motion;
const allocator = std.testing.allocator;

fn at(x: f32) math.Mat {
    return math.translationV(math.vec3(x, 0, 0));
}

test "a mesh particle is measured from where it was; one born into its slot since is not" {
    var before = [_]world_motion.Place{ .{ .matrix = at(1), .age = 0.5, .frame = 7 }, .{ .matrix = at(2), .age = 1.5, .frame = 7 }, .{ .matrix = at(3), .age = 0.2, .frame = 5 } };
    var now: [4]world_motion.Place = @splat(.{ .matrix = math.identity(), .age = 0 });
    const places = world_motion.Particles{ .now = &now, .before = &before, .frame = 8 };
    // Older than it was: the same particle.
    try std.testing.expectEqual(at(1), places.step(0, 0.6, at(1.5)));
    // Younger: another one took the slot.
    try std.testing.expectEqual(at(9), places.step(1, 0.1, at(9)));
    // Not drawn on the last frame: no past either.
    try std.testing.expectEqual(at(4), places.step(2, 0.3, at(4)));
    // A slot the last frame did not have.
    try std.testing.expectEqual(at(6), places.step(3, 0.3, at(6)));
    try std.testing.expectEqual(@as(u64, 8), now[0].frame);
    try std.testing.expectEqual(at(1.5), now[0].matrix);
}

test "a frame that does not follow the last one, or keeps nothing, cannot be measured from" {
    var motion = Motion{};
    defer motion.deinit(allocator);
    // The first frame has nothing before it.
    motion.beginFrame(allocator, true, false);
    try std.testing.expect(!motion.kept);
    motion.kept = true;
    motion.beginFrame(allocator, true, true);
    try std.testing.expect(motion.kept);
    // Another world, or a frame missed.
    motion.beginFrame(allocator, true, false);
    try std.testing.expect(!motion.kept);
    motion.kept = true;
    // No motion vectors asked for.
    motion.beginFrame(allocator, false, false);
    try std.testing.expect(!motion.kept);
}
