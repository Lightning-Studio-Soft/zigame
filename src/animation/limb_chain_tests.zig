//! Tests for `limb_chain.zig`: long chains that bend in one curve, fold, and
//! keep every joint within what it allows.
const std = @import("std");
const math = @import("../math/vec.zig");
const body_plan = @import("../physics/body_plan.zig");
const limb_chain = @import("limb_chain.zig");
const limb_ik = @import("limb_ik.zig");

const Chain = limb_chain.Chain;
const Vec = math.Vec;
const expect = std.testing.expect;

/// Joints a tenth of a metre apart, straight back from a metre up.
const Tail = struct {
    world: [limb_chain.max_bends + 1]math.Mat = undefined,
    joints: [limb_chain.max_bends + 1]u32 = undefined,
    locals: [limb_chain.max_bends + 1]math.Quat = @splat(math.qidentity),
    count: usize,

    fn init(bends: usize) Tail {
        var self = Tail{ .count = bends + 1 };
        for (0..self.count) |index| {
            self.world[index] = math.translationV(math.vec3(0, 1, -0.1 * @as(f32, @floatFromInt(index))));
            self.joints[index] = @intCast(index);
        }
        return self;
    }

    /// Each joint hinged on the one before: `bend` about X, `side` about Y,
    /// `twist` along it.
    fn ranges(self: *const Tail, bend: [2]f32, side: [2]f32, twist: [2]f32) limb_chain.Ranges {
        var out = limb_chain.Ranges{};
        for (1..self.count) |index| {
            out.rows[out.count] = .{ .bone = @intCast(index), .above = @intCast(index - 1), .joint = .{
                .along = math.vec3(0, 0, -1),
                .across = math.vec3(1, 0, 0),
                .square = math.vec3(0, -1, 0),
                .bend = bend,
                .side = side,
                .twist = twist,
            } };
            out.count += 1;
        }
        return out;
    }

    fn chain(self: *const Tail, known: ?*const limb_chain.Ranges) Chain {
        return Chain.init(self.world[0..self.count], self.world[0..self.count], self.joints[0..self.count], self.locals[0..self.count], .{}, math.vec3_zero, std.math.pi, known);
    }
};

/// How far joint `index` turns from the one before it, radians.
fn turnOf(chain: *const Chain, index: usize) f32 {
    return 2 * std.math.acos(std.math.clamp(@abs(chain.locals[index][3]), 0, 1));
}

fn gapTo(chain: *const Chain, goal: Vec) f32 {
    return math.length3(chain.end() - goal)[0];
}

/// The most and the mean any joint but the first turns.
fn spread(chain: *const Chain) struct { most: f32, mean: f32 } {
    var most: f32 = 0;
    var sum: f32 = 0;
    for (1..chain.count) |index| {
        most = @max(most, turnOf(chain, index));
        sum += turnOf(chain, index);
    }
    return .{ .most = most, .mean = sum / @as(f32, @floatFromInt(chain.count - 1)) };
}

const goals = [_]Vec{
    math.vec3(0.5, 1.3, -0.8),
    math.vec3(0, 1.9, -0.5),
    math.vec3(-0.6, 0.4, -0.2),
    math.vec3(0.05, 1.02, -0.6),
    math.vec3(0.3, 1.1, 0.4),
    math.vec3(0, 0.1, 0),
};

test "a long chain ends where it is asked to, in one curve" {
    for ([_]usize{ 7, 12, 24 }) |bends| {
        const tail = Tail.init(bends);
        const long = @as(f32, @floatFromInt(bends)) * 0.1;
        for (goals, 0..) |goal, index| {
            errdefer std.debug.print("\n[chain] {d} bones, goal {d}\n", .{ bends, index });
            const there = math.vec3(0, 1, 0) + (goal - math.vec3(0, 1, 0)) * math.splat3(long / 1.2);
            var chain = tail.chain(null);
            chain.reach(there);
            errdefer std.debug.print("off by {d:.4}, turns {any}\n", .{ gapTo(&chain, there), spread(&chain) });
            std.debug.print("\n[chain] {d} bones, goal {d}: off by {d:.5}, most {d:.3} mean {d:.3}", .{ bends, index, gapTo(&chain, there), spread(&chain).most, spread(&chain).mean });
            try expect(gapTo(&chain, there) < long * 2e-3);
        }
    }
}

test "a straight chain folds when its end has to come nearer" {
    const tail = Tail.init(12);
    var chain = tail.chain(null);
    const goal = math.vec3(0, 1, -0.5);
    chain.reach(goal);
    std.debug.print("\n[chain] folded: off by {d:.5}, most {d:.3} mean {d:.3}", .{ gapTo(&chain, goal), spread(&chain).most, spread(&chain).mean });
    try expect(gapTo(&chain, goal) < 1.2 * 2e-3);
}

test "out of reach it points at the goal, straight" {
    const tail = Tail.init(12);
    var chain = tail.chain(null);
    chain.reach(math.vec3(3, 1, 0));
    std.debug.print("\n[chain] far: end {any}", .{chain.end()});
    try expect(math.length3(chain.end() - math.vec3(1.2, 1, 0))[0] < 0.02);
}

test "no joint turns farther than it goes, and the others make up for it" {
    const tail = Tail.init(12);
    const degree = std.math.degreesToRadians(1.0);
    const known = tail.ranges(.{ -20 * degree, 20 * degree }, .{ -10 * degree, 10 * degree }, .{ -5 * degree, 5 * degree });
    for (goals, 0..) |goal, index| {
        var chain = tail.chain(&known);
        chain.reach(goal);
        std.debug.print("\n[chain] limited, goal {d}: off by {d:.5}, most {d:.3} mean {d:.3}", .{ index, gapTo(&chain, goal), spread(&chain).most, spread(&chain).mean });
        for (1..chain.count) |joint| {
            const bent = known.of(@intCast(joint)).?.joint.bentBy(chain.locals[joint]);
            errdefer std.debug.print("\ngoal {d}, joint {d}: {any}\n", .{ index, joint, bent });
            try expect(@abs(bent.bend) < 20.1 * degree and @abs(bent.side) < 10.1 * degree and @abs(bent.twist) < 5.1 * degree);
        }
    }
}

test "the goal moves a little, the chain moves a little" {
    const tail = Tail.init(16);
    const degree = std.math.degreesToRadians(1.0);
    const known = tail.ranges(.{ -35 * degree, 35 * degree }, .{ -35 * degree, 35 * degree }, .{ -10 * degree, 10 * degree });
    for ([_]?*const limb_chain.Ranges{ null, &known }) |limits| {
        var before: ?Chain = null;
        var widest: f32 = 0;
        for (0..240) |step| {
            const angle = @as(f32, @floatFromInt(step)) * std.math.tau / 240.0;
            const goal = math.vec3(0.5 * @sin(angle), 1 + 0.4 * @cos(angle), -0.9 - 0.3 * @sin(2 * angle));
            var chain = tail.chain(limits);
            chain.reach(goal);
            if (before) |*last| for (chain.places[0 .. chain.count + 1], last.places[0 .. chain.count + 1]) |now, was| {
                widest = @max(widest, math.length3(now - was)[0]);
            };
            before = chain;
        }
        std.debug.print("\n[chain] a joint moves {d:.4} m at most while the goal moves 0.013 to 0.021", .{widest});
        try expect(widest < 0.05);
    }
}
