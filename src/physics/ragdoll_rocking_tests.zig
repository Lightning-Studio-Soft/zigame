//! Tests for `ragdoll_rocking.zig`: an arm of two bars on a trunk, the speeds
//! a push gives it checked against the energy the push puts in, and what its
//! joints won't do.
const std = @import("std");
const math = @import("../math/vec.zig");
const body_plan = @import("body_plan.zig");
const rocking = @import("ragdoll_rocking.zig");

const testing = std.testing;
const allocator = testing.allocator;
const Vec = math.Vec;
const Place = body_plan.Place;
const PartSet = body_plan.PartSet;

const recover: f32 = 0.6;

/// A trunk, and an arm that hangs from it: 30 cm to the elbow, 26 below. It
/// faces +Z, so a fold of the elbow turns about -X.
fn arm() body_plan.Plan {
    var plan = body_plan.Plan{ .count = 3 };
    plan.parts[0] = bar(body_plan.no_part, math.vec3(0, 1.4, 0), 0.4, 20, .{});
    plan.parts[1] = bar(0, math.vec3(0.2, 1.4, 0), 0.3, 2.1, .{
        .along = math.vec3(0, -1, 0),
        .across = math.vec3(1, 0, 0),
        .square = math.vec3(0, 0, 1),
        .bend = .{ -2.6, 1 },
        .side = .{ -1.8, 1.8 },
        .twist = .{ -1, 1 },
    });
    plan.parts[2] = bar(1, math.vec3(0.2, 1.1, 0), 0.26, 1.3, .{
        .along = math.vec3(0, -1, 0),
        .across = math.vec3(1, 0, 0),
        .square = math.vec3(0, 0, 1),
        .bend = .{ -2.4, 0 },
        .twist = .{ -0.08, 0.08 },
    });
    return plan;
}

fn bar(above: u8, origin: Vec, length: f32, mass: f32, joint: body_plan.Joint) body_plan.Placed {
    return .{
        .row = 0,
        .bone = 0,
        .above = above,
        .origin = origin,
        .shape = .box,
        .middle = math.vec3(0, -length / 2, 0),
        .turn = math.qidentity,
        .half = .{ 0.04, length / 2, 0.05 },
        .radius = 0,
        .mass = mass,
        .joint = joint,
    };
}

fn setOf(parts: []const usize) PartSet {
    var out = PartSet.empty;
    for (parts) |part| out.set(part);
    return out;
}

const Pushed = struct {
    plan: body_plan.Plan,
    places: [body_plan.max_parts]Place,
    rock: rocking.Rock = .{},

    fn init(plan: body_plan.Plan) Pushed {
        return .{ .plan = plan, .places = plan.atRest() };
    }

    fn push(self: *Pushed, part: u8, impulse: Vec, point: Vec) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const swings = setOf(&.{ 1, 2 });
        try rocking.push(arena.allocator(), &self.rock, .{ .plan = &self.plan, .places = &self.places }, .{ .part = part, .impulse = impulse, .point = point, .swings = swings }, recover);
    }

    /// How fast `point` of part `part` goes.
    fn speedAt(self: *const Pushed, part: u8, point: Vec) Vec {
        var speed = math.vec3_zero;
        var at = part;
        while (at != body_plan.no_part and at != 0) : (at = self.plan.parts[at].above) {
            const spin = math.rotate(self.places[self.plan.parts[at].above].turn, self.rock.speed[at]);
            speed += math.cross3(spin, point - self.places[at].at);
        }
        return speed;
    }

    /// What all of it that moves holds, joules: a bar is eight equal weights a
    /// third of the way from its corners, by the square.
    fn energy(self: *const Pushed) f32 {
        var sum: f32 = 0;
        for (self.plan.list()[1..], 1..) |*part, index| {
            for (0..8) |corner| {
                var at = part.middle;
                const share = 1.0 / @sqrt(3.0);
                at += math.vec3(
                    part.half[0] * share * (if (corner & 1 == 0) @as(f32, 1) else -1),
                    part.half[1] * share * (if (corner & 2 == 0) @as(f32, 1) else -1),
                    part.half[2] * share * (if (corner & 4 == 0) @as(f32, 1) else -1),
                );
                const speed = self.speedAt(@intCast(index), self.places[index].point(at));
                sum += 0.5 * part.mass / 8 * math.dot3(speed, speed)[0];
            }
        }
        return sum;
    }
};

// An impulse on what stands still gives it half the impulse times the speed of
// the point it hits. Nothing in the solve knows that.
test "the speeds a push gives an arm hold the energy the push puts in" {
    var plan = arm();
    plan.parts[2].joint.bend = .{ -2.4, 2.4 };
    for ([_]struct { part: u8, impulse: Vec, point: Vec }{
        .{ .part = 2, .impulse = math.vec3(0, 0, -0.01), .point = math.vec3(0.2, 0.9, 0) },
        .{ .part = 1, .impulse = math.vec3(0.004, 0.002, -0.01), .point = math.vec3(0.24, 1.3, 0.05) },
        .{ .part = 2, .impulse = math.vec3(0.01, 0, 0.003), .point = math.vec3(0.16, 1.0, 0.05) },
    }) |case| {
        var pushed = Pushed.init(plan);
        // Not at rest, but folded and turned: the axes are not the world's.
        pushed.places[0].turn = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), 0.5);
        pushed.places[1].turn = math.qmul(math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.7), pushed.places[0].turn);
        pushed.places[2].at = pushed.places[1].point(math.vec3(0, -0.3, 0));
        pushed.places[2].turn = math.qmul(math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.9), pushed.places[1].turn);
        const point = pushed.places[case.part].point(case.point - plan.parts[case.part].origin);
        try pushed.push(case.part, case.impulse, point);
        const given = 0.5 * math.dot3(case.impulse, pushed.speedAt(case.part, point))[0];
        try testing.expect(given > 0);
        try testing.expectApproxEqRel(given, pushed.energy(), 0.03);
    }
}

test "a push on the side of a forearm turns the shoulder: an elbow doesn't fold sideways" {
    var pushed = Pushed.init(arm());
    try pushed.push(2, math.vec3(3, 0, 0), math.vec3(0.2, 0.95, 0));
    try testing.expectEqual(@as(f32, 0), math.length3(pushed.rock.speed[2])[0]);
    const elbow = pushed.speedAt(1, pushed.places[2].at);
    const hand = pushed.speedAt(2, math.vec3(0.2, 0.84, 0));
    try testing.expect(elbow[0] > 0.2);
    // One bar from the shoulder to the hand.
    try testing.expectApproxEqRel(elbow[0] / 0.3, hand[0] / 0.56, 1e-3);
}

test "a straight elbow that is hit where it can't fold hands the push on to the shoulder" {
    // From the front, on the forearm. A joint that bent both ways would whip:
    // the hand back, the elbow forward.
    var loose = Pushed.init(arm());
    loose.plan.parts[2].joint.bend = .{ -2.4, 2.4 };
    const point = math.vec3(0.2, 0.86, 0);
    try loose.push(2, math.vec3(0, 0, -2), point);
    try testing.expect(loose.speedAt(1, loose.places[2].at)[2] > 0.5);

    var pushed = Pushed.init(arm());
    try pushed.push(2, math.vec3(0, 0, -2), point);
    try testing.expect(pushed.speedAt(1, pushed.places[2].at)[2] < -0.5);
    try testing.expect(pushed.speedAt(2, point)[2] < -0.5);
    // It keeps the hair's breadth a joint may pass its end by.
    try testing.expect(math.length3(pushed.rock.speed[2])[0] < 0.4);
}

test "a push on what holds a limb throws the limb the other way" {
    var pushed = Pushed.init(arm());
    try pushed.push(0, math.vec3(0, 0, 30), math.vec3(0, 1.3, 0));
    const middle = math.vec3(0.2, 1.2, 0);
    const gained = pushed.speedAt(1, middle)[2];
    // No faster than the trunk was pushed out from under it: 30 over 23.4 kg.
    try testing.expect(gained < -0.3 and gained > -1.4);
}

test "a swing is widest soon, back in the clip by the time it is given, and the same at any step" {
    var coarse = rocking.Rock{ .swinging = setOf(&.{1}) };
    coarse.speed[1] = math.vec3(0, 0, 12);
    var fine = coarse;
    var widest: f32 = 0;
    var widest_at: usize = 0;
    var step: usize = 0;
    while (step < 120) : (step += 1) {
        const goes_on = rocking.advance(&coarse, recover, 1.0 / 60.0);
        for (0..4) |_| _ = rocking.advance(&fine, recover, 1.0 / 240.0);
        if (step < 30) try testing.expectApproxEqAbs(coarse.turned[1][2], fine.turned[1][2], 1e-4);
        if (coarse.turned[1][2] > widest) {
            widest = coarse.turned[1][2];
            widest_at = step + 1;
        }
        if (!goes_on) break;
    }
    try testing.expect(widest > 0.3 and widest < 0.6);
    try testing.expect(widest_at >= 4 and widest_at <= 7);
    // From 24 degrees to a sixth of one in 0.6 s.
    try testing.expect(step >= 30 and step <= 40);
    try testing.expect(!coarse.any());
}

test "two pushes add up" {
    var once = Pushed.init(arm());
    try once.push(1, math.vec3(0, 0, -0.02), math.vec3(0.2, 1.2, 0));
    var twice = once;
    try twice.push(1, math.vec3(0, 0, -0.02), math.vec3(0.2, 1.2, 0));
    for ([_]usize{ 1, 2 }) |part| {
        const single = math.length3(once.rock.speed[part])[0];
        try testing.expectApproxEqRel(2 * single, math.length3(twice.rock.speed[part])[0], 1e-3);
    }
}

test "a hundred times the push is not a hundred times the swing, and an arm never goes over its head" {
    var pushed = Pushed.init(arm());
    try pushed.push(1, math.vec3(0, 0, -2000), math.vec3(0.2, 1.15, 0));
    var widest: f32 = 0;
    while (rocking.advance(&pushed.rock, recover, 1.0 / 60.0)) {
        for (pushed.rock.turned) |turned| widest = @max(widest, math.length3(turned)[0]);
    }
    try testing.expect(widest > 0.7 and widest < 1.6);
}

test "where the clip already folds a joint, the swing takes only what room is left" {
    const plan = arm();
    var under = plan.atRest();
    // The clip has the elbow 0.2 from straight, and the swing would open it 0.5.
    under[2].turn = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.2);
    var rock = rocking.Rock{ .swinging = setOf(&.{ 1, 2 }) };
    rock.turned[1] = math.vec3(-0.4, 0, 0);
    rock.turned[2] = math.vec3(0.5, 0, 0);
    const shown = rocking.within(&rock, &plan, &under);
    try testing.expectApproxEqAbs(@as(f32, 0.2), shown[2][0], 0.02);
    try testing.expectEqual(rock.turned[1], shown[1]);
    // And the clip straightens it: there is none.
    under[2].turn = math.qidentity;
    try testing.expectApproxEqAbs(@as(f32, 0), rocking.within(&rock, &plan, &under)[2][0], 0.02);
}

test "a push with no end to it, on no part, or with no time to swing does nothing" {
    var pushed = Pushed.init(arm());
    try pushed.push(2, math.vec3(std.math.inf(f32), 0, 0), math.vec3(0.2, 1, 0));
    try pushed.push(9, math.vec3(0, 0, 5), math.vec3(0.2, 1, 0));
    try testing.expect(!pushed.rock.any());
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try rocking.push(arena.allocator(), &pushed.rock, .{ .plan = &pushed.plan, .places = &pushed.places }, .{ .part = 1, .impulse = math.vec3(0, 0, 5), .point = math.vec3_zero, .swings = setOf(&.{ 1, 2 }) }, 0);
    try testing.expect(!pushed.rock.any());
}
