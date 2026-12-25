//! **Figures built in code**: the characters the tests of falling, getting up
//! and playing each other's clips are made with (docs/PHYSICS.md → "A character
//! that falls"; docs/RENDERING.md → "Animation"), and what they are filmed
//! with. No file is kept for them.
//!
//! - `hero`: a person, 1.75 m, arms out at rest, every joint's axes the
//!   model's. Clips: `Idle`, `Walk` (its feet go back 1.02 m a second while
//!   they stand), `Get up back`, `Get up front`, `Crawl` (hands on the ground)
//!   and `Clap` (they meet).
//! - `stocky`: another person, 1.2 m, short legs, long arms, three bones in its
//!   back, its arms half down at rest, other names (`pelvis`, `upperarm_l`)
//!   and every joint with its own Y along its bone, as modelling programs have
//!   them. One clip of its own, `Rest`.
//! - `strider`: on two legs with a neck of four bones and a tail of twelve,
//!   level at rest. Clips: `Idle` (the tail sways) and `Walk`.
//!
//! Metres, Y up, facing +Z, the left at +X. A clip is a pose for every thirtieth
//! of a second, its legs solved to where its feet go, so a foot that stands
//! stands still. Skins are smooth: the skin at a joint follows both bones.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const euler = @import("../math/euler.zig");
const math = @import("../math/vec.zig");
const foot_ik = @import("foot_ik.zig");
const limb_ik = @import("limb_ik.zig");

const Allocator = std.mem.Allocator;
const Quat = math.Quat;
const Vec = math.Vec;

/// Pictures a second of a clip.
pub const rate = 30;

/// One joint, and what is drawn on it.
pub const Bone = struct {
    name: []const u8,
    on: ?u32,
    /// Its joint, and where it points to, in the model's space at rest.
    at: Vec,
    end: Vec,
    /// Half its width across and deep at both ends; zero draws nothing.
    near: [2]f32,
    far: [2]f32,
    colour: u8 = 0,
    /// Its skin goes on from the bone it hangs on.
    soft: bool = true,
    /// How its own axes stand at rest.
    frame: Quat = math.qidentity,
};

/// One bone turned by one clip: a turn for every picture, about the model's
/// axes, from rest.
const Track = struct { bone: u32, turns: []Quat };
const Clip = struct { name: []const u8, count: usize, tracks: []Track, moves: []Vec };

/// A figure as it is made. Everything is `arena`'s.
pub const Figure = struct {
    arena: Allocator,
    bones: std.ArrayList(Bone) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    colours: []const [3]f32,
    /// Every joint's Y along its bone.
    own_axes: bool = false,

    fn add(self: *Figure, bone: Bone) !u32 {
        var added = bone;
        if (self.own_axes) added.frame = limb_ik.arc(math.vec3_up, limb_ik.normalized(bone.end - bone.at), std.math.pi);
        try self.bones.append(self.arena, added);
        return @intCast(self.bones.items.len - 1);
    }

    pub fn find(self: *const Figure, name: []const u8) ?u32 {
        for (self.bones.items, 0..) |*bone, index| if (std.mem.eql(u8, bone.name, name)) return @intCast(index);
        return null;
    }
};

// ─── Persons ────────────────────────────────────────────────────────────────

/// What the bones of a person are called; left and right by `{s}`.
const Names = struct {
    hips: []const u8,
    spine: []const []const u8,
    neck: []const u8,
    head: []const u8,
    collar: [2][]const u8,
    upper: [2][]const u8,
    fore: [2][]const u8,
    hand: [2][]const u8,
    thigh: [2][]const u8,
    shin: [2][]const u8,
    foot: [2][]const u8,
    toe: [2][]const u8,
};

/// How a person is built, metres.
pub const Build = struct {
    names: Names,
    thigh: f32,
    shin: f32,
    ankle: f32,
    /// From the middle to a hip and to a shoulder.
    hip: f32,
    shoulder: f32,
    /// From the pelvis to the neck.
    trunk: f32,
    upper: f32,
    fore: f32,
    hand: f32,
    head: f32,
    /// How thick it is beside a slim one.
    girth: f32,
    /// How far its arms hang at rest, degrees.
    arms_down: f32,
    own_axes: bool,
    colours: []const [3]f32,

    fn leg(self: *const Build) f32 {
        return self.thigh + self.shin;
    }
};

pub const hero_build = Build{
    .names = .{
        .hips = "Hips",
        .spine = &.{ "Spine", "Chest" },
        .neck = "Neck",
        .head = "Head",
        .collar = .{ "LeftShoulder", "RightShoulder" },
        .upper = .{ "LeftArm", "RightArm" },
        .fore = .{ "LeftForeArm", "RightForeArm" },
        .hand = .{ "LeftHand", "RightHand" },
        .thigh = .{ "LeftUpLeg", "RightUpLeg" },
        .shin = .{ "LeftLeg", "RightLeg" },
        .foot = .{ "LeftFoot", "RightFoot" },
        .toe = .{ "LeftToeBase", "RightToeBase" },
    },
    .thigh = 0.43,
    .shin = 0.42,
    .ankle = 0.09,
    .hip = 0.095,
    .shoulder = 0.19,
    .trunk = 0.53,
    .upper = 0.28,
    .fore = 0.26,
    .hand = 0.17,
    .head = 0.13,
    .girth = 1,
    .arms_down = 0,
    .own_axes = false,
    .colours = &.{ .{ 0.82, 0.32, 0.2 }, .{ 0.16, 0.24, 0.42 }, .{ 0.93, 0.72, 0.55 }, .{ 0.12, 0.12, 0.15 } },
};

pub const stocky_build = Build{
    .names = .{
        .hips = "pelvis",
        .spine = &.{ "spine_01", "spine_02", "spine_03" },
        .neck = "neck_01",
        .head = "head",
        .collar = .{ "clavicle_l", "clavicle_r" },
        .upper = .{ "upperarm_l", "upperarm_r" },
        .fore = .{ "lowerarm_l", "lowerarm_r" },
        .hand = .{ "hand_l", "hand_r" },
        .thigh = .{ "thigh_l", "thigh_r" },
        .shin = .{ "calf_l", "calf_r" },
        .foot = .{ "foot_l", "foot_r" },
        .toe = .{ "ball_l", "ball_r" },
    },
    .thigh = 0.2,
    .shin = 0.19,
    .ankle = 0.08,
    .hip = 0.11,
    .shoulder = 0.21,
    .trunk = 0.43,
    .upper = 0.24,
    .fore = 0.27,
    .hand = 0.18,
    .head = 0.16,
    .girth = 1.35,
    .arms_down = 45,
    .own_axes = true,
    .colours = &.{ .{ 0.2, 0.55, 0.5 }, .{ 0.36, 0.25, 0.16 }, .{ 0.75, 0.62, 0.45 }, .{ 0.2, 0.16, 0.12 } },
};

const lefts = [2]f32{ 1, -1 };

/// A person's bones, standing at rest.
fn personBones(figure: *Figure, build: *const Build) !void {
    const names = &build.names;
    const wide = build.girth;
    const pelvis = math.vec3(0, build.ankle + build.leg() + 0.05, 0);
    const step = build.trunk / @as(f32, @floatFromInt(names.spine.len + 1));
    const hips = try figure.add(.{ .name = names.hips, .on = null, .at = pelvis, .end = pelvis + math.vec3(0, step, 0), .near = .{ 0.13 * wide, 0.1 * wide }, .far = .{ 0.125 * wide, 0.095 * wide }, .colour = 1 });
    var above = hips;
    var at = pelvis + math.vec3(0, step, 0);
    for (names.spine, 0..) |name, index| {
        const share = @as(f32, @floatFromInt(index + 1)) / @as(f32, @floatFromInt(names.spine.len));
        const across = 0.125 + 0.045 * share;
        above = try figure.add(.{ .name = name, .on = above, .at = at, .end = at + math.vec3(0, step, 0), .near = .{ (across - 0.02) * wide, 0.095 * wide }, .far = .{ across * wide * (1 - 0.3 * share), 0.1 * wide * (1 - 0.25 * share) } });
        at += math.vec3(0, step, 0);
    }
    const chest = above;
    const neck = try figure.add(.{ .name = names.neck, .on = chest, .at = at, .end = at + math.vec3(0, 0.08, 0.01), .near = .{ 0.055 * wide, 0.055 * wide }, .far = .{ 0.048 * wide, 0.05 * wide }, .colour = 2 });
    const skull = at + math.vec3(0, 0.08, 0.01);
    _ = try figure.add(.{ .name = names.head, .on = neck, .at = skull, .end = skull + math.vec3(0, build.head, 0.01), .near = .{ 0.07 * wide, 0.085 * wide }, .far = .{ 0.075 * wide, 0.09 * wide }, .colour = 2 });
    for (lefts, 0..) |left, which| {
        const down = std.math.degreesToRadians(build.arms_down);
        const way = math.vec3(left * @cos(down), -@sin(down), 0);
        const root = at + math.vec3(left * 0.03, -0.05, 0);
        const shoulder = at + math.vec3(left * build.shoulder, -0.06, 0);
        const collar = try figure.add(.{ .name = names.collar[which], .on = chest, .at = root, .end = shoulder, .near = .{ 0.05 * wide, 0.05 * wide }, .far = .{ 0.055 * wide, 0.055 * wide } });
        const elbow = shoulder + way * math.splat3(build.upper);
        const wrist = elbow + way * math.splat3(build.fore);
        const upper = try figure.add(.{ .name = names.upper[which], .on = collar, .at = shoulder, .end = elbow, .near = .{ 0.055 * wide, 0.055 * wide }, .far = .{ 0.043 * wide, 0.043 * wide } });
        const fore = try figure.add(.{ .name = names.fore[which], .on = upper, .at = elbow, .end = wrist, .near = .{ 0.043 * wide, 0.043 * wide }, .far = .{ 0.032 * wide, 0.03 * wide }, .colour = 2 });
        _ = try figure.add(.{ .name = names.hand[which], .on = fore, .at = wrist, .end = wrist + way * math.splat3(build.hand), .near = .{ 0.042 * wide, 0.026 * wide }, .far = .{ 0.034 * wide, 0.016 * wide }, .colour = 2 });
    }
    for (lefts, 0..) |left, which| {
        const hip = pelvis + math.vec3(left * build.hip, -0.05, 0);
        const knee = hip - math.vec3(0, build.thigh, 0);
        const ankle = knee - math.vec3(0, build.shin, 0);
        const ball = math.vec3(ankle[0], 0.03, 0.13 * @sqrt(wide));
        const thigh = try figure.add(.{ .name = names.thigh[which], .on = hips, .at = hip, .end = knee, .near = .{ 0.082 * wide, 0.085 * wide }, .far = .{ 0.056 * wide, 0.058 * wide }, .colour = 1 });
        const shin = try figure.add(.{ .name = names.shin[which], .on = thigh, .at = knee, .end = ankle, .near = .{ 0.056 * wide, 0.058 * wide }, .far = .{ 0.04 * wide, 0.042 * wide }, .colour = 1 });
        const foot = try figure.add(.{ .name = names.foot[which], .on = shin, .at = ankle, .end = ball, .near = .{ 0.045 * wide, 0.05 * wide }, .far = .{ 0.05 * wide, 0.028 }, .colour = 3 });
        _ = try figure.add(.{ .name = names.toe[which], .on = foot, .at = ball, .end = ball + math.vec3(0, -0.004, 0.06 * wide), .near = .{ 0.05 * wide, 0.028 }, .far = .{ 0.042 * wide, 0.02 }, .colour = 3 });
    }
}

/// How a person stands at one moment. Lengths of the trunk and the feet are
/// shares of the leg's, so one clip suits every build; angles are degrees, the
/// arms' from arms held out.
const Standing = extern struct {
    /// The pelvis from where it stands at rest: up and forward; leaning forward.
    up: f32 = 0,
    forward: f32 = 0,
    lean: f32 = 0,
    /// To its left, and turned that way.
    aside: f32 = 0,
    turned: f32 = 0,
    /// The back and the head on top of that, forward.
    back: f32 = 0,
    twist: f32 = 0,
    head: f32 = 0,
    /// Each arm: swung forward (about X), about up, and lifted; the elbow.
    left_arm: [3]f32 = .{ 0, 0, 78 },
    left_elbow: f32 = 12,
    left_wrist: f32 = 0,
    right_arm: [3]f32 = .{ 0, 0, 78 },
    right_elbow: f32 = 12,
    right_wrist: f32 = 0,
    /// Each ankle from where it stands at rest: up, forward, and the foot's
    /// toes down.
    left_foot: [3]f32 = .{ 0, 0, 0 },
    right_foot: [3]f32 = .{ 0, 0, 0 },

    const count = @divExact(@sizeOf(Standing), 4);

    fn numbers(self: *const Standing) *const [count]f32 {
        return @ptrCast(self);
    }
};

const Key = struct { f32, Standing };

/// A moment between keys: smooth, never past what the keys on both sides say
/// (Fritsch and Carlson's monotone cubic), so a foot that stands stands.
fn between(keys: []const Key, time: f32) Standing {
    var out = Standing{};
    const into: *[Standing.count]f32 = @ptrCast(&out);
    var index: usize = 0;
    while (index + 2 < keys.len and time >= keys[index + 1][0]) index += 1;
    const length = keys[index + 1][0] - keys[index][0];
    const share = std.math.clamp((time - keys[index][0]) / length, 0, 1);
    for (into, 0..) |*value, lane| {
        const from = keys[index][1].numbers()[lane];
        const to = keys[index + 1][1].numbers()[lane];
        const slope = (to - from) / length;
        const leaving = if (index == 0) 0 else calm((from - keys[index - 1][1].numbers()[lane]) / (keys[index][0] - keys[index - 1][0]), slope);
        const arriving = if (index + 2 >= keys.len) 0 else calm(slope, (keys[index + 2][1].numbers()[lane] - to) / (keys[index + 2][0] - keys[index + 1][0]));
        const two = share * share;
        const three = two * share;
        value.* = from * (2 * three - 3 * two + 1) + to * (3 * two - 2 * three) + length * (leaving * (three - 2 * two + share) + arriving * (three - two));
    }
    return out;
}

fn calm(before: f32, after: f32) f32 {
    if (before * after <= 0) return 0;
    return 2 * before * after / (before + after);
}

fn about(degrees: [3]f32) Quat {
    return euler.quatFromDegrees(degrees);
}

/// The angles about X of a thigh and a shin that hang from the origin so the
/// ankle is `to` from there, the knee to the front, `to` in the plane the
/// figure faces along.
fn legAngles(to: Vec, thigh: f32, shin: f32) [2]f32 {
    const reach = std.math.clamp(math.length3(to)[0], @abs(thigh - shin) + 1e-3, (thigh + shin) * 0.99995);
    const opened = std.math.acos(std.math.clamp((thigh * thigh + reach * reach - shin * shin) / (2 * thigh * reach), -1, 1));
    const bent = std.math.pi - std.math.acos(std.math.clamp((thigh * thigh + shin * shin - reach * reach) / (2 * thigh * shin), -1, 1));
    return .{ std.math.atan2(-to[2], -to[1]) - opened, bent };
}

/// How the thigh, the shin and the foot turn from rest (their joints at `rest`)
/// under hips that are turned by `hips`, the leg's own at `hip`, so that the
/// ankle is at `goal` and the toes point `down` (radians) from level.
fn legTo(hips: Quat, hip: Vec, goal: Vec, rest: [3]Vec, down: f32) [3]Quat {
    const thigh = math.length3(rest[1] - rest[0])[0];
    const shin = math.length3(rest[2] - rest[1])[0];
    const stood = rest[2] - rest[0];
    const before = legAngles(math.vec3(0, stood[1], stood[2]), thigh, shin);
    const to = math.rotate(limb_ik.conjugate(hips), goal - hip);
    // The leg folds in its own plane, which swings aside with the ankle.
    const level = limb_ik.normalized(math.vec3(0, to[1], to[2])) * math.splat3(math.length3(to)[0]);
    const now = legAngles(level, thigh, shin);
    const swing = limb_ik.arc(level, to, std.math.pi);
    const upper = math.qmul(math.quatFromNormAxisAngle(x_axis, now[0] - before[0]), swing);
    const lower = math.quatFromNormAxisAngle(x_axis, now[1] - before[1]);
    const carried = math.qmul(math.qmul(lower, upper), hips);
    return .{ upper, lower, math.qmul(math.quatFromNormAxisAngle(x_axis, down), limb_ik.conjugate(carried)) };
}

const Posing = struct {
    figure: *Figure,
    tracks: []?[]Quat,
    moves: []Vec,
    picture: usize = 0,

    fn turn(self: *Posing, bone: u32, by: Quat) !void {
        const slot = &self.tracks[bone];
        if (slot.* == null) {
            slot.* = try self.figure.arena.alloc(Quat, self.moves.len);
            @memset(slot.*.?, math.qidentity);
        }
        slot.*.?[self.picture] = by;
    }

    /// Bend the leg `joints` (thigh, shin, foot) so its ankle is `moved` from
    /// where it stands at rest, under `hips` turned by `turned`. Toes that
    /// would go into the ground lift the ankle; a knee that would lies on it,
    /// the ankle further back.
    fn leg(self: *Posing, hips: u32, turned: Quat, joints: [3]u32, moved: Vec, down: f32) !void {
        const bones = self.figure.bones.items;
        const rest = [3]Vec{ bones[joints[0]].at, bones[joints[1]].at, bones[joints[2]].at };
        const hip = bones[hips].at + self.moves[self.picture] + math.rotate(turned, rest[0] - bones[hips].at);
        const toes = math.rotate(math.quatFromNormAxisAngle(x_axis, down), bones[joints[2]].end - rest[2]);
        var goal = rest[2] + moved;
        goal[1] = @max(goal[1], @max(0.05, 0.028 - toes[1]));
        var turns = legTo(turned, hip, goal, rest, down);
        const knee = hip + math.rotate(math.qmul(turns[0], turned), rest[1] - rest[0]);
        if (knee[1] < knee_height) {
            const thigh = math.length3(rest[1] - rest[0])[0];
            const shin = math.length3(rest[2] - rest[1])[0];
            goal[2] = hip[2] - level(thigh, hip[1] - knee_height) - level(shin, goal[1] - knee_height);
            turns = legTo(turned, hip, goal, rest, down);
        }
        for (joints, turns) |bone, by| try self.turn(bone, by);
    }

    /// How far along the ground a bone of `length` goes that rises by `up`.
    fn level(length: f32, up: f32) f32 {
        return @sqrt(@max(length * length - up * up, 0));
    }

    /// Where a bone is in this picture, and how it is turned.
    fn placed(self: *const Posing, bone: u32) struct { at: Vec, turn: Quat } {
        const bones = self.figure.bones.items;
        const own = if (self.tracks[bone]) |turns| turns[self.picture] else math.qidentity;
        const on = bones[bone].on orelse return .{ .at = bones[bone].at + self.moves[self.picture], .turn = own };
        const above = self.placed(on);
        return .{ .at = above.at + math.rotate(above.turn, bones[bone].at - bones[on].at), .turn = math.qmul(own, above.turn) };
    }

    /// Turn `bone`, as it is in this picture, by `by` about the world's axes.
    fn turnMore(self: *Posing, bone: u32, by: Quat) !void {
        const now = self.placed(bone);
        const above = if (self.figure.bones.items[bone].on) |on| self.placed(on).turn else math.qidentity;
        try self.turn(bone, math.qmul(math.qmul(now.turn, by), limb_ik.conjugate(above)));
    }

    /// Bend the arm `joints` (upper, fore, hand) when its wrist would go into
    /// the ground, and lay the hand along it.
    fn arm(self: *Posing, joints: [3]u32) !void {
        const shoulder = self.placed(joints[0]).at;
        const elbow = self.placed(joints[1]).at;
        const wrist = self.placed(joints[2]).at;
        if (wrist[1] < wrist_height) {
            const bent = foot_ik.solveTwoBone(shoulder, elbow, wrist, math.vec3(wrist[0], wrist_height, wrist[2]), elbow - (shoulder + wrist) * math.splat3(0.5));
            try self.turnMore(joints[1], bent.knee);
            try self.turnMore(joints[0], bent.hip);
        }
        const bones = self.figure.bones.items;
        const hand = self.placed(joints[2]);
        const along = math.rotate(hand.turn, bones[joints[2]].end - bones[joints[2]].at);
        if (hand.at[1] + along[1] >= finger_height) return;
        const length = math.length3(along)[0];
        const flat = limb_ik.normalized(math.vec3(along[0], 0, along[2])) * math.splat3(level(length, hand.at[1] - finger_height));
        try self.turnMore(joints[2], limb_ik.arc(along, math.vec3(flat[0], finger_height - hand.at[1], flat[2]), std.math.pi));
    }

    fn keep(self: *Posing, name: []const u8) !void {
        const arena = self.figure.arena;
        var tracks: std.ArrayList(Track) = .empty;
        for (self.tracks, 0..) |track, bone| if (track) |turns| try tracks.append(arena, .{ .bone = @intCast(bone), .turns = turns });
        try self.figure.clips.append(arena, .{ .name = name, .count = self.moves.len, .tracks = tracks.items, .moves = self.moves });
    }

    fn start(figure: *Figure, seconds: f32) !Posing {
        const count: usize = @as(usize, @intFromFloat(@round(seconds * rate))) + 1;
        const tracks = try figure.arena.alloc(?[]Quat, figure.bones.items.len);
        @memset(tracks, null);
        return .{ .figure = figure, .tracks = tracks, .moves = try figure.arena.alloc(Vec, count) };
    }
};

const x_axis = math.vec3(1, 0, 0);

/// How far off the ground a knee, a wrist and the tips of the fingers stay.
const knee_height = 0.055;
const wrist_height = 0.045;
const finger_height = 0.02;

fn pose(posing: *Posing, build: *const Build, at: *const Standing) !void {
    const figure = posing.figure;
    const names = &build.names;
    const leg = build.leg();
    const hips = figure.find(names.hips).?;
    posing.moves[posing.picture] = math.vec3(at.aside * leg, at.up * leg, at.forward * leg);
    const turned = about(.{ at.lean, at.turned, 0 });
    try posing.turn(hips, turned);
    const shares: f32 = @floatFromInt(names.spine.len);
    for (names.spine) |name| try posing.turn(figure.find(name).?, about(.{ at.back / shares, at.twist / shares, 0 }));
    try posing.turn(figure.find(names.neck).?, about(.{ at.head * 0.4, 0, 0 }));
    try posing.turn(figure.find(names.head).?, about(.{ at.head * 0.6, 0, 0 }));
    for (lefts, 0..) |left, which| {
        const arm = if (which == 0) at.left_arm else at.right_arm;
        const elbow = if (which == 0) at.left_elbow else at.right_elbow;
        const wrist = if (which == 0) at.left_wrist else at.right_wrist;
        // The arms' turns are written from arms held out: at rest they may
        // hang already.
        const hanging = about(.{ 0, 0, -left * build.arms_down });
        const back = limb_ik.conjugate(hanging);
        try posing.turn(figure.find(names.upper[which]).?, math.qmul(back, about(.{ arm[0], left * arm[1], -left * arm[2] })));
        try posing.turn(figure.find(names.fore[which]).?, math.qmul(math.qmul(back, about(.{ 0, -left * elbow, 0 })), hanging));
        try posing.turn(figure.find(names.hand[which]).?, math.qmul(math.qmul(back, about(.{ 0, 0, left * wrist })), hanging));
        try posing.arm(.{ figure.find(names.upper[which]).?, figure.find(names.fore[which]).?, figure.find(names.hand[which]).? });
        const foot = if (which == 0) at.left_foot else at.right_foot;
        const joints = [3]u32{ figure.find(names.thigh[which]).?, figure.find(names.shin[which]).?, figure.find(names.foot[which]).? };
        try posing.leg(hips, turned, joints, math.vec3(0, foot[0] * leg, foot[1] * leg), std.math.degreesToRadians(foot[2]));
    }
}

fn addKeyed(figure: *Figure, build: *const Build, name: []const u8, keys: []const Key) !void {
    var posing = try Posing.start(figure, keys[keys.len - 1][0]);
    for (0..posing.moves.len) |picture| {
        posing.picture = picture;
        const now = between(keys, @as(f32, @floatFromInt(picture)) / rate);
        try pose(&posing, build, &now);
    }
    try posing.keep(name);
}

/// Seconds a walk takes for two steps, and how far a foot goes back while it
/// stands, in shares of the leg.
pub const walk_seconds: f32 = 1.0;
pub const walk_stride: f32 = 0.6;

/// Where a walking foot is: up and forward in shares of the leg, and its toes
/// down. It stands for the first half of the cycle.
fn walkingFoot(phase: f32) [3]f32 {
    const stride = walk_stride;
    if (phase < 0.5) return .{ 0, stride * (0.5 - 2 * phase), 0 };
    const share = (phase - 0.5) * 2;
    // It leaves and lands as fast as the ground goes, and swings between.
    const smooth = share * share * (3 - 2 * share);
    const along = stride * (smooth * 1.0 - 0.5) - stride * share * (1 - share) * (1 - 2 * share);
    const lift = @sin(std.math.pi * share);
    return .{ 0.16 * lift * lift, along, 38 * @sin(std.math.pi * @min(share * 1.6, 1)) - 14 * lift * share };
}

fn addWalk(figure: *Figure, build: *const Build) !void {
    var posing = try Posing.start(figure, walk_seconds);
    for (0..posing.moves.len) |picture| {
        posing.picture = picture;
        const phase = @as(f32, @floatFromInt(picture)) / rate / walk_seconds;
        const angle = phase * std.math.tau;
        const swing = @cos(angle);
        var now = Standing{
            .up = -0.05 - 0.012 * @cos(2 * angle),
            .lean = 2,
            .back = 3,
            .twist = 7 * swing,
            .turned = -5 * swing,
            .head = -4,
            .left_arm = .{ 26 * swing, 0, 78 },
            .left_elbow = 26 - 14 * swing,
            .right_arm = .{ -26 * swing, 0, 78 },
            .right_elbow = 26 + 14 * swing,
            .left_foot = walkingFoot(@mod(phase, 1)),
            .right_foot = walkingFoot(@mod(phase + 0.5, 1)),
        };
        now.aside = 0.02 * @sin(angle);
        try pose(&posing, build, &now);
    }
    try posing.keep("Walk");
}

fn addHeroClips(figure: *Figure, build: *const Build) !void {
    const idle = Standing{};
    var breath = idle;
    breath.up = -0.008;
    breath.back = 1.5;
    breath.left_arm = .{ 1, 0, 76 };
    breath.right_arm = .{ 1, 0, 76 };
    try addKeyed(figure, build, "Idle", &.{ .{ 0, idle }, .{ 1, breath }, .{ 2, idle } });
    try addWalk(figure, build);
    const low = -1.02;
    // On its back, the arms beside it: up on its hands, the feet pulled in,
    // over them, up.
    try addKeyed(figure, build, "Get up back", &.{
        .{ 0, .{ .up = low, .lean = -90, .left_arm = .{ 0, 0, 62 }, .right_arm = .{ 0, 0, 62 }, .left_elbow = 8, .right_elbow = 8, .left_foot = .{ -0.02, 0.98, -70 }, .right_foot = .{ -0.02, 0.98, -70 } } },
        .{ 0.45, .{ .up = low, .lean = -62, .back = 30, .head = 22, .left_arm = .{ 38, 0, 62 }, .right_arm = .{ 38, 0, 62 }, .left_elbow = 20, .right_elbow = 20, .left_foot = .{ 0, 0.72, -20 }, .right_foot = .{ 0.02, 0.9, -40 } } },
        .{ 0.9, .{ .up = low + 0.02, .forward = 0.02, .lean = -28, .back = 34, .head = 8, .left_arm = .{ 52, 0, 66 }, .right_arm = .{ 46, 0, 62 }, .left_elbow = 8, .right_elbow = 8, .left_foot = .{ 0, 0.5, 0 }, .right_foot = .{ 0, 0.42, 0 } } },
        .{ 1.3, .{ .up = -0.72, .forward = 0.2, .lean = 34, .back = 26, .head = -14, .left_arm = .{ -18, 0, 74 }, .right_arm = .{ 34, 0, 60 }, .left_elbow = 26, .right_elbow = 12, .left_foot = .{ 0, 0.36, 0 }, .right_foot = .{ 0, 0.3, 0 } } },
        .{ 1.75, .{ .up = -0.3, .forward = 0.24, .lean = 26, .back = 14, .head = -14, .left_arm = .{ -10, 0, 76 }, .right_arm = .{ 6, 0, 76 }, .left_elbow = 30, .right_elbow = 24, .left_foot = .{ 0, 0.3, 0 }, .right_foot = .{ 0, 0.24, 0 } } },
        .{ 2.3, .{ .forward = 0.27, .left_foot = .{ 0, 0.27, 0 }, .right_foot = .{ 0, 0.27, 0 } } },
    });
    // Face down, the hands by the shoulders: pushed up, on hands and knees, one
    // foot under it, up.
    const kneel = [3]f32{ 0.02, -0.52, 82 };
    try addKeyed(figure, build, "Get up front", &.{
        .{ 0, .{ .up = low, .lean = 90, .head = -10, .left_arm = .{ 0, 12, 40 }, .right_arm = .{ 0, 12, 40 }, .left_elbow = 95, .right_elbow = 95, .left_foot = .{ 0.02, -0.98, 78 }, .right_foot = .{ 0.02, -0.98, 78 } } },
        .{ 0.5, .{ .up = low + 0.12, .lean = 66, .back = -10, .head = -18, .left_arm = .{ 0, -58, 14 }, .right_arm = .{ 0, -58, 14 }, .left_elbow = 40, .right_elbow = 40, .left_wrist = 60, .right_wrist = 60, .left_foot = .{ 0.02, -0.9, 78 }, .right_foot = .{ 0.02, -0.9, 78 } } },
        .{ 1.0, .{ .up = -0.5, .forward = -0.04, .lean = 76, .back = 6, .head = -34, .left_arm = .{ 0, -78, 4 }, .right_arm = .{ 0, -78, 4 }, .left_elbow = 6, .right_elbow = 6, .left_wrist = 78, .right_wrist = 78, .left_foot = kneel, .right_foot = kneel } },
        .{ 1.35, .{ .up = -0.42, .lean = 66, .back = 12, .head = -34, .left_arm = .{ 0, -72, 4 }, .right_arm = .{ 0, -66, 4 }, .left_elbow = 8, .right_elbow = 16, .left_wrist = 72, .right_wrist = 66, .left_foot = kneel, .right_foot = .{ 0.12, -0.12, 26 } } },
        .{ 1.7, .{ .up = -0.4, .forward = 0.03, .lean = 42, .back = 18, .head = -26, .left_arm = .{ -6, -30, 50 }, .right_arm = .{ -20, -12, 66 }, .left_elbow = 26, .right_elbow = 40, .left_wrist = 10, .left_foot = .{ 0.02, -0.46, 72 }, .right_foot = .{ 0, 0.16, 0 } } },
        .{ 2.15, .{ .up = -0.17, .forward = 0.07, .lean = 20, .back = 10, .head = -12, .left_arm = .{ -4, 0, 76 }, .right_arm = .{ -8, 0, 76 }, .left_elbow = 20, .right_elbow = 24, .left_foot = .{ 0.05, -0.2, 34 }, .right_foot = .{ 0, 0.16, 0 } } },
        .{ 2.7, .{ .forward = 0.14, .left_foot = .{ 0, 0.14, 0 }, .right_foot = .{ 0, 0.16, 0 } } },
    });
    try addCrawl(figure, build);
    var apart = idle;
    apart.left_arm = .{ -62, -6, 40 };
    apart.right_arm = .{ -62, -6, 40 };
    apart.left_elbow = 40;
    apart.right_elbow = 40;
    var together = apart;
    together.left_arm = .{ -52, -40, 66 };
    together.right_arm = .{ -52, -40, 66 };
    together.left_elbow = 62;
    together.right_elbow = 62;
    try addKeyed(figure, build, "Clap", &.{ .{ 0, apart }, .{ 0.25, together }, .{ 0.5, apart } });
}

/// On hands and knees, going nowhere: a knee, then the hand on the other side.
fn addCrawl(figure: *Figure, build: *const Build) !void {
    const down = Standing{ .up = -0.53, .lean = 84, .back = 6, .head = -40, .left_arm = .{ 0, -78, 4 }, .right_arm = .{ 0, -78, 4 }, .left_elbow = 4, .right_elbow = 4, .left_wrist = 78, .right_wrist = 78, .left_foot = .{ 0.02, -0.52, 82 }, .right_foot = .{ 0.02, -0.52, 82 } };
    var left = down;
    left.left_foot[1] = -0.36;
    left.right_arm = .{ 0, -92, 4 };
    var right = down;
    right.right_foot[1] = -0.36;
    right.left_arm = .{ 0, -92, 4 };
    try addKeyed(figure, build, "Crawl", &.{ .{ 0, down }, .{ 0.35, left }, .{ 0.7, down }, .{ 1.05, right }, .{ 1.4, down } });
}

// ─── The strider ────────────────────────────────────────────────────────────

/// Bones in the strider's tail and in its neck.
pub const tail_bones = 12;
pub const neck_bones = 4;
const tail_names = numbered("Tail", tail_bones);
const neck_names = numbered("Neck", neck_bones);

fn numbered(comptime word: []const u8, comptime count: usize) [count][]const u8 {
    var out: [count][]const u8 = undefined;
    for (&out, 1..) |*name, number| name.* = std.fmt.comptimePrint("{s}{d}", .{ word, number });
    return out;
}

const strider = struct {
    const hip = 0.12;
    const thigh = 0.36;
    const shin = 0.4;
    const ankle = 0.24;
    const height = ankle + 0.68;
    const tail_step = 0.125;
};

fn striderBones(figure: *Figure) !void {
    const pelvis = math.vec3(0, strider.height, 0);
    const hips = try figure.add(.{ .name = "Hips", .on = null, .at = pelvis, .end = pelvis + math.vec3(0, 0.02, 0.2), .near = .{ 0.13, 0.15 }, .far = .{ 0.135, 0.15 } });
    const middle = pelvis + math.vec3(0, 0.02, 0.2);
    const belly = try figure.add(.{ .name = "Spine", .on = hips, .at = middle, .end = middle + math.vec3(0, 0.03, 0.2), .near = .{ 0.135, 0.15 }, .far = .{ 0.13, 0.14 } });
    const front = middle + math.vec3(0, 0.03, 0.2);
    const chest = try figure.add(.{ .name = "Chest", .on = belly, .at = front, .end = front + math.vec3(0, 0.05, 0.16), .near = .{ 0.13, 0.14 }, .far = .{ 0.075, 0.09 } });
    var at = front + math.vec3(0, 0.05, 0.16);
    var above = chest;
    for (neck_names, 0..) |name, index| {
        const share = @as(f32, @floatFromInt(index)) / neck_bones;
        const next = at + math.vec3(0, 0.115, 0.05 + 0.02 * share);
        above = try figure.add(.{ .name = name, .on = above, .at = at, .end = next, .near = .{ 0.075 - 0.028 * share, 0.085 - 0.035 * share }, .far = .{ 0.068 - 0.028 * share, 0.076 - 0.035 * share } });
        at = next;
    }
    _ = try figure.add(.{ .name = "Head", .on = above, .at = at, .end = at + math.vec3(0, -0.01, 0.26), .near = .{ 0.06, 0.065 }, .far = .{ 0.03, 0.028 }, .colour = 1 });
    above = hips;
    at = pelvis + math.vec3(0, 0.02, -0.14);
    for (tail_names, 0..) |name, index| {
        const share = @as(f32, @floatFromInt(index)) / tail_bones;
        const thick = 0.105 * (1 - share) + 0.012;
        const then = 0.105 * (1 - share - 1.0 / @as(f32, tail_bones)) + 0.012;
        const next = at + math.vec3(0, 0.006 - 0.012 * share, -strider.tail_step);
        above = try figure.add(.{ .name = name, .on = above, .at = at, .end = next, .near = .{ thick, thick }, .far = .{ then, then }, .colour = if (index % 4 == 3) 1 else 0 });
        at = next;
    }
    for (lefts, 0..) |left, which| {
        const hip = pelvis + math.vec3(left * strider.hip, -0.04, 0);
        const lean = -0.5;
        const knee = hip + math.vec3(0, -strider.thigh * @cos(lean), -strider.thigh * @sin(lean));
        // The shin goes back down to an ankle that stands off the ground.
        const drop = knee[1] - strider.ankle;
        const ankle = knee + math.vec3(0, -drop, -@sqrt(@max(strider.shin * strider.shin - drop * drop, 0)));
        const ball = math.vec3(ankle[0], 0.03, ankle[2] + 0.09);
        const thigh = try figure.add(.{ .name = if (which == 0) "LeftThigh" else "RightThigh", .on = hips, .at = hip, .end = knee, .near = .{ 0.075, 0.12 }, .far = .{ 0.045, 0.055 } });
        const shin = try figure.add(.{ .name = if (which == 0) "LeftShin" else "RightShin", .on = thigh, .at = knee, .end = ankle, .near = .{ 0.045, 0.055 }, .far = .{ 0.026, 0.028 }, .colour = 1 });
        const foot = try figure.add(.{ .name = if (which == 0) "LeftFoot" else "RightFoot", .on = shin, .at = ankle, .end = ball, .near = .{ 0.026, 0.028 }, .far = .{ 0.032, 0.026 }, .colour = 1 });
        _ = try figure.add(.{ .name = if (which == 0) "LeftToes" else "RightToes", .on = foot, .at = ball, .end = ball + math.vec3(0, -0.008, 0.12), .near = .{ 0.036, 0.026 }, .far = .{ 0.05, 0.016 }, .colour = 1 });
        const shoulder = front + math.vec3(left * 0.1, -0.03, 0.09);
        const elbow = shoulder + math.vec3(left * 0.02, -0.12, -0.05);
        const upper = try figure.add(.{ .name = if (which == 0) "LeftArm" else "RightArm", .on = chest, .at = shoulder, .end = elbow, .near = .{ 0.032, 0.035 }, .far = .{ 0.022, 0.022 } });
        _ = try figure.add(.{ .name = if (which == 0) "LeftForeArm" else "RightForeArm", .on = upper, .at = elbow, .end = elbow + math.vec3(0, -0.06, 0.13), .near = .{ 0.022, 0.022 }, .far = .{ 0.012, 0.012 }, .colour = 1 });
    }
}

fn addStriderClip(figure: *Figure, name: []const u8, seconds: f32, walks: bool) !void {
    var posing = try Posing.start(figure, seconds);
    const hips = figure.find("Hips").?;
    for (0..posing.moves.len) |picture| {
        posing.picture = picture;
        const phase = @as(f32, @floatFromInt(picture)) / rate / seconds;
        const angle = phase * std.math.tau;
        const bob: f32 = if (walks) -0.02 - 0.014 * @cos(2 * angle) else -0.006 + 0.006 * @cos(angle);
        posing.moves[picture] = math.vec3(0, bob, 0);
        const turned = about(.{ 0, if (walks) 4 * @cos(angle) else 0, 0 });
        try posing.turn(hips, turned);
        const wave: f32 = if (walks) 7 else 4.5;
        for (tail_names, 0..) |bone, index| {
            const behind = @as(f32, @floatFromInt(index)) * 0.45;
            try posing.turn(figure.find(bone).?, about(.{ 0, wave * @sin(angle - behind), 0 }));
        }
        for (neck_names) |bone| try posing.turn(figure.find(bone).?, about(.{ if (walks) 1.6 * @cos(2 * angle) else 1.2 * @sin(angle), 0, 0 }));
        for (0..2) |which| {
            const thigh = figure.find(if (which == 0) "LeftThigh" else "RightThigh").?;
            const shin = figure.find(if (which == 0) "LeftShin" else "RightShin").?;
            const foot = figure.find(if (which == 0) "LeftFoot" else "RightFoot").?;
            const placed: [3]f32 = if (walks) walkingFoot(@mod(phase + 0.5 * @as(f32, @floatFromInt(which)), 1)) else .{ 0, 0, 0 };
            try posing.leg(hips, turned, .{ thigh, shin, foot }, math.vec3(0, placed[0] * 0.76, placed[1] * 0.76), std.math.degreesToRadians(placed[2]));
        }
    }
    try posing.keep(name);
}

// ─── The file ───────────────────────────────────────────────────────────────

/// Points around a bone, and the rings along it: where each is (0 the joint, 1
/// the end; past them, in half widths), how wide, and how much of its skin goes
/// with the next bone over.
const sides = 9;
const Ring = struct { along: f32, past: f32, wide: f32, shared: f32 };
const rings = [_]Ring{
    .{ .along = 0, .past = -0.9, .wide = 0.0, .shared = 0.5 },
    .{ .along = 0, .past = -0.6, .wide = 0.75, .shared = 0.5 },
    .{ .along = 0, .past = 0, .wide = 1, .shared = 0.5 },
    .{ .along = 0.28, .past = 0, .wide = 1.04, .shared = 0.12 },
    .{ .along = 0.72, .past = 0, .wide = 1.02, .shared = 0.12 },
    .{ .along = 1, .past = 0, .wide = 1, .shared = 0.5 },
    .{ .along = 1, .past = 0.6, .wide = 0.75, .shared = 0.5 },
    .{ .along = 1, .past = 0.9, .wide = 0.0, .shared = 0.5 },
};

const Mesh = struct {
    arena: Allocator,
    points: std.ArrayList(f32) = .empty,
    normals: std.ArrayList(f32) = .empty,
    joints: std.ArrayList(u8) = .empty,
    weights: std.ArrayList(f32) = .empty,
};

fn addTube(mesh: *Mesh, figure: *const Figure, index: u32) !void {
    const bone = &figure.bones.items[index];
    if (bone.near[0] <= 0) return;
    const length = math.length3(bone.end - bone.at)[0];
    const way = (bone.end - bone.at) / math.splat3(length);
    const across_from = if (@abs(way[0]) > 0.8) math.vec3(0, 0, 1) else math.vec3(1, 0, 0);
    const across = limb_ik.normalized(across_from - way * math.splat3(math.dot3(across_from, way)[0]));
    const deep = math.cross3(way, across);
    // The first bone that goes on from this one's end shares its skin there.
    const next: ?u32 = for (figure.bones.items, 0..) |*other, child| {
        if (other.on == index and other.soft and math.length3(other.at - bone.end)[0] < 0.02) break @intCast(child);
    } else null;
    const before: ?u32 = if (bone.on) |on| (if (math.length3(figure.bones.items[on].end - bone.at)[0] < 0.02 and bone.soft) on else null) else null;
    var ring_points: [rings.len][sides]Vec = undefined;
    var ring_normals: [rings.len][sides]Vec = undefined;
    for (rings, 0..) |ring, at| {
        const half = [2]f32{ std.math.lerp(bone.near[0], bone.far[0], ring.along), std.math.lerp(bone.near[1], bone.far[1], ring.along) };
        const middle = bone.at + way * math.splat3(ring.along * length + ring.past * (half[0] + half[1]) / 2);
        for (0..sides) |side| {
            const angle = @as(f32, @floatFromInt(side)) / sides * std.math.tau;
            const outward = across * math.splat3(@cos(angle) * half[0]) + deep * math.splat3(@sin(angle) * half[1]);
            ring_points[at][side] = middle + outward * math.splat3(ring.wide);
            const facing = across * math.splat3(@cos(angle) * half[1]) + deep * math.splat3(@sin(angle) * half[0]);
            ring_normals[at][side] = limb_ik.normalized(limb_ik.normalized(facing) * math.splat3(@max(ring.wide, 0.05)) + way * math.splat3(ring.past * 0.9));
        }
    }
    for (0..rings.len - 1) |at| for (0..sides) |side| {
        const beside = (side + 1) % sides;
        const corners = [6][2]usize{ .{ at, side }, .{ at, beside }, .{ at + 1, beside }, .{ at, side }, .{ at + 1, beside }, .{ at + 1, side } };
        for (corners) |corner| {
            const point = ring_points[corner[0]][corner[1]];
            const normal = ring_normals[corner[0]][corner[1]];
            try mesh.points.appendSlice(mesh.arena, &.{ point[0], point[1], point[2] });
            try mesh.normals.appendSlice(mesh.arena, &.{ normal[0], normal[1], normal[2] });
            const ring = &rings[corner[0]];
            const other = if (ring.along < 0.5) before else next;
            const shared: f32 = if (other == null) 0 else ring.shared;
            try mesh.joints.appendSlice(mesh.arena, &.{ @intCast(index), @intCast(other orelse 0), 0, 0 });
            try mesh.weights.appendSlice(mesh.arena, &.{ 1 - shared, shared, 0, 0 });
        }
    };
}

/// `figure` as a `.glb`. Caller frees.
fn encode(allocator: Allocator, figure: *const Figure) ![]u8 {
    const arena = figure.arena;
    const bones = figure.bones.items;
    var builder = anim_fixtures.Builder{ .allocator = arena };
    var primitives: std.Io.Writer.Allocating = .init(arena);
    var materials: std.Io.Writer.Allocating = .init(arena);
    for (figure.colours, 0..) |colour, which| {
        var mesh = Mesh{ .arena = arena };
        for (bones, 0..) |*bone, index| if (bone.colour == which) try addTube(&mesh, figure, @intCast(index));
        const count = mesh.points.items.len / 3;
        const position = try builder.floats(mesh.points.items, "VEC3", count);
        const normal = try builder.floats(mesh.normals.items, "VEC3", count);
        const joint = try builder.unsignedBytes(mesh.joints.items, "VEC4", count);
        const weight = try builder.floats(mesh.weights.items, "VEC4", count);
        const comma: []const u8 = if (which > 0) "," else "";
        try primitives.writer.print(
            \\{s}{{"attributes":{{"POSITION":{d},"NORMAL":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"material":{d}}}
        , .{ comma, position, normal, joint, weight, which });
        try materials.writer.print(
            \\{s}{{"pbrMetallicRoughness":{{"baseColorFactor":[{d},{d},{d},1],"roughnessFactor":0.8,"metallicFactor":0}}}}
        , .{ comma, colour[0], colour[1], colour[2] });
    }
    const binds = try arena.alloc(f32, bones.len * 16);
    for (bones, 0..) |*bone, index| {
        const back = limb_ik.conjugate(bone.frame);
        const matrix = math.mul(math.translationV(-bone.at), math.quatToMat(back));
        for (0..4) |row| binds[index * 16 + row * 4 ..][0..4].* = matrix[row];
    }
    const bind = try builder.floats(binds, "MAT4", bones.len);

    var animations: std.Io.Writer.Allocating = .init(arena);
    for (figure.clips.items, 0..) |*clip, which| {
        const times = try arena.alloc(f32, clip.count);
        for (times, 0..) |*time, picture| time.* = @as(f32, @floatFromInt(picture)) / rate;
        const input = try builder.floats(times, "SCALAR", clip.count);
        var samplers: std.Io.Writer.Allocating = .init(arena);
        var channels: std.Io.Writer.Allocating = .init(arena);
        for (clip.tracks, 0..) |*track, number| {
            const bone = &bones[track.bone];
            const above = if (bone.on) |on| bones[on].frame else math.qidentity;
            const values = try arena.alloc(f32, clip.count * 4);
            for (track.turns, 0..) |turn, picture| {
                values[picture * 4 ..][0..4].* = math.qmul(math.qmul(bone.frame, turn), limb_ik.conjugate(above));
            }
            const output = try builder.floats(values, "VEC4", clip.count);
            const comma: []const u8 = if (number > 0) "," else "";
            try samplers.writer.print(
                \\{s}{{"input":{d},"output":{d},"interpolation":"LINEAR"}}
            , .{ comma, input, output });
            try channels.writer.print(
                \\{s}{{"sampler":{d},"target":{{"node":{d},"path":"rotation"}}}}
            , .{ comma, number, track.bone });
        }
        const values = try arena.alloc(f32, clip.count * 3);
        for (clip.moves, 0..) |move, picture| {
            const at = bones[0].at + move;
            values[picture * 3 ..][0..3].* = .{ at[0], at[1], at[2] };
        }
        const output = try builder.floats(values, "VEC3", clip.count);
        try samplers.writer.print(
            \\,{{"input":{d},"output":{d},"interpolation":"LINEAR"}}
        , .{ input, output });
        try channels.writer.print(
            \\,{{"sampler":{d},"target":{{"node":0,"path":"translation"}}}}
        , .{clip.tracks.len});
        if (which > 0) try animations.writer.writeByte(',');
        try animations.writer.print(
            \\{{"name":"{s}","samplers":[{s}],"channels":[{s}]}}
        , .{ clip.name, samplers.written(), channels.written() });
    }

    var nodes: std.Io.Writer.Allocating = .init(arena);
    var joints: std.Io.Writer.Allocating = .init(arena);
    for (bones, 0..) |*bone, index| {
        const comma: []const u8 = if (index > 0) "," else "";
        try joints.writer.print("{s}{d}", .{ comma, index });
        const above = if (bone.on) |on| bones[on].frame else math.qidentity;
        const from = if (bone.on) |on| bones[on].at else math.vec3_zero;
        const at = math.rotate(limb_ik.conjugate(above), bone.at - from);
        const turn = math.qmul(bone.frame, limb_ik.conjugate(above));
        try nodes.writer.print(
            \\{s}{{"name":"{s}","translation":[{d},{d},{d}],"rotation":[{d},{d},{d},{d}]
        , .{ comma, bone.name, at[0], at[1], at[2], turn[0], turn[1], turn[2], turn[3] });
        var first = true;
        for (bones, 0..) |*child, number| {
            if (child.on != @as(?u32, @intCast(index))) continue;
            try nodes.writer.writeAll(if (first) ",\"children\":[" else ",");
            try nodes.writer.print("{d}", .{number});
            first = false;
        }
        if (!first) try nodes.writer.writeByte(']');
        try nodes.writer.writeByte('}');
    }
    const bin = builder.bin.items;
    const json = try std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0","generator":"zigame figure_fixture"}},
        \\"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],"materials":[{s}],
        \\"meshes":[{{"name":"Skin","primitives":[{s}]}}],
        \\"skins":[{{"joints":[{s}],"inverseBindMatrices":{d},"skeleton":0}}],
        \\"animations":[{s}],"nodes":[{s},{{"name":"Skin","mesh":0,"skin":0}}],
        \\"scenes":[{{"nodes":[0,{d}]}}],"scene":0}}
    , .{ bin.len, builder.views.items, builder.accessors.items, materials.written(), primitives.written(), joints.written(), bind, animations.written(), nodes.written(), bones.len });
    return gltf.encodeGlb(allocator, json, bin);
}

/// A person of this `build` with the hero's clips. Caller frees.
pub fn personGlb(allocator: Allocator, build: *const Build) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var figure = Figure{ .arena = arena.allocator(), .colours = build.colours, .own_axes = build.own_axes };
    try personBones(&figure, build);
    try addHeroClips(&figure, build);
    return encode(allocator, &figure);
}

/// The hero (see the file comment). Caller frees.
pub fn heroGlb(allocator: Allocator) ![]u8 {
    return personGlb(allocator, &hero_build);
}

/// The stocky one (see the file comment). Caller frees.
pub fn stockyGlb(allocator: Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var figure = Figure{ .arena = arena.allocator(), .colours = stocky_build.colours, .own_axes = stocky_build.own_axes };
    try personBones(&figure, &stocky_build);
    try addKeyed(&figure, &stocky_build, "Rest", &.{ .{ 0, .{} }, .{ 1, .{} } });
    return encode(allocator, &figure);
}

/// The strider (see the file comment). Caller frees.
pub fn striderGlb(allocator: Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var figure = Figure{ .arena = arena.allocator(), .colours = &.{ .{ 0.42, 0.5, 0.26 }, .{ 0.24, 0.22, 0.16 } } };
    try striderBones(&figure);
    try addStriderClip(&figure, "Idle", 3, false);
    try addStriderClip(&figure, "Walk", 0.8, true);
    return encode(allocator, &figure);
}

test {
    _ = @import("figure_fixture_tests.zig");
}
