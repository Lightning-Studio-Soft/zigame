//! **How a push rocks a character that stays on its feet** (docs/PHYSICS.md →
//! "A push that doesn't knock it over"). A push becomes, once, a speed of
//! every joint of the limb it hit; from there each joint swings out and back
//! on a spring, laid over whatever the clip does underneath. It is only how
//! far each joint is from where the clip has it, so there is no body in the
//! simulation for it, nothing it can be stuck in, and no way for it to end
//! anywhere but in the clip.
//!
//! **The speeds** are what the push would give a real limb: `M w = t`, where
//! `M` is the limb's inertia seen from its joints, bent as they are then, and
//! `t` the push's moment about each. So a forearm that is hit whips, the arm
//! it hangs from gives way slowly, and a push on the chest leaves the arms
//! behind. A push on the hips, which hold everything else, throws the trunk
//! the other way, as a floor pulled from under it would.
//!
//! **A joint does what its body file lets it.** One that can't bend sideways
//! isn't bent sideways: the push goes on to the joint above. One that would
//! swing past its end stops there, and again the rest goes on. And as the clip
//! moves on underneath, the swing gives way before the two together bend
//! anything too far (`within`).
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const steady = @import("../math/steady.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_plan = @import("body_plan.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Quat = math.Quat;
const Joint = body_plan.Joint;
const Place = body_plan.Place;
const PartSet = body_plan.PartSet;
const max_parts = body_plan.max_parts;
const no_part = body_plan.no_part;

/// How a swing dies out: at 1 it comes back without passing the clip, below it
/// swings through a little, as an arm does.
const damping: f32 = 0.7;
/// By `Ragdoll.recover` a swing is down to e to the minus this of itself.
const settles: f32 = 5.5;
/// Where a swing stops growing with the push, radians: twice the push on what
/// already flies back is not twice the swing.
const farthest: f32 = 1.6;
/// An axis a joint turns about less than this, from end to end, is held.
const least_free: f32 = 0.21;
/// How far past its end the solve lets a joint go, radians.
const slack: f32 = 0.01;
/// A swing smaller than this, radians, is over.
const least_swing: f32 = 0.003;
/// Times the push is handed on from joints that reached their end.
const most_rounds = 5;

/// How a character swings: for each part, how far its joint is turned from
/// where the clip has it and how fast that changes, as an axis times an angle
/// (radians), in the frame of the part above.
pub const Rock = struct {
    turned: [max_parts]Vec = @splat(math.vec3_zero),
    speed: [max_parts]Vec = @splat(math.vec3_zero),
    /// The parts that swing. None: it stands as its clips have it.
    swinging: PartSet = .empty,
    /// Seconds since it was last pushed.
    since: f32 = 0,

    pub fn any(self: *const Rock) bool {
        return self.swinging.mask != 0;
    }
};

/// The body as it stands when it is pushed.
pub const Stance = struct {
    plan: *const body_plan.Plan,
    /// Its parts, in the world.
    places: []const Place,
    scale: f32 = 1,
    /// What it weighs beside what its file says.
    heavier: f32 = 1,
};

/// One push.
pub const Hit = struct {
    part: u8,
    /// Newton-seconds, and where, in the world.
    impulse: Vec,
    point: Vec,
    /// The parts it can swing (`body_cache.Entry.swings`).
    swings: PartSet,
};

/// What hangs from a joint: its mass and how that is spread, about one point.
const Bulk = struct {
    mass: f32 = 0,
    /// Mass times where its middle is.
    moment: Vec = math.vec3_zero,
    /// The inertia, a row each.
    spread: [3]Vec = @splat(math.vec3_zero),

    fn add(self: *Bulk, other: *const Bulk) void {
        self.mass += other.mass;
        self.moment += other.moment;
        for (&self.spread, other.spread) |*row, more| row.* += more;
    }

    /// `mass` at `middle`, on top of what it is spread by itself.
    fn put(self: *Bulk, mass: f32, middle: Vec) void {
        self.mass += mass;
        self.moment += middle * math.splat3(mass);
        const far = math.dot3(middle, middle)[0] * mass;
        self.spread[0] += math.vec3(far, 0, 0) - middle * math.splat3(mass * middle[0]);
        self.spread[1] += math.vec3(0, far, 0) - middle * math.splat3(mass * middle[1]);
        self.spread[2] += math.vec3(0, 0, far) - middle * math.splat3(mass * middle[2]);
    }

    fn times(self: *const Bulk, spin: Vec) Vec {
        return math.vec3(math.dot3(self.spread[0], spin)[0], math.dot3(self.spread[1], spin)[0], math.dot3(self.spread[2], spin)[0]);
    }
};

/// One way one joint turns.
const Way = struct {
    part: u8,
    /// About what, in the world and in the frame of the part above.
    about: Vec,
    inner: Vec,
    /// What turning at 1 rad/s gives: the speed of the point that was hit, and
    /// the momentum and the spin about it of everything below.
    sweep: Vec = math.vec3_zero,
    momentum: Vec = math.vec3_zero,
    spin: Vec = math.vec3_zero,
};

/// Push it: `rock` takes the speeds the push gives its joints, over what it
/// already does. `recover` is how long a swing lasts, seconds.
pub fn push(scratch: Allocator, rock: *Rock, stance: Stance, hit: Hit, recover: f32) error{OutOfMemory}!void {
    const plan = stance.plan;
    if (!(recover > 1e-3) or hit.part >= plan.count) return;
    if (!std.math.isFinite(math.length3(hit.impulse)[0])) return;

    // What hangs from each joint, about the point that was hit.
    var bulks: [max_parts]Bulk = @splat(.{});
    var over: [max_parts]PartSet = @splat(.empty);
    var whole: f32 = 0;
    for (plan.list(), 0..) |*part, index| {
        whole += part.mass * stance.heavier;
        if (hit.swings.isSet(index)) bulks[index] = bulkOf(part, stance.places[index], stance, hit.point);
        var above: u8 = @intCast(index);
        while (above != no_part and hit.swings.isSet(above)) : (above = plan.parts[above].above) over[index].set(above);
    }
    var last: usize = plan.count;
    while (last > 1) {
        last -= 1;
        const above = plan.parts[last].above;
        if (!hit.swings.isSet(last) or above == no_part or !hit.swings.isSet(above)) continue;
        bulks[above].add(&bulks[last]);
    }

    var ways: [max_parts * 3]Way = undefined;
    var count: usize = 0;
    var bends: [max_parts]Quat = @splat(math.qidentity);
    var parts = hit.swings.iterator(.{});
    while (parts.next()) |index| {
        const above = plan.parts[index].above;
        if (index >= plan.count or above == no_part) continue;
        const above_turn = stance.places[above].turn;
        bends[index] = math.qmul(stance.places[index].turn, limb_ik.conjugate(above_turn));
        var axes: [3]Vec = undefined;
        for (freeAxes(&plan.parts[index].joint, bends[index], &axes)) |inner| {
            const about = math.rotate(above_turn, inner);
            const sweep = math.cross3(about, hit.point - stance.places[index].at);
            const below = &bulks[index];
            ways[count] = .{
                .part = @intCast(index),
                .about = about,
                .inner = inner,
                .sweep = sweep,
                .momentum = sweep * math.splat3(below.mass) + math.cross3(about, below.moment),
                .spin = math.cross3(below.moment, sweep) + below.times(about),
            };
            count += 1;
        }
    }
    if (count == 0) return;

    var solve = try Solve.init(scratch, ways[0..count], &over);
    for (ways[0..count], solve.moments) |*way, *moment| {
        moment.* = if (over[hit.part].isSet(way.part))
            math.dot3(way.sweep, hit.impulse)[0]
        else if (hit.swings.isSet(hit.part))
            0
        else
            // What holds the limb was hit: that is as if everything on it
            // were pushed the other way, each by its weight.
            -math.dot3(way.momentum, hit.impulse)[0] / @max(whole, 1e-3);
    }

    const peak = peakOf(recover);
    for (0..most_rounds) |_| {
        solve.run();
        var stopped = false;
        for (ways[0..count], solve.speeds, solve.held) |*way, *speed, *held| {
            if (held.*) continue;
            const share = roomFor(&plan.parts[way.part].joint, bends[way.part], way.inner * math.splat3(speed.* * peak));
            if (share >= 1) continue;
            speed.* *= share;
            held.* = true;
            stopped = true;
        }
        if (!stopped) break;
    }

    var given: [max_parts]Vec = @splat(math.vec3_zero);
    for (ways[0..count], solve.speeds) |*way, speed| given[way.part] += way.inner * math.splat3(speed);
    parts = hit.swings.iterator(.{});
    while (parts.next()) |index| {
        const swing = math.length3(given[index])[0] * peak;
        if (!std.math.isFinite(swing)) continue;
        rock.speed[index] += given[index] / math.splat3(1 + swing / farthest);
        rock.swinging.set(index);
    }
    rock.since = 0;
}

/// Let it swing on for `dt`. False when it has come back into the clip: `rock`
/// is then as new.
pub fn advance(rock: *Rock, recover: f32, dt: f32) bool {
    if (!rock.any()) return false;
    rock.since += dt;
    if (!(recover > 1e-3)) {
        rock.* = .{};
        return false;
    }
    // The spring's own motion, exactly: no step is too long for it.
    const fast = settles / (damping * recover);
    const swing = fast * @sqrt(1 - damping * damping);
    const left = steady.fading(damping * fast * dt);
    const sine, const cosine = zm.sincos(swing * dt);
    const lean = damping * fast / swing;
    var largest: f32 = 0;
    var parts = rock.swinging.iterator(.{});
    while (parts.next()) |index| {
        const turned = rock.turned[index];
        const speed = rock.speed[index];
        rock.turned[index] = (turned * math.splat3(cosine + lean * sine) + speed * math.splat3(sine / swing)) * math.splat3(left);
        rock.speed[index] = (speed * math.splat3(cosine - lean * sine) - turned * math.splat3(fast * fast / swing * sine)) * math.splat3(left);
        largest = @max(largest, math.length3(rock.turned[index])[0], math.length3(rock.speed[index])[0] * peakOf(recover));
    }
    if (largest >= least_swing) return true;
    rock.* = .{};
    return false;
}

/// How far each joint is turned from the clip, `under` being where the clip
/// has the parts now: `rock.turned`, less where the two together would bend
/// a joint past what it can do.
pub fn within(rock: *const Rock, plan: *const body_plan.Plan, under: []const Place) [max_parts]Vec {
    var out: [max_parts]Vec = @splat(math.vec3_zero);
    var parts = rock.swinging.iterator(.{});
    while (parts.next()) |index| {
        if (index >= plan.count or plan.parts[index].above == no_part) continue;
        const bend = math.qmul(under[index].turn, limb_ik.conjugate(under[plan.parts[index].above].turn));
        out[index] = rock.turned[index] * math.splat3(roomFor(&plan.parts[index].joint, bend, rock.turned[index]));
    }
    return out;
}

/// The turn an axis times an angle is.
pub fn turnOf(turned: Vec) Quat {
    const angle = math.length3(turned)[0];
    if (!(angle > 1e-7)) return math.qidentity;
    return math.quatFromNormAxisAngle(turned / math.splat3(angle), angle);
}

/// The turn from `from` to `to`, as its axis times its angle: what `turnOf` makes
/// of it takes the one to the other.
pub fn turnBetween(from: Quat, to: Quat) Vec {
    var turn = math.qmul(limb_ik.conjugate(from), to);
    if (turn[3] < 0) turn = -turn;
    const sine = math.length3(turn)[0];
    if (!(sine > 1e-6)) return math.vec3_zero;
    const share = 2 * std.math.atan2(sine, turn[3]) / sine;
    return math.vec3(turn[0], turn[1], turn[2]) * math.splat3(share);
}

/// How far a joint gets that starts at 1 rad/s, radians.
fn peakOf(recover: f32) f32 {
    const falls = comptime steady.fading(damping * std.math.acos(damping) / @sqrt(1 - damping * damping));
    return falls * damping * recover / settles;
}

fn bulkOf(part: *const body_plan.Placed, place: Place, stance: Stance, from: Vec) Bulk {
    const mass = @max(part.mass * stance.heavier, 1e-4);
    const turn = math.qmul(part.turn, place.turn);
    const half: [3]f32 = switch (part.shape) {
        .capsule => .{ part.radius, part.half[1] + part.radius, part.radius },
        .sphere => @splat(part.radius),
        .box => part.half,
    };
    const thirds = mass * stance.scale * stance.scale / 3;
    var out = Bulk{};
    // A box's: about each of its axes, the other two sizes.
    for ([3]Vec{ math.vec3(1, 0, 0), math.vec3(0, 1, 0), math.vec3(0, 0, 1) }, 0..) |own, which| {
        const axis = math.rotate(turn, own);
        const one = half[(which + 1) % 3];
        const two = half[(which + 2) % 3];
        const inertia = thirds * (one * one + two * two);
        out.spread[0] += axis * math.splat3(inertia * axis[0]);
        out.spread[1] += axis * math.splat3(inertia * axis[1]);
        out.spread[2] += axis * math.splat3(inertia * axis[2]);
    }
    out.put(mass, place.point(part.middle * math.splat3(stance.scale)) - from);
    return out;
}

/// The axes a joint bent by `bend` turns about, in the frame of the part above.
fn freeAxes(joint: *const Joint, bend: Quat, out: *[3]Vec) []const Vec {
    var count: usize = 0;
    const along = math.rotate(bend, joint.along);
    if (joint.bend[1] - joint.bend[0] > least_free) {
        out[count] = joint.across;
        count += 1;
    }
    if (joint.side[1] - joint.side[0] > least_free) {
        const side = math.cross3(along, joint.across);
        const length = math.length3(side)[0];
        out[count] = if (length > 0.2) side / math.splat3(length) else joint.square;
        count += 1;
    }
    if (joint.twist[1] - joint.twist[0] > least_free) {
        out[count] = along;
        count += 1;
    }
    return out[0..count];
}

/// How far past its ends a joint is with `turn`, radians.
pub fn past(joint: *const Joint, turn: Quat) f32 {
    const bent = joint.bentBy(turn);
    return @max(
        0,
        joint.bend[0] - bent.bend,
        bent.bend - joint.bend[1],
        joint.side[0] - bent.side,
        bent.side - joint.side[1],
        joint.twist[0] - bent.twist,
        bent.twist - joint.twist[1],
    );
}

/// How much of `turned`, 0 to 1, a joint bent by `bend` has room for. One the
/// clip already bends too far is let no farther.
fn roomFor(joint: *const Joint, bend: Quat, turned: Vec) f32 {
    const angle = math.length3(turned)[0];
    if (!(angle > 1e-6)) return 1;
    if (!std.math.isFinite(angle)) return 0;
    // Half a turn on it would be back inside.
    const most = @min(1, 2.5 / angle);
    const allowed = past(joint, bend) + slack;
    const wanted = turned * math.splat3(most);
    if (past(joint, math.qmul(bend, turnOf(wanted))) <= allowed) return most;
    var low: f32 = 0;
    var high: f32 = 1;
    for (0..8) |_| {
        const middle = (low + high) * 0.5;
        if (past(joint, math.qmul(bend, turnOf(wanted * math.splat3(middle)))) <= allowed) low = middle else high = middle;
    }
    return low * most;
}

/// `M w = t` over the ways the joints turn, some of them told how fast.
const Solve = struct {
    ways: []const Way,
    /// The inertia between each two ways.
    inertia: []f32,
    moments: []f32,
    speeds: []f32,
    held: []bool,
    // One round's own.
    lower: []f32,
    free: []usize,
    rest: []f32,

    fn init(scratch: Allocator, ways: []const Way, over: *const [max_parts]PartSet) error{OutOfMemory}!Solve {
        const count = ways.len;
        const solve = Solve{
            .ways = ways,
            .inertia = try scratch.alloc(f32, count * count),
            .moments = try scratch.alloc(f32, count),
            .speeds = try scratch.alloc(f32, count),
            .held = try scratch.alloc(bool, count),
            .lower = try scratch.alloc(f32, count * count),
            .free = try scratch.alloc(usize, count),
            .rest = try scratch.alloc(f32, count),
        };
        @memset(solve.held, false);
        @memset(solve.speeds, 0);
        for (ways, 0..) |*low, row| {
            for (ways[0 .. row + 1], 0..) |*high, column| {
                // Two joints turn the same parts only when one is above the other.
                const shared = over[low.part].isSet(high.part);
                const value = if (shared) math.dot3(high.about, low.spin)[0] + math.dot3(high.sweep, low.momentum)[0] else 0;
                solve.inertia[row * count + column] = value;
                solve.inertia[column * count + row] = value;
            }
        }
        return solve;
    }

    /// The speeds of the ways that aren't held, by Cholesky.
    fn run(self: *Solve) void {
        const count = self.ways.len;
        var size: usize = 0;
        for (self.held, 0..) |held, index| {
            if (held) continue;
            self.free[size] = index;
            size += 1;
        }
        for (self.free[0..size], 0..) |index, row| {
            var moment = self.moments[index];
            for (self.held, 0..) |held, other| {
                if (held) moment -= self.inertia[index * count + other] * self.speeds[other];
            }
            self.rest[row] = moment;
        }
        for (0..size) |row| {
            for (0..row + 1) |column| {
                var sum = self.inertia[self.free[row] * count + self.free[column]];
                // Two axes that lie on each other still have an answer.
                if (row == column) sum += 0.01 * sum + 1e-7;
                for (0..column) |inner| sum -= self.lower[row * count + inner] * self.lower[column * count + inner];
                self.lower[row * count + column] = if (row == column) @sqrt(@max(sum, 1e-9)) else sum / self.lower[column * count + column];
            }
        }
        for (0..size) |row| {
            var sum = self.rest[row];
            for (0..row) |inner| sum -= self.lower[row * count + inner] * self.rest[inner];
            self.rest[row] = sum / self.lower[row * count + row];
        }
        var row = size;
        while (row > 0) {
            row -= 1;
            var sum = self.rest[row];
            for (row + 1..size) |inner| sum -= self.lower[inner * count + row] * self.rest[inner];
            self.rest[row] = sum / self.lower[row * count + row];
            self.speeds[self.free[row]] = self.rest[row];
        }
    }
};

test {
    _ = @import("ragdoll_rocking_tests.zig");
}
