//! **How a body that lies gets up** (docs/PHYSICS.md → "A character that
//! falls"): which side it lies on, which clip that asks for, where the
//! character stands so that the clip starts where the body is, and the way up
//! for a character with no such clip.
//!
//! The way up without a clip: the trunk comes level with how it stands while
//! the legs fold under it, then they push it up. Every joint goes from how it
//! lay to how the character stands, and at every moment the lowest of the body
//! is on the ground, so it neither floats nor sinks. It works on two legs, on
//! four, or on none.
//!
//! Plain geometry over a body's places (`body_plan.zig`), so it is tested
//! without a simulation.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_cache = @import("body_cache.zig");
const body_plan = @import("body_plan.zig");

const Vec = math.Vec;
const Quat = math.Quat;
const Entry = body_cache.Entry;
const Frame = body_plan.Frame;
const Place = body_plan.Place;
const Ragdoll = components.Ragdoll;
pub const Side = components.RagdollSide;
const max_parts = body_plan.max_parts;

/// The side a body lies on when its first part is turned by `turn`.
pub fn sideOf(entry: *const Entry, turn: Quat) Side {
    const belly = math.rotate(turn, entry.belly)[1];
    const left = math.rotate(turn, entry.left)[1];
    if (@abs(belly) >= @abs(left)) return if (belly >= 0) .back else .front;
    return if (left > 0) .right else .left;
}

/// The clip of `model` that gets up from there, or null for none: on its side
/// with no clip for that, the one of back and front it is nearer to.
pub fn clipFor(ragdoll: *const Ragdoll, model: *const gltf.Model, entry: *const Entry, side: Side, turn: Quat) ?u32 {
    if (clipNamed(model, ragdoll.getClip(side))) |clip| return clip;
    if (side == .back or side == .front) return null;
    const nearer: Side = if (math.rotate(turn, entry.belly)[1] >= 0) .back else .front;
    const other: Side = if (nearer == .back) .front else .back;
    return clipNamed(model, ragdoll.getClip(nearer)) orelse clipNamed(model, ragdoll.getClip(other));
}

/// The clip of `model` called `name`; null for none, or for no name.
pub fn clipNamed(model: *const gltf.Model, name: []const u8) ?u32 {
    if (name.len == 0) return null;
    for (model.animations, 0..) |*clip, index| {
        if (std.mem.eql(u8, clip.name, name)) return @intCast(index);
    }
    return null;
}

/// Which way a body lies, level: from its pelvis to its head. Null when that
/// points up or down: it doesn't lie.
pub fn lyingAlong(entry: *const Entry, places: []const Place) ?Vec {
    const crown = &entry.plan.parts[entry.crown];
    const from = places[0].at;
    const to = places[entry.crown].point(crown.middle * math.splat3(sizeOf(entry, places)));
    return level(to - from, 0.35);
}

/// A body's size beside the model's, off its two farthest joints.
fn sizeOf(entry: *const Entry, places: []const Place) f32 {
    const rest = math.length3(entry.plan.parts[entry.crown].origin - entry.plan.parts[0].origin)[0];
    const now = math.length3(places[entry.crown].at - places[0].at)[0];
    return if (rest > 1e-4) now / rest else 1;
}

/// `direction` without its height at unit length, or null when less than
/// `least` of it is level.
fn level(direction: Vec, least: f32) ?Vec {
    const flat = math.vec3(direction[0], 0, direction[2]);
    const length = math.length3(flat)[0];
    if (!(length > least * math.length3(direction)[0]) or !(length > 1e-5)) return null;
    return flat / math.splat3(length);
}

/// The turn about up from `from` to `to`, two level directions, radians.
fn yawBetween(from: Vec, to: Vec) f32 {
    return std.math.atan2(from[2] * to[0] - from[0] * to[2], from[0] * to[0] + from[2] * to[2]);
}

pub fn yawTurn(yaw: f32) Quat {
    return math.quatFromNormAxisAngle(math.vec3_up, yaw);
}

/// Where the character stands to get up: how it is turned about up from the
/// way it stood when it fell, and its model's origin (the height is the
/// ground's, whoever asks finds it).
pub const Stand = struct { yaw: f32, at: Vec };

/// Where a character that lies at `lying` (in the world) stands so that its
/// pose `begins` (in the model's frame: a clip's first moment) is over the
/// body, head on head. `stood` is how it stood when it fell.
pub fn overClip(entry: *const Entry, lying: []const Place, begins: []const Place, stood: Frame) Stand {
    const body_way = lyingAlong(entry, lying) orelse return upFrom(entry, lying, begins, stood);
    const clip_way = lyingAlong(entry, begins) orelse return upFrom(entry, lying, begins, stood);
    const drawn = level(math.rotate(stood.turn, clip_way), 0) orelse body_way;
    return at(lying[0].at, begins[0].at, stood, yawBetween(drawn, body_way));
}

/// The same with no clip: it faces where its front points once its trunk is
/// stood up the short way, over where its pelvis lies. `standing` is how it
/// will stand, in the model's frame.
pub fn upFrom(entry: *const Entry, lying: []const Place, standing: []const Place, stood: Frame) Stand {
    const turn = lying[0].turn;
    const up = math.rotate(turn, math.vec3_up);
    const front = math.rotate(limb_ik.arc(up, math.vec3_up, std.math.pi), math.rotate(turn, entry.front));
    const drawn = level(math.rotate(stood.turn, entry.front), 0) orelse math.vec3(0, 0, 1);
    return at(lying[0].at, standing[0].at, stood, yawBetween(drawn, level(front, 0) orelse drawn));
}

fn at(pelvis: Vec, in_model: Vec, stood: Frame, yaw: f32) Stand {
    const turned = math.qmul(stood.turn, yawTurn(yaw));
    const from_origin = math.rotate(turned, in_model * math.splat3(stood.scale));
    return .{ .yaw = yaw, .at = math.vec3(pelvis[0] - from_origin[0], pelvis[1], pelvis[2] - from_origin[2]) };
}

/// Seconds a body of this size takes to get up without a clip.
pub fn seconds(entry: *const Entry, scale: f32) f32 {
    return std.math.clamp(1.15 * @sqrt(entry.height * scale / person_height), 0.6, 2.4);
}
/// How high a person's pelvis is over the ground, metres.
const person_height = 0.95;

/// The way up a body takes: into the clip that gets it up, or by itself.
pub const Way = enum { into_clip, by_itself };

/// The fastest any of a person's body goes on its way up, m/s; a smaller one is
/// as much slower as it falls slower.
const rises_at: f32 = 4;
/// Pieces the way is measured in.
const stretches = 16;

/// Seconds the way takes from how a body `lies` to how it `ends`, both in the
/// world, where its model is turned by `upright`: long enough that no arm or leg
/// that has far to go whips round. By itself it takes at least `seconds`.
pub fn secondsOf(entry: *const Entry, lies: []const Place, ends: []const Place, upright: Quat, scale: f32, way: Way) f32 {
    const plan = &entry.plan;
    var longest: f32 = 0;
    var before = onTheWay(entry, lies, ends, upright, scale, way, 0);
    for (1..stretches + 1) |stretch| {
        const now = onTheWay(entry, lies, ends, upright, scale, way, @as(f32, @floatFromInt(stretch)) / stretches);
        for (plan.list(), now[0..plan.count], before[0..plan.count]) |*part, here, there| {
            const tip = part.joint.along * math.splat3(part.farthest() * scale);
            longest = @max(longest, math.length3(here.at - there.at)[0], math.length3(here.point(tip) - there.point(tip))[0]);
        }
        before = now;
    }
    const fastest = rises_at * @sqrt(@max(entry.height * scale, 1e-3) / person_height);
    const least = if (way == .by_itself) seconds(entry, scale) else 0;
    return std.math.clamp(stretches * longest / fastest, least, 4 * seconds(entry, scale));
}

fn onTheWay(entry: *const Entry, lies: []const Place, ends: []const Place, upright: Quat, scale: f32, way: Way, share: f32) [max_parts]Place {
    return switch (way) {
        .into_clip => mixed(entry, lies, ends, upright, smooth(share), smooth(share), 0),
        .by_itself => between(entry, lies, ends, upright, scale, share),
    };
}

/// An even start and end: 0 to 1 as `value` goes from 0 to 1.
pub fn smooth(value: f32) f32 {
    const share = std.math.clamp(value, 0, 1);
    return share * share * (3 - 2 * share);
}

/// How far a leg is folded at the lowest, as a share of how far it can.
const fold_share = 0.62;

/// The body `share` of the way (0 to 1) from how it `lies` to how it `stands`,
/// both in the world, where its model is turned by `upright`.
pub fn between(entry: *const Entry, lies: []const Place, stands: []const Place, upright: Quat, scale: f32, share: f32) [max_parts]Place {
    // The trunk is up before the legs are straight.
    const trunk = smooth(share / 0.7);
    const rise = zm.sin(@as(f32, std.math.pi) * std.math.clamp(share, 0, 1));
    var out = mixed(entry, lies, stands, upright, trunk, smooth(share), rise * rise);
    const ground = std.math.lerp(lowest(entry, lies, scale), lowest(entry, stands, scale), trunk);
    const lift = math.vec3(0, ground - lowest(entry, &out, scale), 0);
    for (out[0..entry.plan.count]) |*place| place.at += lift;
    return out;
}

/// The body on its way from how it `lies` to how it `stands`: its trunk `trunk`
/// of the way, its joints `joints` of it, its legs `fold` of the way folded.
fn mixed(entry: *const Entry, lies: []const Place, stands: []const Place, upright: Quat, trunk: f32, joints: f32, fold: f32) [max_parts]Place {
    var out: [max_parts]Place = @splat(.{});
    for (entry.plan.list(), 0..) |*part, index| {
        if (part.above == body_plan.no_part) {
            out[index] = .{
                .at = math.lerp(lies[index].at, stands[index].at, trunk),
                .turn = limb_ik.slerpByRest(upright, lies[index].turn, stands[index].turn, trunk),
            };
            continue;
        }
        const above = part.above;
        const lay = held(lies, index, above);
        const stood = held(stands, index, above);
        var own = limb_ik.slerpByRest(math.qidentity, lay.turn, stood.turn, joints);
        if (fold > 0 and folds(entry, index)) own = limb_ik.slerpByRest(math.qidentity, own, foldOf(part), fold);
        out[index] = .{
            .at = out[above].at + math.rotate(out[above].turn, math.lerp(lay.at, stood.at, joints)),
            .turn = math.qmul(own, out[above].turn),
        };
    }
    return out;
}

/// Part `index` seen from the one above it.
fn held(places: []const Place, index: usize, above: u8) Place {
    const back = limb_ik.conjugate(places[above].turn);
    return .{
        .at = math.rotate(back, places[index].at - places[above].at),
        .turn = math.qmul(places[index].turn, back),
    };
}

/// Whether part `index` folds under the body: a leg's, down to its shin. A
/// foot stays as it is, flat on the ground when it carries.
fn folds(entry: *const Entry, index: usize) bool {
    switch (entry.regions[index]) {
        .left_leg, .right_leg => {},
        else => return false,
    }
    for (entry.plan.list()) |*other| {
        if (other.above == index) return true;
    }
    return false;
}

/// A leg's joint folded: most of the way it bends farthest.
fn foldOf(part: *const body_plan.Placed) Quat {
    const range = part.joint.bend;
    const farthest = if (@abs(range[1]) >= @abs(range[0])) range[1] else range[0];
    return part.joint.turnOf(.{ .bend = farthest * fold_share });
}

/// The height of the lowest of a body.
pub fn lowest(entry: *const Entry, places: []const Place, scale: f32) f32 {
    var least: f32 = std.math.inf(f32);
    for (entry.plan.list(), 0..) |*part, index| least = @min(least, body_cache.lowestOf(part, places[index], scale));
    return least;
}

test {
    _ = @import("getting_up_tests.zig");
}
