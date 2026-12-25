//! **A clip made for one character, played on another** (docs/RENDERING.md →
//! "Clips from another model"): other proportions, other bone names, arms that
//! hang at rest where the other's are held out.
//!
//! For every thirtieth of a second of the clip, in the engine's frame:
//!
//! 1. **Turns.** How far each bone of the other has turned from rest is what
//!    its like (`bone_pairs.zig`) turns from its own rest, so a back keeps its
//!    own posture. The bones of an arm, a leg and a wing first come to point
//!    where the other's do at rest.
//! 2. **The hips** go as far from where they stand as the other's, by how long
//!    the legs of one are beside the other's. Where the trunk lies or sits on
//!    the ground, it lies on it with its own thickness.
//! 3. **Feet** go where the other's went, by the same measure, on the point of
//!    the sole that is lowest: a foot that stands on its toes stands on its own
//!    toes, still. The leg is bent to that by the knee it has.
//! 4. **Hands** stay as the arms' turns have them, but on the ground they are
//!    held to it, still, and where they meet they meet.
//!
//! Everything is a smooth function of the other's pose, so nothing jumps that
//! did not jump there. What comes out is a clip like any other of the model.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const gltf = @import("../assets/gltf.zig");
const bone_pairs = @import("bone_pairs.zig");
const foot_ik = @import("foot_ik.zig");
const limb_ik = @import("limb_ik.zig");
const mirrored = @import("mirrored.zig");
const pose_mod = @import("pose.zig");
const rig_mod = @import("rig.zig");
const root_motion = @import("root_motion.zig");

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const Quat = math.Quat;
const Vec = math.Vec;
const Rig = rig_mod.Rig;
const no_node = rig_mod.no_node;

/// Poses a second of a clip that comes out.
pub const rate: f32 = 30;
/// The longest clip that is carried over, seconds.
pub const max_seconds: f32 = 180;

/// A bone that points elsewhere at rest than it seems, in degrees about the
/// model's axes: what a person corrects a pairing by.
pub const Turned = struct { bone: []const u8, turn: [3]f32 };

pub const Options = struct {
    bones: []const bone_pairs.Named = &.{},
    turns: []const Turned = &.{},
    /// How long its steps are beside the other's (and how far its hips go
    /// along, up and down); null goes by the legs.
    stride: ?f32 = null,
    feet: bool = true,
    hands: bool = true,
};

pub const Error = error{
    /// One of the two has no skeleton.
    NoSkeleton,
    /// Nothing on one is like anything on the other.
    NothingAlike,
    OutOfMemory,
};

/// How well a clip came over.
pub const Fit = struct {
    /// The farthest a foot is from where it should be, metres: the leg is too
    /// short to get there.
    feet_off: f32 = 0,
    /// The same of a hand that is on the ground or at the other hand.
    hands_off: f32 = 0,
    /// The share of the clip a hand is held to the ground, and to the other.
    grounded: f32 = 0,
    together: f32 = 0,
};

/// A point of the flesh, where it is at rest.
const Spot = struct { node: u32, at: Vec };

/// Ways to look for the flesh's outermost points in.
const looks = blk: {
    const slant = 0.57735;
    var out: [14][3]f32 = undefined;
    for (0..3) |axis| for ([_]f32{ -1, 1 }, 0..) |sign, which| {
        out[axis * 2 + which] = .{ 0, 0, 0 };
        out[axis * 2 + which][axis] = sign;
    };
    for (0..8) |corner| {
        for (0..3) |axis| out[6 + corner][axis] = if ((corner >> @intCast(axis)) & 1 == 1) slant else -slant;
    }
    break :blk out;
};

/// One of the two characters.
const Body = struct {
    model: *const gltf.Model,
    rig: Rig,
    /// How each node stands at rest, and the way back from there.
    turns: []Quat,
    back: []Mat,
    /// Every node, each after the one above it.
    order: []u32,
    /// The outermost points of each bone's flesh.
    skin: []Spot,
    ground: f32,
    /// The armature's own root when that is not the hips.
    root: ?u32,

    fn init(arena: Allocator, model: *const gltf.Model) Error!Body {
        const rig = rig_mod.of(arena, model, model.import_root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSkeleton => return error.NoSkeleton,
        };
        const count = model.nodes.len;
        const turns = try arena.alloc(Quat, count);
        const back = try arena.alloc(Mat, count);
        for (rig.rest, turns, back) |rest, *turn, *way| {
            turn.* = limb_ik.rotationOf(rest);
            way.* = zm.inverse(rest);
        }
        var self = Body{ .model = model, .rig = rig, .turns = turns, .back = back, .order = try orderOf(arena, model), .skin = &.{}, .ground = rig.bounds.min[1], .root = null };
        self.skin = try outermost(arena, &self.rig, count);
        const first = root_motion.rootJoint(model) orelse return self;
        var walk = model.nodes[rig.pelvis].parent;
        var steps: u32 = 0;
        // A file may hang nodes from each other in a circle.
        while (walk) |node| : (steps += 1) {
            if (steps > gltf.max_node_depth) break;
            if (node == first) self.root = first;
            walk = model.nodes[node].parent;
        }
        return self;
    }

    fn at(self: *const Body, node: u32) Vec {
        return self.rig.origin(node);
    }

    /// Where `spot` is once the nodes stand as `world` has them.
    pub fn carried(self: *const Body, world: []const Mat, spot: Spot) Vec {
        const point = math.vec4(spot.at[0], spot.at[1], spot.at[2], 1);
        const moved = math.mul(math.mul(point, self.back[spot.node]), world[spot.node]);
        return math.vec3(moved[0], moved[1], moved[2]);
    }

    /// The lowest of `spots` in `world`.
    pub fn lowest(self: *const Body, world: []const Mat, spots: []const Spot) ?f32 {
        var least: ?f32 = null;
        for (spots) |spot| least = @min(least orelse std.math.inf(f32), self.carried(world, spot)[1]);
        return least;
    }

    /// The outermost points of the bones whose owner `wanted` says yes to.
    fn spotsOf(self: *const Body, arena: Allocator, context: anytype, comptime wanted: fn (@TypeOf(context), *const Rig, u32) bool) error{OutOfMemory}![]const Spot {
        var found: std.ArrayList(Spot) = .empty;
        for (self.skin) |spot| {
            const owner = self.rig.owner(spot.node) orelse continue;
            if (wanted(context, &self.rig, owner)) try found.append(arena, spot);
        }
        return found.items;
    }
};

fn orderOf(arena: Allocator, model: *const gltf.Model) error{OutOfMemory}![]u32 {
    const order = try arena.alloc(u32, model.nodes.len);
    const placed = try arena.alloc(bool, model.nodes.len);
    @memset(placed, false);
    var count: usize = 0;
    var passes: u32 = 0;
    while (count < order.len and passes <= gltf.max_node_depth) : (passes += 1) {
        for (model.nodes, 0..) |*node, index| {
            if (placed[index]) continue;
            if (node.parent) |parent| if (!placed[parent]) continue;
            placed[index] = true;
            order[count] = @intCast(index);
            count += 1;
        }
    }
    // A chain deeper than any file has: what is left stands where it is.
    return order[0..count];
}

fn outermost(arena: Allocator, rig: *const Rig, nodes: usize) error{OutOfMemory}![]Spot {
    const best = try arena.alloc([looks.len]?[3]f32, nodes);
    @memset(best, @splat(null));
    const farthest = try arena.alloc([looks.len]f32, nodes);
    @memset(farthest, @splat(-std.math.inf(f32)));
    for (rig.points) |*point| {
        for (looks, 0..) |look, which| {
            const reach = point.at[0] * look[0] + point.at[1] * look[1] + point.at[2] * look[2];
            if (reach <= farthest[point.bone][which]) continue;
            farthest[point.bone][which] = reach;
            best[point.bone][which] = point.at;
        }
    }
    var spots: std.ArrayList(Spot) = .empty;
    for (best, 0..) |*of_node, node| for (of_node) |found| {
        const place = found orelse continue;
        try spots.append(arena, .{ .node = @intCast(node), .at = math.vec3(place[0], place[1], place[2]) });
    };
    return spots.items;
}

/// A leg on both: this model's joints, and the two ends of the sole.
const Leg = struct {
    limb: *const rig_mod.Limb,
    hip: u32,
    knee: u32,
    foot: u32,
    mine: [2]Spot,
    theirs: [2]Spot,
    length: f32,
};

/// An arm on both.
const Arm = struct {
    limb: *const rig_mod.Limb,
    shoulder: u32,
    elbow: u32,
    hand: u32,
    their_shoulder: u32,
    palm: Spot,
    their_palm: Spot,
    skin: []const Spot,
    their_skin: []const Spot,
};

/// What one moment of the other's clip asks for.
const Moment = struct {
    /// By pair: how the bone stands in the engine's frame.
    turns: []Quat,
    hips: Vec,
    root: Vec,
    /// By leg: where its ankle goes.
    feet: []Vec,
    /// By arm: how much it is held to the ground, where on it the other's is by
    /// this one's measure, and how far up its hand has to go.
    ground: []f32,
    flat: []Vec,
    lift: []f32,
    /// How much the first two hands are at each other, and from one to the
    /// other.
    together: f32 = 0,
    apart: Vec = math.vec3_zero,
};

/// Everything that stays the same from clip to clip.
pub const Retarget = struct {
    arena: Allocator,
    mine: Body,
    theirs: Body,
    pairs: bone_pairs.Pairs,
    /// By pair: from how the bone stands at rest to where the other's points.
    leads: []Quat,
    /// The other's frame in this one's: both may face any way.
    turned: Quat,
    size: f32,
    options: Options,
    legs: []Leg = &.{},
    arms: []Arm = &.{},
    trunk: []const Spot = &.{},
    their_trunk: []const Spot = &.{},
    /// How far apart the other's shoulders are, and this one's hands beside
    /// its.
    shoulders: f32 = 0,
    hands: f32 = 1,

    /// Read both skeletons. `arena` keeps everything; both models must outlive
    /// it.
    pub fn init(arena: Allocator, mine: *const gltf.Model, theirs: *const gltf.Model, options: Options) Error!Retarget {
        const my_body = try Body.init(arena, mine);
        const their_body = try Body.init(arena, theirs);
        const pairs = try bone_pairs.of(arena, mine, &my_body.rig, theirs, &their_body.rig, options.bones);
        if (pairs.list.len == 0) return error.NothingAlike;
        var self = Retarget{
            .arena = arena,
            .mine = my_body,
            .theirs = their_body,
            .pairs = pairs,
            .leads = try arena.alloc(Quat, pairs.list.len),
            .turned = facing(&their_body.rig, &my_body.rig),
            .size = 1,
            .options = options,
        };
        try self.findLimbs();
        self.size = std.math.clamp(options.stride orelse self.legsBeside(), 1e-3, 1e3);
        for (pairs.list, self.leads) |*pair, *lead| {
            lead.* = if (pair.points) self.leadOf(pair) else math.qidentity;
            for (options.turns) |*said| if (std.mem.eql(u8, said.bone, mine.nodes[pair.bone].name)) {
                lead.* = math.qmul(lead.*, euler.quatFromDegrees(said.turn));
            };
        }
        self.trunk = try self.mine.spotsOf(arena, {}, isTrunk);
        self.their_trunk = try self.theirs.spotsOf(arena, {}, isTrunk);
        return self;
    }

    /// The first bone of each arm, leg, wing and tail of this model that
    /// follows nothing of the other's: it stays as it is at rest. One a
    /// correction gives to no bone ("") is left out: that is meant.
    pub fn idleLimbs(self: *const Retarget, arena: Allocator) error{OutOfMemory}![]const u32 {
        var idle: std.ArrayList(u32) = .empty;
        for (self.mine.rig.limbs) |*limb| {
            if (limb.kind == .chain or limb.bones.len == 0) continue;
            const follows = for (limb.bones) |bone| {
                if (self.pairs.of(bone) != null) break true;
            } else for (self.options.bones) |*said| {
                if (std.mem.eql(u8, said.bone, self.mine.model.nodes[limb.bones[0]].name)) break true;
            } else false;
            if (!follows) try idle.append(arena, limb.bones[0]);
        }
        return idle.items;
    }

    fn isTrunk(_: void, rig: *const Rig, bone: u32) bool {
        return switch (rig.roles[bone]) {
            .pelvis, .spine, .chest, .neck, .head => true,
            else => false,
        };
    }

    fn isBone(wanted: u32, rig: *const Rig, bone: u32) bool {
        _ = rig;
        return bone == wanted;
    }

    fn isFootOf(limb: *const rig_mod.Limb, rig: *const Rig, bone: u32) bool {
        return rig.roles[bone] == .foot and std.mem.indexOfScalar(u32, limb.bones, bone) != null;
    }

    fn first(rig: *const Rig, limb: *const rig_mod.Limb, role: rig_mod.Role) ?u32 {
        for (limb.bones) |bone| if (rig.roles[bone] == role) return bone;
        return null;
    }

    fn findLimbs(self: *Retarget) !void {
        var legs: std.ArrayList(Leg) = .empty;
        var arms: std.ArrayList(Arm) = .empty;
        const mine = &self.mine;
        const theirs = &self.theirs;
        for (self.pairs.limbs) |*pair| switch (pair.mine.kind) {
            .leg => {
                const hip = first(&mine.rig, pair.mine, .thigh) orelse continue;
                const knee = first(&mine.rig, pair.mine, .shin) orelse continue;
                const foot = first(&mine.rig, pair.mine, .foot) orelse continue;
                const their_foot = first(&theirs.rig, pair.theirs, .foot) orelse continue;
                const their_hip = first(&theirs.rig, pair.theirs, .thigh) orelse continue;
                const length = math.length3(theirs.at(their_foot) - theirs.at(their_hip))[0];
                try legs.append(self.arena, .{
                    .limb = pair.mine,
                    .hip = hip,
                    .knee = knee,
                    .foot = foot,
                    .mine = soleOf(mine, try mine.spotsOf(self.arena, pair.mine, isFootOf), foot),
                    .theirs = soleOf(theirs, try theirs.spotsOf(self.arena, pair.theirs, isFootOf), their_foot),
                    .length = length,
                });
            },
            .arm => {
                const shoulder = first(&mine.rig, pair.mine, .upper_arm) orelse continue;
                const elbow = first(&mine.rig, pair.mine, .forearm) orelse continue;
                const hand = first(&mine.rig, pair.mine, .hand) orelse continue;
                const their_hand = first(&theirs.rig, pair.theirs, .hand) orelse continue;
                const their_shoulder = first(&theirs.rig, pair.theirs, .upper_arm) orelse continue;
                const skin = try mine.spotsOf(self.arena, hand, isBone);
                const their_skin = try theirs.spotsOf(self.arena, their_hand, isBone);
                try arms.append(self.arena, .{
                    .limb = pair.mine,
                    .shoulder = shoulder,
                    .elbow = elbow,
                    .hand = hand,
                    .their_shoulder = their_shoulder,
                    .palm = .{ .node = hand, .at = middleOf(skin) orelse mine.at(hand) },
                    .their_palm = .{ .node = their_hand, .at = middleOf(their_skin) orelse theirs.at(their_hand) },
                    .skin = skin,
                    .their_skin = their_skin,
                });
            },
            else => {},
        };
        self.legs = legs.items;
        self.arms = arms.items;
        if (self.arms.len < 2) return;
        self.shoulders = math.length3(theirs.at(self.arms[0].their_shoulder) - theirs.at(self.arms[1].their_shoulder))[0];
        self.hands = std.math.clamp(mine.rig.reach[self.arms[0].hand] / @max(theirs.rig.reach[self.arms[0].their_palm.node], 1e-6), 1e-3, 1e3);
    }

    /// How long this one's legs are beside the other's; without legs, how high
    /// its hips stand, or its size.
    fn legsBeside(self: *const Retarget) f32 {
        var mine: f32 = 0;
        var theirs: f32 = 0;
        for (self.pairs.limbs) |*pair| {
            if (pair.mine.kind != .leg) continue;
            const own = stretchOf(&self.mine, pair.mine) orelse continue;
            const other = stretchOf(&self.theirs, pair.theirs) orelse continue;
            mine += own;
            theirs += other;
        }
        if (mine > 1e-6 and theirs > 1e-6) return mine / theirs;
        const height = self.mine.at(self.mine.rig.pelvis)[1] - self.mine.ground;
        const other = self.theirs.at(self.theirs.rig.pelvis)[1] - self.theirs.ground;
        if (height > 0.1 * self.mine.rig.size and other > 0.1 * self.theirs.rig.size) return height / other;
        return self.mine.rig.size / @max(self.theirs.rig.size, 1e-6);
    }

    /// How long the longest leg of this model is, metres; 0 without any.
    pub fn legLength(self: *const Retarget) f32 {
        var longest: f32 = 0;
        for (self.mine.rig.limbs) |*limb| if (limb.kind == .leg) {
            longest = @max(longest, stretchOf(&self.mine, limb) orelse 0);
        };
        return longest;
    }

    fn stretchOf(body: *const Body, limb: *const rig_mod.Limb) ?f32 {
        const hip = first(&body.rig, limb, .thigh) orelse return null;
        const knee = first(&body.rig, limb, .shin) orelse return null;
        const foot = first(&body.rig, limb, .foot) orelse return null;
        return math.length3(body.at(knee) - body.at(hip))[0] + math.length3(body.at(foot) - body.at(knee))[0];
    }

    /// From where the pair's bone points at rest to where the other's does.
    fn leadOf(self: *const Retarget, pair: *const bone_pairs.Pair) Quat {
        const own = wayOf(&self.mine, pair.bone) orelse return math.qidentity;
        var other = wayOf(&self.theirs, pair.to) orelse return math.qidentity;
        if (pair.from != pair.to) if (wayOf(&self.theirs, pair.from)) |before| {
            if (self.theirs.rig.roles[pair.from] == self.theirs.rig.roles[pair.to]) other = math.lerp(before, other, pair.share);
        };
        return limb_ik.arc(own, math.rotate(self.turned, other), std.math.pi);
    }

    // ─── One clip ───────────────────────────────────────────────────────────

    /// `source`, a clip of the other model, as one of this model called `name`.
    /// `keep` is the memory the clip lives in (the model's arena).
    pub fn clip(self: *const Retarget, keep: Allocator, scratch: Allocator, source: *const gltf.Animation, name: []const u8, fit: ?*Fit) error{OutOfMemory}!gltf.Animation {
        const stepped = isStepped(source);
        const times = if (stepped) try keysOf(keep, source) else try evenTimes(keep, source.duration);
        const moments = try scratch.alloc(Moment, times.len);
        var pose = try pose_mod.Pose.initRest(scratch, self.theirs.model);
        const world = try scratch.alloc(Mat, self.mine.model.nodes.len);
        const wanted = try scratch.alloc(?Quat, self.mine.model.nodes.len);
        const travel = self.travelOf(source);
        // How the other stands is needed for one picture only: kept for a whole
        // clip it is a matrix a bone a picture.
        var picture = std.heap.ArenaAllocator.init(scratch);
        defer picture.deinit();
        for (times, moments) |time, *moment| {
            _ = picture.reset(.retain_capacity);
            pose.reset(self.theirs.model);
            pose.sample(source, time);
            const theirs = try self.standing(picture.allocator(), &pose);
            moment.* = try self.read(scratch, theirs, world, wanted, travel * math.splat3(if (source.duration > 0) time / source.duration else 0));
        }
        const offsets = try self.handOffsets(scratch, moments, world, wanted);
        const channels = try self.openChannels(keep, times.len);
        var measured = Fit{};
        for (moments, 0..) |*moment, index| {
            self.place(world, wanted, moment);
            self.bend(world, moment, offsets, &measured);
            self.place(world, wanted, moment);
            channels.write(self, world, index);
        }
        const held: f32 = @floatFromInt(@max(moments.len, 1));
        measured.grounded /= held;
        measured.together /= held;
        if (fit) |out| out.* = measured;
        return channels.finish(self, keep, name, times, source.duration, if (stepped) .step else .linear);
    }

    /// Where every node of the other stands, in the engine's frame.
    fn standing(self: *const Retarget, scratch: Allocator, pose: *const pose_mod.Pose) ![]Mat {
        const matrices = try limb_ik.worldOf(scratch, self.theirs.model, pose);
        for (matrices) |*matrix| matrix.* = math.mul(matrix.*, self.theirs.model.import_root);
        return matrices;
    }

    /// How far the clip carries the other's hips over the ground, for a model
    /// whose armature has a root of its own to travel by.
    fn travelOf(self: *const Retarget, source: *const gltf.Animation) Vec {
        if (self.mine.root == null or self.theirs.root != null) return math.vec3_zero;
        const root = root_motion.rootJoint(self.theirs.model) orelse return math.vec3_zero;
        const along = root_motion.clipTravel(self.theirs.model, source, root, 0, source.duration, false);
        const turned = math.mul(math.vec4(along[0], along[1], along[2], 0), self.theirs.model.import_root);
        return self.brought(math.vec3(turned[0], 0, turned[2]));
    }

    /// A stretch of the other's space in this one's.
    fn brought(self: *const Retarget, stretch: Vec) Vec {
        return math.rotate(self.turned, stretch) * math.splat3(self.size);
    }

    /// How far `node` of the other has turned from rest, in this one's frame.
    fn turnedBy(self: *const Retarget, theirs: []const Mat, node: u32) Quat {
        const turn = math.qmul(limb_ik.conjugate(self.theirs.turns[node]), limb_ik.rotationOf(theirs[node]));
        return zm.normalize4(math.qmul(math.qmul(limb_ik.conjugate(self.turned), turn), self.turned));
    }

    /// What the other, standing as `theirs`, asks of this one.
    fn read(self: *const Retarget, scratch: Allocator, theirs: []const Mat, world: []Mat, wanted: []?Quat, travel: Vec) !Moment {
        var moment = Moment{
            .turns = try scratch.alloc(Quat, self.pairs.list.len),
            .hips = undefined,
            .root = math.vec3_zero,
            .feet = try scratch.alloc(Vec, self.legs.len),
            .ground = try scratch.alloc(f32, self.arms.len),
            .flat = try scratch.alloc(Vec, self.arms.len),
            .lift = try scratch.alloc(f32, self.arms.len),
        };
        for (self.pairs.list, self.leads, moment.turns) |*pair, lead, *turn| {
            var by = self.turnedBy(theirs, pair.from);
            if (pair.from != pair.to) by = limb_ik.slerpShort(by, self.turnedBy(theirs, pair.to), pair.share);
            turn.* = zm.normalize4(math.qmul(math.qmul(self.mine.turns[pair.bone], lead), by));
        }
        const pelvis = self.theirs.rig.pelvis;
        moment.hips = self.mine.at(self.mine.rig.pelvis) + self.brought(limb_ik.positionOf(theirs[pelvis]) - self.theirs.at(pelvis));
        if (self.mine.root) |_| {
            moment.root = if (self.theirs.root) |root| self.brought(limb_ik.positionOf(theirs[root]) - self.theirs.at(root)) else travel;
        }
        self.place(world, wanted, &moment);

        // Lying or sitting, it is as high as it is thick.
        if (self.theirs.lowest(theirs, self.their_trunk)) |low| if (self.mine.lowest(world, self.trunk)) |own| {
            const above = low - self.theirs.ground;
            const on_it = 1 - smooth(above / self.theirs.rig.height(), 0.03, 0.16);
            const shift = math.vec3(0, on_it * (self.size * above - (own - self.mine.ground)), 0);
            moment.hips += shift;
            for (world) |*matrix| matrix[3] += shift;
        };

        for (self.legs, moment.feet) |*leg, *goal| {
            var spots: [2]Vec = undefined;
            var heights: [2]f32 = undefined;
            for (leg.mine, leg.theirs, &spots, &heights) |own, other, *spot, *height| {
                const now = self.theirs.carried(theirs, other);
                height.* = now[1] - other.at[1];
                const goes = own.at + self.brought(now - other.at);
                spot.* = goes - (self.mine.carried(world, own) - limb_ik.positionOf(world[leg.foot]));
            }
            const share = smooth(0.5 + (heights[1] - heights[0]) / (0.08 * leg.length), 0, 1);
            goal.* = math.lerp(spots[1], spots[0], share);
        }
        for (self.arms, moment.ground, moment.flat, moment.lift) |*arm, *ground, *flat, *lift| {
            const low = (self.theirs.lowest(theirs, arm.their_skin) orelse std.math.inf(f32)) - self.theirs.ground;
            ground.* = 1 - smooth(low / self.theirs.rig.height(), 0.012, 0.07);
            flat.* = self.brought(self.theirs.carried(theirs, arm.their_palm));
            const own = (self.mine.lowest(world, arm.skin) orelse 0) - self.mine.ground;
            lift.* = if (ground.* > 0) self.size * low - own else 0;
        }
        if (self.arms.len >= 2 and self.shoulders > 1e-6) {
            const from = self.theirs.carried(theirs, self.arms[0].their_palm);
            const to = self.theirs.carried(theirs, self.arms[1].their_palm);
            moment.together = 1 - smooth(math.length3(to - from)[0] / self.shoulders, 0.3, 0.8);
            moment.apart = math.rotate(self.turned, to - from) * math.splat3(self.hands);
        }
        return moment;
    }

    /// Where on the ground each hand stands beside the other's: one place for
    /// the whole clip, or it would slide.
    fn handOffsets(self: *const Retarget, scratch: Allocator, moments: []const Moment, world: []Mat, wanted: []?Quat) ![]Vec {
        const offsets = try scratch.alloc(Vec, self.arms.len);
        const weights = try scratch.alloc(f32, self.arms.len);
        @memset(offsets, math.vec3_zero);
        @memset(weights, 0);
        for (moments) |*moment| {
            const any = for (moment.ground) |ground| {
                if (ground > 0) break true;
            } else false;
            if (!any) continue;
            self.place(world, wanted, moment);
            for (self.arms, moment.ground, moment.flat, offsets, weights) |*arm, ground, flat, *offset, *weight| {
                const palm = self.mine.carried(world, arm.palm);
                offset.* += math.vec3(palm[0] - flat[0], 0, palm[2] - flat[2]) * math.splat3(ground);
                weight.* += ground;
            }
        }
        for (offsets, weights) |*offset, weight| offset.* = if (weight > 0) offset.* / math.splat3(weight) else math.vec3_zero;
        return offsets;
    }

    /// Stand this one up: every paired bone turned as `moment` has it, the rest
    /// as the bones above have them.
    fn place(self: *const Retarget, world: []Mat, wanted: []?Quat, moment: *const Moment) void {
        @memset(wanted, null);
        for (self.pairs.list, moment.turns) |*pair, turn| wanted[pair.bone] = turn;
        const model = self.mine.model;
        for (self.mine.order) |index| {
            const node = &model.nodes[index];
            const above = if (node.parent) |parent| world[parent] else model.import_root;
            var matrix = math.mul(node.matrix, above);
            if (index == self.mine.rig.pelvis) {
                matrix[3] = math.vec4(moment.hips[0], moment.hips[1], moment.hips[2], 1);
            } else if (self.mine.root == index) {
                matrix[3] += math.vec4(moment.root[0], moment.root[1], moment.root[2], 0);
            }
            if (wanted[index]) |turn| matrix = turnedTo(matrix, turn);
            world[index] = matrix;
        }
    }

    /// Bend the legs and the arms that have somewhere to be.
    fn bend(self: *const Retarget, world: []const Mat, moment: *Moment, offsets: []const Vec, fit: *Fit) void {
        if (self.options.feet) for (self.legs, moment.feet) |*leg, goal| {
            const short = self.bendLimb(world, moment, leg.limb, .{ leg.hip, leg.knee, leg.foot }, .{ .thigh, .shin }, goal, 1);
            fit.feet_off = @max(fit.feet_off, short);
        };
        if (!self.options.hands) return;
        const count = @min(self.arms.len, moment.ground.len);
        var middle = math.vec3_zero;
        var palms: [2]Vec = @splat(math.vec3_zero);
        for (0..@min(count, 2)) |which| palms[which] = self.mine.carried(world, self.arms[which].palm);
        middle = (palms[0] + palms[1]) * math.splat3(0.5);
        for (self.arms[0..count], 0..) |*arm, which| {
            const palm = if (which < 2) palms[which] else self.mine.carried(world, arm.palm);
            const ground = moment.ground[which];
            var goal = palm;
            if (ground > 0) {
                const stands = moment.flat[which] + offsets[which];
                goal = math.lerp(palm, math.vec3(stands[0], palm[1] + moment.lift[which], stands[2]), ground);
            }
            const meets = if (which < 2 and count >= 2) moment.together * (1 - ground) else 0;
            if (meets > 0) {
                const side: f32 = if (which == 0) -0.5 else 0.5;
                goal = math.lerp(goal, middle + moment.apart * math.splat3(side), meets);
            }
            const much = @max(ground, meets);
            if (!(much > 0)) continue;
            fit.grounded += if (ground > 0.5) @as(f32, 1) / @as(f32, @floatFromInt(count)) else 0;
            if (which == 0 and meets > 0.5) fit.together += 1;
            const wrist = goal - (palm - limb_ik.positionOf(world[arm.hand]));
            const short = self.bendLimb(world, moment, arm.limb, .{ arm.shoulder, arm.elbow, arm.hand }, .{ .upper_arm, .forearm }, wrist, 1);
            fit.hands_off = @max(fit.hands_off, short * much);
        }
    }

    /// Turn the two stretches of a limb so its end is at `goal`; the end keeps
    /// how it stands. Answers how far short it stays, metres.
    fn bendLimb(self: *const Retarget, world: []const Mat, moment: *Moment, limb: *const rig_mod.Limb, joints: [3]u32, stretches: [2]rig_mod.Role, goal: Vec, weight: f32) f32 {
        const start = limb_ik.positionOf(world[joints[0]]);
        const middle = limb_ik.positionOf(world[joints[1]]);
        const end = limb_ik.positionOf(world[joints[2]]);
        const upper = math.length3(middle - start)[0];
        const lower = math.length3(end - middle)[0];
        const solution = foot_ik.solveTwoBone(start, middle, end, math.lerp(end, goal, weight), self.bendsTo(world, limb, joints));
        for (self.pairs.list, moment.turns) |*pair, *turn| {
            if (std.mem.indexOfScalar(u32, limb.bones, pair.bone) == null) continue;
            const role = self.mine.rig.roles[pair.bone];
            if (role == stretches[0]) turn.* = zm.normalize4(math.qmul(turn.*, solution.hip));
            if (role == stretches[1]) turn.* = zm.normalize4(math.qmul(math.qmul(turn.*, solution.knee), solution.hip));
        }
        return @max(math.length3(goal - start)[0] - upper - lower, 0);
    }

    /// Which way a straight limb bends: as it does at rest, else a knee to the
    /// front and an elbow to the back.
    fn bendsTo(self: *const Retarget, world: []const Mat, limb: *const rig_mod.Limb, joints: [3]u32) Vec {
        const body = &self.mine;
        const start = body.at(joints[0]);
        const line = body.at(joints[2]) - start;
        const knee = body.at(joints[1]) - start;
        const length = @max(math.dot3(line, line)[0], 1e-12);
        const off = knee - line * math.splat3(math.dot3(knee, line)[0] / length);
        const way = if (math.length3(off)[0] > 0.03 * @sqrt(length)) off else if (limb.kind == .leg) body.rig.front else -body.rig.front;
        const turned = math.qmul(limb_ik.conjugate(body.turns[joints[0]]), limb_ik.rotationOf(world[joints[0]]));
        return math.rotate(turned, way);
    }

    fn openChannels(self: *const Retarget, keep: Allocator, count: usize) !Channels {
        const channels = Channels{
            .turns = try keep.alloc(f32, self.pairs.list.len * count * 4),
            .hips = try keep.alloc(f32, count * 3),
            .root = if (self.mine.root != null) try keep.alloc(f32, count * 3) else &.{},
            .count = count,
        };
        return channels;
    }
};

/// The keys of a clip as they are written.
const Channels = struct {
    /// By pair, `count` quaternions each.
    turns: []f32,
    hips: []f32,
    root: []f32,
    count: usize,

    fn write(self: *const Channels, from: *const Retarget, world: []const Mat, index: usize) void {
        const model = from.mine.model;
        for (from.pairs.list, 0..) |*pair, number| {
            const above = aboveOf(model, world, pair.bone);
            const side = mirrored.Side.of(mirrored.isMirror(above), model.nodes[pair.bone].rest().size);
            var local = side.write(zm.normalize4(math.qmul(limb_ik.rotationOf(world[pair.bone]), limb_ik.conjugate(limb_ik.rotationOf(above)))));
            const row = self.turns[(number * self.count + index) * 4 ..][0..4];
            if (index > 0) {
                const before = self.turns[(number * self.count + index - 1) * 4 ..][0..4];
                const same = before[0] * local[0] + before[1] * local[1] + before[2] * local[2] + before[3] * local[3];
                if (same < 0) local = -local;
            }
            row.* = local;
        }
        put(self.hips, index, model, world, from.mine.rig.pelvis);
        if (from.mine.root) |root| put(self.root, index, model, world, root);
    }

    fn put(values: []f32, index: usize, model: *const gltf.Model, world: []const Mat, node: u32) void {
        const local = math.mul(world[node][3], zm.inverse(aboveOf(model, world, node)));
        values[index * 3 ..][0..3].* = .{ local[0], local[1], local[2] };
    }

    fn aboveOf(model: *const gltf.Model, world: []const Mat, node: u32) Mat {
        return if (model.nodes[node].parent) |parent| world[parent] else model.import_root;
    }

    fn finish(self: *const Channels, from: *const Retarget, keep: Allocator, name: []const u8, times: []const f32, duration: f32, interpolation: gltf.Interpolation) !gltf.Animation {
        const model = from.mine.model;
        var channels: std.ArrayList(gltf.Channel) = .empty;
        var samplers: std.ArrayList(gltf.Sampler) = .empty;
        for (from.pairs.list, 0..) |*pair, number| {
            const values = self.turns[number * self.count * 4 ..][0 .. self.count * 4];
            const rest: [4]f32 = model.nodes[pair.bone].rest().turn;
            const still = isStill(values, 4);
            if (still and near(values[0..4], &rest)) continue;
            try channels.append(keep, .{ .node = pair.bone, .path = .rotation, .sampler = @intCast(samplers.items.len) });
            try samplers.append(keep, samplerOf(times, values, 4, still, interpolation));
        }
        for ([_]struct { u32, []const f32 }{ .{ from.mine.rig.pelvis, self.hips }, .{ from.mine.root orelse no_node, self.root } }) |moves| {
            if (moves[1].len == 0) continue;
            const rest: [4]f32 = model.nodes[moves[0]].rest().move;
            const still = isStill(moves[1], 3);
            if (still and near(moves[1][0..3], rest[0..3])) continue;
            try channels.append(keep, .{ .node = moves[0], .path = .translation, .sampler = @intCast(samplers.items.len) });
            try samplers.append(keep, samplerOf(times, moves[1], 3, still, interpolation));
        }
        return .{ .name = name, .channels = channels.items, .samplers = samplers.items, .duration = duration, .source = .borrowed };
    }

    fn samplerOf(times: []const f32, values: []const f32, components: u32, still: bool, interpolation: gltf.Interpolation) gltf.Sampler {
        const keys = if (still) @min(times.len, 1) else times.len;
        return .{ .times = times[0..keys], .values = values[0 .. keys * components], .components = components, .interpolation = interpolation };
    }
};

fn isStill(values: []const f32, components: usize) bool {
    for (values, 0..) |value, index| if (@abs(value - values[index % components]) > 2e-5) return false;
    return true;
}

fn near(values: []const f32, others: []const f32) bool {
    for (values, others) |one, other| if (@abs(one - other) > 2e-5) return false;
    return true;
}

/// `matrix` with its rows turned to `turn`, its place and size kept.
fn turnedTo(matrix: Mat, turn: Quat) Mat {
    var out = math.quatToMat(turn);
    if (mirrored.isMirror(matrix)) out[0] = -out[0];
    for (0..3) |row| out[row] *= math.splat3(math.length3(matrix[row])[0]);
    out[3] = matrix[3];
    return out;
}

/// From the frame one rig faces in to the other's.
fn facing(from: *const Rig, to: *const Rig) Quat {
    const yaw = std.math.atan2(from.front[2] * to.front[0] - from.front[0] * to.front[2], from.front[0] * to.front[0] + from.front[2] * to.front[2]);
    return math.quatFromNormAxisAngle(math.vec3_up, yaw);
}

/// Where a bone points at rest: to the limb's next joint, a finger's next, or
/// the middle of its own flesh.
fn wayOf(body: *const Body, bone: u32) ?Vec {
    const rig = &body.rig;
    for (rig.limbs) |*limb| {
        const place = std.mem.indexOfScalar(u32, limb.bones, bone) orelse continue;
        if (place + 1 < limb.bones.len) return wayTo(body, bone, body.at(limb.bones[place + 1]));
    }
    if (rig.roles[bone] == .rider) for (rig.parents, 0..) |parent, child| {
        if (parent == bone and rig.names[child].kind == rig.names[bone].kind) return wayTo(body, bone, body.at(@intCast(child)));
    };
    var sum = math.vec3_zero;
    var count: f32 = 0;
    for (body.skin) |spot| {
        if (spot.node != bone and rig.owner(spot.node) != bone) continue;
        sum += spot.at;
        count += 1;
    }
    return if (count > 0) wayTo(body, bone, sum / math.splat3(count)) else null;
}

fn wayTo(body: *const Body, bone: u32, to: Vec) ?Vec {
    const way = to - body.at(bone);
    const length = math.length3(way)[0];
    return if (length > 1e-4 * body.rig.size) way / math.splat3(length) else null;
}

fn middleOf(spots: []const Spot) ?Vec {
    if (spots.len == 0) return null;
    var sum = math.vec3_zero;
    for (spots) |spot| sum += spot.at;
    return sum / math.splat3(@as(f32, @floatFromInt(spots.len)));
}

/// The two ends of a sole, front and back, on the ground: of the points near
/// its lowest, the farthest each way.
fn soleOf(body: *const Body, spots: []const Spot, foot: u32) [2]Spot {
    var low = std.math.inf(f32);
    for (spots) |spot| low = @min(low, spot.at[1]);
    const edge = low + 0.03 * body.rig.height();
    var ends = [2]Spot{ .{ .node = foot, .at = body.at(foot) }, .{ .node = foot, .at = body.at(foot) } };
    var reach = [2]f32{ -std.math.inf(f32), -std.math.inf(f32) };
    for (spots) |spot| {
        if (spot.at[1] > edge) continue;
        const along = math.dot3(spot.at, body.rig.front)[0];
        for ([_]f32{ along, -along }, &reach, &ends) |far, *best, *end| if (far > best.*) {
            best.* = far;
            end.* = spot;
        };
    }
    for (&ends) |*end| end.at[1] = @min(end.at[1], edge);
    return ends;
}

/// 0 at `from`, 1 at `to`, level at both.
fn smooth(value: f32, from: f32, to: f32) f32 {
    const share = std.math.clamp((value - from) / (to - from), 0, 1);
    return share * share * (3 - 2 * share);
}

/// Whether every bone of the clip holds each key until the next: drawn pose by
/// pose, on purpose.
fn isStepped(source: *const gltf.Animation) bool {
    for (source.channels) |channel| {
        if (channel.path == .weights) continue;
        if (source.samplers[channel.sampler].interpolation != .step) return false;
    }
    return source.channels.len > 0;
}

fn keysOf(keep: Allocator, source: *const gltf.Animation) ![]f32 {
    var times: std.ArrayList(f32) = .empty;
    for (source.samplers) |*sampler| try times.appendSlice(keep, sampler.times);
    // Tracks without a key: one picture, of nothing.
    if (times.items.len == 0) try times.append(keep, 0);
    std.mem.sort(f32, times.items, {}, std.sort.asc(f32));
    var count: usize = 0;
    for (times.items) |time| {
        if (count > 0 and time - times.items[count - 1] < 1e-4) continue;
        times.items[count] = time;
        count += 1;
    }
    return times.items[0..@min(count, @as(usize, @intFromFloat(max_seconds * rate)))];
}

fn evenTimes(keep: Allocator, duration: f32) ![]f32 {
    const seconds = std.math.clamp(duration, 0, max_seconds);
    const count: usize = @as(usize, @intFromFloat(@ceil(seconds * rate - 1e-3))) + 1;
    const times = try keep.alloc(f32, count);
    for (times, 0..) |*time, index| time.* = @min(@as(f32, @floatFromInt(index)) / rate, seconds);
    return times;
}

test {
    _ = @import("retarget_tests.zig");
}
