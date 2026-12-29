//! What a cloth is carried along with in a fast turn (`carry.zig`): the turn that its pins make, found
//! again to the last half millimetre, with half a turn and pins in a line among them.
const std = @import("std");
const math = @import("../math/vec.zig");
const math3 = @import("math3.zig");
const carry = @import("carry.zig");
const Vec3 = math3.Vec3;

const tick: f32 = 1.0 / 60.0;
const around = 24;

/// A waist of pins, and one free point below it, turned by `angle` about `axis` and moved by `way`.
const Turned = struct {
    inv_masses: [around + 1]f32 = undefined,
    before: [around + 1]Vec3 = undefined,
    after: [around + 1]Vec3 = undefined,

    fn init(axis: math.Vec, angle: f32, way: Vec3) Turned {
        var self: Turned = .{};
        const turn = math.quatFromAxisAngle(axis, angle);
        for (&self.inv_masses, &self.before, &self.after, 0..) |*inv_mass, *before, *after, index| {
            const spot = math.rotate(math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.tau * @as(f32, @floatFromInt(index)) / around), math.vec3(0.17, 0, 0));
            const from = if (index == around) math.vec3(0.3, -0.5, 0.1) else spot;
            const to = math.rotate(turn, from);
            inv_mass.* = if (index == around) 1 else 0;
            before.* = .{ from[0] + 1, from[1] + 2, from[2] };
            after.* = .{ to[0] + 1 + way[0], to[1] + 2 + way[1], to[2] + way[2] };
        }
        return self;
    }

    fn found(self: *const Turned) carry.Carry {
        return .of(&self.inv_masses, &self.before, &self.after, tick);
    }
};

test "cloth carry: a turn up to one and a half times around in a second is felt whole" {
    try std.testing.expectEqual(0, Turned.init(math.vec3(0, 1, 0), 0.15, .{ 0.1, 0, 0 }).found().carried);
    try std.testing.expect(Turned.init(math.vec3(0, 1, 0), 0.17, .{ 0.1, 0, 0 }).found().carried > 0);
    // Pins that go somewhere without a turn carry nothing, however fast.
    try std.testing.expectEqual(0, Turned.init(math.vec3(0, 1, 0), 0, .{ 3, 0, 1 }).found().carried);
}

test "cloth carry: a faster one takes the cloth along with the rest of it, about any axis and up to half around" {
    const axes = [_]math.Vec{ math.vec3(0, 1, 0), math.vec3(0, -1, 0), math.vec3(1, 0, 0), math.vec3(0.6, 0, 0.8), math.vec3(0.48, 0.6, 0.64) };
    for (axes) |axis| for ([_]f32{ 0.5, 1.5, 3, std.math.pi }) |angle| {
        const way: Vec3 = .{ 0.05, -0.02, 0.1 };
        const turned = Turned.init(axis, angle, way);
        var turn = turned.found();
        errdefer std.debug.print("{d} about {any}: found {any}\n", .{ angle, axis, turn });
        try std.testing.expectApproxEqAbs(angle, turn.whole, 1e-3);
        try std.testing.expectApproxEqAbs(angle - carry.most_felt * tick, turn.carried, 1e-3);
        // A free point carried through the whole of it, in eight steps, ends where the figure takes it.
        turn.carried = turn.whole;
        var positions = turned.before;
        var velocities: [around + 1]Vec3 = @splat(.{ 0.3, 0, 0 });
        for (1..9) |step| turn.move(&turned.inv_masses, &positions, &velocities, tick / 8, @as(f32, @floatFromInt(step)) / 8);
        try std.testing.expectEqual(turned.before[0], positions[0]);
        // About the middle, which goes `way`; the point does not.
        const end = math3.sub(math3.sub(positions[around], turn.to), math3.sub(turned.after[around], turn.to));
        try std.testing.expect(math3.len(end) < math3.len(way) + 5e-4);
        try std.testing.expectApproxEqAbs(0.3, math3.len(velocities[around]), 1e-4);
    };
}

test "cloth carry: a waist that turns half around in one tick goes round its middle and not through it" {
    const turned = Turned.init(math.vec3(0, 1, 0), std.math.pi, .{ 0.2, 0, 0 });
    const turn = turned.found();
    for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |alpha| {
        const pose = turn.pose(alpha);
        for (turned.before[0..around], turned.after[0..around]) |before, after| {
            const middle = math3.lerp(turn.from, turn.to, alpha);
            try std.testing.expectApproxEqAbs(0.17, math3.dist(middle, pose.at(before, after)), 1e-4);
        }
        try std.testing.expect(math3.dist(turned.before[3], turn.pose(0).at(turned.before[3], turned.after[3])) < 1e-4);
        try std.testing.expect(math3.dist(turned.after[3], turn.pose(1).at(turned.before[3], turned.after[3])) < 1e-4);
    }
}

test "cloth carry: pins in a line turn with their line and by nothing about it; one alone, and what is not finite, by nothing" {
    const free = [_]f32{ 0, 0, 0, 1 };
    const line = [_]Vec3{ .{ -0.2, 1, 0 }, .{ 0, 1, 0 }, .{ 0.2, 1, 0 }, .{ 0, 0.5, 0 } };
    var swung: [4]Vec3 = undefined;
    for (&swung, line) |*to, from| to.* = .{ 0, 1, -from[0] };
    const turn = carry.Carry.of(&free, &line, &swung, tick);
    try std.testing.expectApproxEqAbs(std.math.pi / 2.0, turn.whole, 1e-2);
    try std.testing.expectApproxEqAbs(1, @abs(turn.axis[1]), 1e-3);
    try std.testing.expectEqual(0, carry.Carry.of(&free, &line, &line, tick).carried);
    try std.testing.expectEqual(0, carry.Carry.of(&.{ 0, 1, 1, 1 }, &line, &swung, tick).carried);
    swung[1] = .{ std.math.nan(f32), 0, 0 };
    try std.testing.expectEqual(0, carry.Carry.of(&free, &line, &swung, tick).carried);
    swung[1] = .{ std.math.inf(f32), 0, 0 };
    try std.testing.expectEqual(0, carry.Carry.of(&free, &line, &swung, tick).carried);
}
