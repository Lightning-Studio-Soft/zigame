//! **Chains longer than a limb** (docs/RENDERING.md → "Limb IK" → "Long
//! chains"): a spine that stoops, a tail that points, a tentacle that reaches.
//!
//! Every joint takes a share of the way, so the chain bends in one curve
//! instead of a hook at its tip; and where a limb says so (`limits`) none turns
//! farther than its joint in the model's body goes (docs/PHYSICS.md → "A body
//! from a skeleton"), the clip's own bend always allowed.
//!
//! Each pass asks which turns of all the joints together take the end toward
//! the goal with the least turning in all (damped least squares over ball
//! joints: one system of three equations, however long the chain). A joint that
//! may not turn that far turns as far as it may, and all of them are asked for
//! that much more: those that can make up for it. No joint is ever left out,
//! so what comes of two goals that are near each other is as near. Nothing is
//! kept from one frame to the next: one pose and one goal make one chain, on
//! every machine.
const std = @import("std");
const math = @import("../math/vec.zig");
const body_plan = @import("../physics/body_plan.zig");
const limb_ik = @import("limb_ik.zig");

const Quat = math.Quat;
const Vec = math.Vec;

/// Most bones one chain bends above its end.
pub const max_bends = 24;
/// Passes at most, how many that hardly help it goes on for, and how often one
/// pass asks for what the joints at their limits left.
pub const passes = 24;
const vain_passes = 3;
const asks = 6;
/// The end is there when it is this share of the chain's length from its goal.
pub const near_enough: f32 = 1e-4;
/// The most one joint turns in one pass, radians.
const turn_a_pass: f32 = 0.5;
/// How far the end is taken in one pass, of the chain's length.
const step_a_pass: f32 = 0.25;
/// Keeps a pass calm where no small turn moves the end the way it has to go.
const damping: f32 = 1e-3;

/// How far one bone turns against the bone the part above hangs on, in the
/// model's own space.
pub const Range = struct {
    bone: u32,
    above: u32,
    joint: body_plan.Joint,
};

/// The joints of a character's body, beside the entity (a hidden side table)
/// while one of its limbs keeps within them.
pub const Ranges = struct {
    rows: [body_plan.max_parts]Range = undefined,
    count: u32 = 0,
    /// Of the rows, never 0: what tells a cache of poses two bodies apart
    /// (`limb_ik.Solve.ranges`).
    digest: u32 = 1,

    /// The range of `bone`, or null when no part of the body hangs on it.
    pub fn of(self: *const Ranges, bone: u32) ?*const Range {
        for (self.rows[0..@min(self.count, self.rows.len)]) |*row| if (row.bone == bone) return row;
        return null;
    }
};

/// The joints of `plan`, which stands in the space its entity sees
/// (`import_root` applied), for the space the limbs are solved in.
pub fn rangesOf(plan: *const body_plan.Plan, import_root: math.Mat) Ranges {
    const back = limb_ik.conjugate(limb_ik.rotationOf(import_root));
    var out = Ranges{};
    var hash = std.hash.Wyhash.init(0x11b2);
    for (plan.list()) |*part| {
        if (part.above == body_plan.no_part) continue;
        var joint = part.joint;
        joint.along = math.rotate(back, joint.along);
        joint.across = math.rotate(back, joint.across);
        joint.square = math.rotate(back, joint.square);
        const row = Range{ .bone = part.bone, .above = plan.parts[part.above].bone, .joint = joint };
        hash.update(std.mem.asBytes(&[_]u32{ row.bone, row.above }));
        for ([_]Vec{ joint.along, joint.across, joint.square }) |axis| hash.update(std.mem.asBytes(&limb_ik.lanesOf(axis)));
        for ([_][2]f32{ joint.bend, joint.side, joint.twist }) |range| hash.update(std.mem.asBytes(&range));
        out.rows[out.count] = row;
        out.count += 1;
    }
    out.digest = @as(u32, @truncate(hash.final())) | 1;
    return out;
}

/// How far a joint of the chain turns, as the solver asks it: against the bone
/// its part of the body hangs on, or against the bone right above it.
const Limit = struct {
    /// Its range, as wide as the clip has it bent already.
    joint: body_plan.Joint,
    /// How its bone stands at rest, and the bone its turn is measured against.
    rest: Quat,
    above_rest: Quat,
    /// That bone in the chain, or null when it is above it: then `above_turn`
    /// is how it stands.
    above: ?usize,
    above_turn: Quat = math.qidentity,
};

/// A chain that is being bent, in the model's space.
pub const Chain = struct {
    /// How many joints bend; the end is one more.
    count: usize = 0,
    /// Where the first joint is, and how the bone above it stands.
    start: Vec = math.vec3_zero,
    holder: Quat = math.qidentity,
    /// Each joint's own turn: now, and the clip's.
    locals: [max_bends]Quat = @splat(math.qidentity),
    clips: [max_bends]Quat = @splat(math.qidentity),
    /// From each joint to the next, in the frame that turns with it.
    bones: [max_bends]Vec = @splat(math.vec3_zero),
    limits: [max_bends]?Limit = @splat(null),
    /// Each joint's share of one of those, where a body has fewer joints than
    /// the chain has bones.
    shares: [max_bends]?Limit = @splat(null),
    /// The most each turns from the clip's, radians.
    bend: f32 = std.math.pi,
    /// How each stands and where it is, the end's place last (`settle`).
    turns: [max_bends]Quat = @splat(math.qidentity),
    places: [max_bends + 1]Vec = @splat(math.vec3_zero),

    /// The chain `joints` (root first, the end last) of a pose whose world
    /// matrices are `world`. `tip` is the point that goes to the goal, from the
    /// end's joint, in the model's space.
    pub fn init(world: []const math.Mat, rest: []const math.Mat, joints: []const u32, locals: []const Quat, holder: Holder, tip: Vec, bend: f32, ranges: ?*const Ranges) Chain {
        var self = Chain{ .count = joints.len - 1, .holder = holder.now, .bend = bend };
        self.start = limb_ik.positionOf(world[joints[0]]);
        for (joints[0..self.count], joints[1..], 0..) |joint, next, index| {
            self.locals[index] = locals[index];
            self.clips[index] = locals[index];
            var bone = limb_ik.positionOf(world[next]) - limb_ik.positionOf(world[joint]);
            // The end goes with the last joint, so what touches does too.
            if (index + 1 == self.count) bone += tip;
            self.turns[index] = limb_ik.rotationOf(world[joint]);
            self.bones[index] = math.rotate(limb_ik.conjugate(self.turns[index]), bone);
        }
        if (ranges) |known| self.keepWithin(known, world, rest, joints, holder);
        self.settle();
        return self;
    }

    /// The bone above the first joint: how it stands, and stands at rest.
    pub const Holder = struct { now: Quat = math.qidentity, rest: Quat = math.qidentity };

    /// Every joint within its range of `known`. A body has a joint for several
    /// bones of a long tail: each of them has its even share of it, or they
    /// would fold between two that may not. The bones past its last joint go
    /// as far as those above.
    fn keepWithin(self: *Chain, known: *const Ranges, world: []const math.Mat, rest: []const math.Mat, joints: []const u32, holder: Holder) void {
        var shared: ?struct { joint: body_plan.Joint, by: usize } = null;
        var done: usize = 0;
        for (joints[0..self.count], 0..) |joint, index| {
            const range = known.of(joint) orelse continue;
            // They are of the model it drew a step ago, which had more bones.
            if (range.above >= rest.len) continue;
            const above = std.mem.indexOfScalar(u32, joints[0..index], range.above);
            self.limits[index] = self.allowing(index, .{
                .joint = range.joint,
                .rest = limb_ik.rotationOf(rest[joint]),
                .above_rest = limb_ik.rotationOf(rest[range.above]),
                .above = above,
                .above_turn = limb_ik.rotationOf(world[range.above]),
            });
            const from = if (above) |place| place + 1 else 0;
            shared = .{ .joint = range.joint, .by = index + 1 - from };
            if (from < index) for (from..index + 1) |place| self.giveShare(place, &range.joint, index + 1 - from, rest, joints, holder);
            done = index + 1;
        }
        const last = shared orelse return;
        for (done..self.count) |place| self.giveShare(place, &last.joint, last.by, rest, joints, holder);
    }

    /// Joint `index` turns against the bone right above it by one of `by` even
    /// shares of `joint`.
    fn giveShare(self: *Chain, index: usize, joint: *const body_plan.Joint, by: usize, rest: []const math.Mat, joints: []const u32, holder: Holder) void {
        const along = limb_ik.normalized(limb_ik.positionOf(rest[joints[index + 1]]) - limb_ik.positionOf(rest[joints[index]]));
        var bends = across(joint.across, along);
        if (math.length3(bends)[0] < 0.1) bends = across(joint.square, along);
        const each: [2]f32 = @splat(1 / @as(f32, @floatFromInt(by)));
        var own = body_plan.Joint{ .along = along, .across = limb_ik.normalized(bends) };
        own.square = math.cross3(along, own.across);
        for ([_]*[2]f32{ &own.bend, &own.side, &own.twist }, [_][2]f32{ joint.bend, joint.side, joint.twist }) |to, whole| {
            for (to, whole, each) |*lane, value, part| lane.* = value * part;
        }
        self.shares[index] = self.allowing(index, .{
            .joint = own,
            .rest = limb_ik.rotationOf(rest[joints[index]]),
            .above_rest = if (index == 0) holder.rest else limb_ik.rotationOf(rest[joints[index - 1]]),
            .above = if (index == 0) null else index - 1,
            .above_turn = holder.now,
        });
    }

    /// `limit`, as wide as the clip has joint `index` bent already.
    fn allowing(self: *const Chain, index: usize, limit: Limit) Limit {
        var out = limit;
        const clip = limit.joint.bentBy(self.against(&limit, self.turns[index]));
        out.joint.bend = holding(limit.joint.bend, clip.bend);
        out.joint.side = holding(limit.joint.side, clip.side);
        out.joint.twist = holding(limit.joint.twist, clip.twist);
        return out;
    }

    /// How long it is.
    pub fn length(self: *const Chain) f32 {
        var sum: f32 = 0;
        for (self.bones[0..self.count]) |bone| sum += math.length3(bone)[0];
        return sum;
    }

    /// Where its end is.
    pub fn end(self: *const Chain) Vec {
        return self.places[self.count];
    }

    /// Bend it until its end is at `goal`, or as near as its joints let it.
    pub fn reach(self: *Chain, goal: Vec) void {
        const whole = self.length();
        if (!(whole > 1e-9)) return;
        const way = goal - self.start;
        const distance = math.length3(way)[0];
        const most = whole * 0.9999;
        const there = if (distance > most) self.start + way * math.splat3(most / distance) else goal;
        self.fold(there, whole);
        var last = std.math.inf(f32);
        var vain: u32 = 0;
        for (0..passes) |_| {
            var left = there - self.end();
            const gap = math.length3(left)[0];
            if (!(gap > whole * near_enough)) return;
            vain = if (gap > 0.99 * last) vain + 1 else 0;
            if (vain == vain_passes) return;
            last = gap;
            if (gap > whole * step_a_pass) left *= math.splat3(whole * step_a_pass / gap);
            self.step(left);
        }
    }

    /// The turn of a bone that stands as `turned`, against its part above.
    fn against(self: *const Chain, limit: *const Limit, turned: Quat) Quat {
        const above = if (limit.above) |index| self.turns[index] else limit.above_turn;
        const own = math.qmul(limb_ik.conjugate(limit.rest), turned);
        return math.qmul(own, limb_ik.conjugate(math.qmul(limb_ik.conjugate(limit.above_rest), above)));
    }

    /// Every joint where its turn puts it, root first, each brought back that
    /// went farther than it goes.
    fn settle(self: *Chain) void {
        var above = self.holder;
        var at = self.start;
        for (0..self.count) |index| {
            self.places[index] = at;
            _ = self.bringBack(index, above);
            self.turns[index] = unit(math.qmul(self.locals[index], above));
            at += math.rotate(self.turns[index], self.bones[index]);
            above = self.turns[index];
        }
        self.places[self.count] = at;
    }

    /// Whether joint `index` had gone too far; it no longer has.
    fn bringBack(self: *Chain, index: usize, holder: Quat) bool {
        var back = false;
        const clip = self.clips[index];
        const angle = 2 * std.math.acos(std.math.clamp(@abs(@reduce(.Add, clip * self.locals[index])), 0, 1));
        if (angle > self.bend + 1e-4) {
            self.locals[index] = limb_ik.slerpShort(clip, self.locals[index], self.bend / angle);
            back = true;
        }
        for ([_]*const ?Limit{ &self.shares[index], &self.limits[index] }) |limit| {
            if (limit.*) |*within| back = self.bringWithin(index, holder, within) or back;
        }
        return back;
    }

    fn bringWithin(self: *Chain, index: usize, holder: Quat, limit: *const Limit) bool {
        const bent = limit.joint.bentBy(self.against(limit, math.qmul(self.locals[index], holder)));
        const kept = body_plan.Bent{
            .bend = std.math.clamp(bent.bend, limit.joint.bend[0], limit.joint.bend[1]),
            .side = std.math.clamp(bent.side, limit.joint.side[0], limit.joint.side[1]),
            .twist = std.math.clamp(bent.twist, limit.joint.twist[0], limit.joint.twist[1]),
        };
        const over = @abs(bent.bend - kept.bend) + @abs(bent.side - kept.side) + @abs(bent.twist - kept.twist);
        if (!(over > 1e-4)) return false;
        const above = if (limit.above) |other| self.turns[other] else limit.above_turn;
        const above_own = math.qmul(limb_ik.conjugate(limit.above_rest), above);
        const turned = math.qmul(limit.rest, math.qmul(limit.joint.turnOf(kept), above_own));
        self.locals[index] = unit(math.qmul(turned, limb_ik.conjugate(holder)));
        return true;
    }

    /// Turn joint `index` by `delta`, about axes of the model's space.
    fn turnBy(self: *Chain, index: usize, delta: Quat) void {
        self.locals[index] = limb_ik.applyWorldDelta(self.locals[index], self.aboveOf(index), delta);
    }

    /// How the bone above joint `index` stands.
    fn aboveOf(self: *const Chain, index: usize) Quat {
        return if (index == 0) self.holder else self.turns[index - 1];
    }

    /// How much of `turn` (about an axis of the model's space, as long as its
    /// angle) joint `index` may make from where it is.
    fn allowed(self: *Chain, index: usize, turn: Vec) Vec {
        const was = self.locals[index];
        defer self.locals[index] = was;
        self.turnBy(index, turning(turn));
        if (!self.bringBack(index, self.aboveOf(index))) return turn;
        const made = math.qmul(limb_ik.conjugate(self.turns[index]), math.qmul(self.locals[index], self.aboveOf(index)));
        const sine = math.length3(made)[0];
        if (!(sine > 1e-9)) return math.vec3_zero;
        const angle = 2 * std.math.atan2(sine, @abs(made[3]));
        return made * math.splat3((if (made[3] < 0) -angle else angle) / sine);
    }

    /// A straight chain whose end has to come nearer has no turn to begin with:
    /// every joint sees the end and the goal the same way. It starts bent to
    /// one side, by half of what an even curve that short is bent in all.
    fn fold(self: *Chain, there: Vec, whole: f32) void {
        const needed = curve(math.length3(there - self.start)[0] / whole);
        const has = curve(self.span() / whole);
        if (!(needed > has)) return;
        self.* = self.folded(self.foldAxis(), 0.5 * (needed - has) / @as(f32, @floatFromInt(self.count)));
    }

    /// What it folds about. It has to be the same for goals that are near each
    /// other, or the chain would leap from one side to the other: so it comes
    /// from the chain alone. The way it is bent already; a straight one curls
    /// up, or stoops forward, unless its joints hardly go that way.
    fn foldAxis(self: *const Chain) Vec {
        const along = limb_ik.normalized(self.end() - self.start);
        var side = across(math.vec3(1, 0, 0), along);
        if (math.length3(side)[0] < 0.2) side = across(math.vec3(0, 1, 0), along);
        side = limb_ik.normalized(side);
        const each = curve(0.7) / @as(f32, @floatFromInt(self.count));
        const now = self.span();
        if (now - self.folded(side, each).span() < 0.5 * (now - self.folded(side, -each).span())) side = -side;
        var bent = math.vec3_zero;
        for (1..self.count) |index| {
            const before = limb_ik.normalized(self.places[index] - self.places[index - 1]);
            bent += math.cross3(before, limb_ik.normalized(self.places[index + 1] - self.places[index]));
        }
        return limb_ik.normalized(side * math.splat3(0.2) + bent);
    }

    /// From its first joint to its end, straight.
    fn span(self: *const Chain) f32 {
        return math.length3(self.end() - self.start)[0];
    }

    fn folded(self: *const Chain, axis: Vec, each: f32) Chain {
        var out = self.*;
        const turn = math.quatFromNormAxisAngle(axis, each);
        for (0..self.count) |index| out.turnBy(index, turn);
        out.settle();
        return out;
    }

    /// One pass: the end goes about `left`, by the least turning.
    fn step(self: *Chain, left: Vec) void {
        // Joint `n` turned by a small `t` moves the end by `t × lever`. Of all
        // turns that add up to `left`, the smallest are `lever × force`, where
        // `(Σ |lever|² − lever leverᵀ) force = left`.
        var levers: [max_bends]Vec = undefined;
        var straight = math.vec3_zero;
        var crossed = math.vec3_zero;
        var total: f32 = 0;
        for (levers[0..self.count], self.places[0..self.count]) |*slot, place| {
            const lever = self.end() - place;
            slot.* = lever;
            const square = math.dot3(lever, lever)[0];
            total += square;
            straight += math.splat3(square) - lever * lever;
            crossed -= math.vec3(lever[1] * lever[2], lever[2] * lever[0], lever[0] * lever[1]);
        }
        straight += math.splat3(total * damping + 1e-12);
        var force = solved(straight, crossed, left);
        // A long way needs turns too large to add up so: a part of it.
        var most: f32 = 0;
        for (levers[0..self.count]) |lever| most = @max(most, math.length3(math.cross3(lever, force))[0]);
        const share = math.splat3(if (most > turn_a_pass) turn_a_pass / most else 1);
        force *= share;
        var turns: [max_bends]Vec = @splat(math.vec3_zero);
        for (0..asks) |_| {
            var rest = left * share;
            for (turns[0..self.count], levers[0..self.count], 0..) |*turn, lever, index| {
                turn.* = self.allowed(index, atMost(math.cross3(lever, force), 2 * turn_a_pass));
                rest -= math.cross3(turn.*, lever);
            }
            if (!(math.length3(rest)[0] > 0.02 * math.length3(left * share)[0])) break;
            force += solved(straight, crossed, rest);
        }
        for (turns[0..self.count], 0..) |turn, index| self.turnBy(index, turning(turn));
        self.settle();
    }
};

fn atMost(turn: Vec, most: f32) Vec {
    const long = math.length3(turn)[0];
    return if (long > most) turn * math.splat3(most / long) else turn;
}

/// The turn about the axis `turn`, by as many radians as it is long.
fn turning(turn: Vec) Quat {
    const angle = math.length3(turn)[0];
    if (!(angle > 1e-7)) return math.qidentity;
    return math.quatFromNormAxisAngle(turn * math.splat3(1 / angle), angle);
}

/// The vector a symmetric matrix takes to `to`: `straight` its diagonal,
/// `crossed` the entries off it (yz, zx, xy).
fn solved(straight: Vec, crossed: Vec, to: Vec) Vec {
    const row_x = math.vec3(straight[0], crossed[2], crossed[1]);
    const row_y = math.vec3(crossed[2], straight[1], crossed[0]);
    const row_z = math.vec3(crossed[1], crossed[0], straight[2]);
    const of_x = math.cross3(row_y, row_z);
    const of_y = math.cross3(row_z, row_x);
    const of_z = math.cross3(row_x, row_y);
    const volume = math.dot3(row_x, of_x)[0];
    if (!(@abs(volume) > 1e-30)) return math.vec3_zero;
    return (of_x * math.splat3(to[0]) + of_y * math.splat3(to[1]) + of_z * math.splat3(to[2])) * math.splat3(1 / volume);
}

/// `range`, widened to hold `at`.
fn holding(range: [2]f32, at: f32) [2]f32 {
    return .{ @min(range[0], at), @max(range[1], at) };
}

/// About how far an even curve turns in all whose ends are `chord` of its own
/// length apart, radians.
fn curve(chord: f32) f32 {
    return @sqrt(24 * std.math.clamp(1 - chord, 0, 1));
}

/// `value` without its part along the unit `axis`.
fn across(value: Vec, axis: Vec) Vec {
    return value - axis * math.splat3(math.dot3(value, axis)[0]);
}

fn unit(turn: Quat) Quat {
    const square = @reduce(.Add, turn * turn);
    return if (square > 1e-12) turn * math.splat(1 / @sqrt(square)) else math.qidentity;
}

test {
    _ = @import("limb_chain_tests.zig");
    _ = @import("limb_chain_model_tests.zig");
}
