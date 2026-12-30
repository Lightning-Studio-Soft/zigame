//! What a cloth is carried along with in a fast turn (`carry.zig`): the turn that its pins make, found
//! again to the last half millimetre, with half a turn and pins in a line among them.
const std = @import("std");
const math = @import("../math/vec.zig");
const math3 = @import("math3.zig");
const carry = @import("carry.zig");
const Vec3 = math3.Vec3;

const tick: f32 = 1.0 / 60.0;
const around = 24;
const still: [around + 1]Vec3 = @splat(math3.zero);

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
        return .of(&self.inv_masses, &self.before, &self.after, &still, tick);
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
    const turn = carry.Carry.of(&free, &line, &swung, still[0..4], tick);
    try std.testing.expectApproxEqAbs(std.math.pi / 2.0, turn.whole, 1e-2);
    try std.testing.expectApproxEqAbs(1, @abs(turn.axis[1]), 1e-3);
    try std.testing.expectEqual(0, carry.Carry.of(&free, &line, &line, still[0..4], tick).carried);
    try std.testing.expectEqual(0, carry.Carry.of(&.{ 0, 1, 1, 1 }, &line, &swung, still[0..4], tick).carried);
    swung[1] = .{ std.math.nan(f32), 0, 0 };
    try std.testing.expectEqual(0, carry.Carry.of(&free, &line, &swung, still[0..4], tick).carried);
    swung[1] = .{ std.math.inf(f32), 0, 0 };
    try std.testing.expectEqual(0, carry.Carry.of(&free, &line, &swung, still[0..4], tick).carried);
}

test "cloth carry: pins in a line that a figure turns half around go round upright, as the cloth on them does" {
    const free = [_]f32{ 0, 0, 0, 1 };
    const line = [_]Vec3{ .{ -0.2, 1, 0 }, .{ 0, 1, 0 }, .{ 0.2, 1, 0 }, .{ 0, 0.5, 0 } };
    for ([_]f32{ 0.98, 0.999, 1, 1.001, 1.02 }) |half| {
        const angle = std.math.pi * half;
        var turned: [4]Vec3 = undefined;
        // Behind the figure, so the line goes somewhere too.
        for (&turned, line) |*to, from| {
            const spot = math.rotate(math.quatFromAxisAngle(math.vec3(0, 1, 0), angle), math.vec3(from[0], from[1], -0.2));
            to.* = .{ spot[0], spot[1], spot[2] };
        }
        const turn = carry.Carry.of(&free, &line, &turned, still[0..4], tick);
        errdefer std.debug.print("{d} of half a turn: found {any}\n", .{ half, turn });
        try std.testing.expectApproxEqAbs(1, @abs(turn.axis[1]), 1e-4);
        try std.testing.expectApproxEqAbs(@min(angle, std.math.tau - angle), turn.whole, 1e-2);
    }
}

test "cloth carry: a skirt goes on the way the figure runs while that turns, and a cape behind one that spins goes round" {
    const upright = math.vec3(0, 1, 0);
    const running: Vec3 = .{ 0, 0, 4 };
    const runs = Turned.init(upright, std.math.pi / 2.0, math3.scale(running, tick));
    // Spinning at that speed takes pins 20 cm behind the middle of the figure round with it.
    const spins = Turned.init(upright, std.math.pi / 2.0, .{ -0.2, 0, 0.2 });
    const round: Vec3 = .{ -0.2 * (std.math.pi / 2.0) / tick, 0, 0 };
    for ([_]struct { turned: Turned, goes: Vec3, then: Vec3 }{
        .{ .turned = runs, .goes = running, .then = running },
        .{ .turned = spins, .goes = round, .then = .{ 0, 0, math3.len(round) } },
    }) |case| {
        var velocities: [around + 1]Vec3 = @splat(case.goes);
        const turn = carry.Carry.of(&case.turned.inv_masses, &case.turned.before, &case.turned.after, &velocities, tick);
        var positions = case.turned.before;
        for (1..9) |step| turn.move(&case.turned.inv_masses, &positions, &velocities, tick / 8, @as(f32, @floatFromInt(step)) / 8);
        errdefer std.debug.print("it went {any}, goes {any} and should go {any}\n", .{ case.goes, velocities[around], case.then });
        // What it does not feel of the turn is a tenth of it here.
        try std.testing.expect(math3.dist(velocities[around], case.then) < 0.2 * math3.len(case.goes));
    }
}

test "cloth carry: a cape comes along with a figure that turns on its heel and runs back" {
    const upright = math.vec3(0, 1, 0);
    const inv_masses = [_]f32{ 0, 0, 0, 1 };
    const cape = [_]Vec3{ .{ -0.2, 1, -0.2 }, .{ 0, 1, -0.2 }, .{ 0.2, 1, -0.2 }, .{ 0, 0.5, -0.2 } };
    for ([_]usize{ 2, 3, 4 }) |ticks| {
        var velocities: [4]Vec3 = @splat(.{ 0, 0, 4 });
        var positions = cape;
        var before = cape;
        var way = math3.zero;
        for (1..ticks + 1) |now| {
            const turned = math.quatFromAxisAngle(upright, std.math.pi * @as(f32, @floatFromInt(now)) / @as(f32, @floatFromInt(ticks)));
            const ahead = math.rotate(turned, math.vec3(0, 0, 4 * tick));
            way = math3.add(way, .{ ahead[0], ahead[1], ahead[2] });
            var after: [4]Vec3 = undefined;
            for (&after, cape) |*to, from| {
                const spot = math.rotate(turned, math.vec3(from[0], from[1], from[2]));
                to.* = math3.add(way, .{ spot[0], spot[1], spot[2] });
            }
            const turn = carry.Carry.of(&inv_masses, &before, &after, &velocities, tick);
            for (1..9) |step| turn.move(&inv_masses, &positions, &velocities, tick / 8, @as(f32, @floatFromInt(step)) / 8);
            before = after;
        }
        errdefer std.debug.print("after a turn in {d} ticks it goes {any}\n", .{ ticks, velocities[3] });
        // All but the nine degrees a tick that it feels, 36 of the 180 in four.
        try std.testing.expect(velocities[3][2] < 4 * @cos(std.math.pi * 0.78));
    }
}
