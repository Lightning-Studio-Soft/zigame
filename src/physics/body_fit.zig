//! **A physics body for any skeleton** (docs/PHYSICS.md → "A body from a
//! skeleton"): which bones get a part, the capsule, box or ball round what
//! each one moves, how each joint bends, what each part weighs. The result is
//! an ordinary body file (`skeleton_body.zig`), so what this guesses wrong is
//! put right by hand.
//!
//! - **Parts.** `animation/rig.zig` says what each bone is. The hips, the
//!   trunk in stretches, the head, and every stretch of a limb get one; a bone
//!   too short to bend visibly goes with the bone above it, and so do fingers,
//!   toes, the face and clothes.
//! - **Shapes** come from the skinned vertices a part moves, not from the
//!   bones: how far they spread along the part and across it, the farthest few
//!   left out so one stray vertex can't blow a leg up. Two legs side by side
//!   never overlap.
//! - **Joints.** A knee bends the way it is already bent at rest, or back when
//!   it stands straight; an elbow bends forward; a hip, a shoulder, a neck, a
//!   tail turn every way, each as far as its kind does. The model's own clips
//!   then widen what they need: no joint is held short of a pose the character
//!   takes.
//! - **Weights** come from the volumes, at the density of a body, and no part
//!   is so light that it can't hold up the one it hangs from.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const steady = @import("../math/steady.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const pose_mod = @import("../animation/pose.zig");
const rig_mod = @import("../animation/rig.zig");
const skeleton_body = @import("skeleton_body.zig");
const body_plan = @import("body_plan.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const Quat = math.Quat;
const Rig = rig_mod.Rig;
const Role = rig_mod.Role;
const Body = skeleton_body.Body;
const Part = skeleton_body.Part;

pub const Error = rig_mod.Error;

/// A body, and what of the model is stiff in it.
pub const Fitted = struct {
    body: Body,
    /// Limbs without a part: they go with what they hang from. A body has at
    /// most `skeleton_body.max_parts` parts.
    stiff: u32 = 0,
};

/// What a caller may ask for.
pub const Options = struct {
    /// Kilograms of the whole body; 0 weighs it by its size.
    mass: f32 = 0,
};

/// Kilograms in a cubic metre of a body, and what of it a tail is (fur).
const density = 985.0;
const tail_density = 0.4;
/// A person's weight by their height: kilograms per cubic metre of it, a slim
/// one's and a big one's. Clothes and hair make a body look twice as heavy.
const slim = 10.0;
const big = 18.0;
/// A vertex is flesh of every part it follows by at least this share, so a
/// ring round a joint is of both sides of it.
const flesh_share = 0.3;
/// The least share of the part above that a part weighs.
const least_share = 1.0 / 15.0;
/// Shares of the body's size: the shortest stretch of a trunk, of a limb, of a
/// neck and of a chain (a tail, a wing) with a joint of its own.
const trunk_share = 0.08;
const limb_share = 0.05;
const neck_share = 0.07;
const chain_share = 0.07;
/// Where a model has more limbs than a body has parts: how much longer each
/// round makes the stretches, how often at most, and how often those of the
/// trunk, which bends whatever else there is.
const coarser = 1.25;
const most_rounds = 18;
const trunk_rounds = 3;
/// Room its arms and legs leave for what else hangs on a body (wings, a tail).
const kept_others = 6;
/// Limbs of one bone whose lengths are this near are alike: a skirt's strands.
const alike_share = 0.95;
/// Most joints in one line.
const most_trunk = 12;
const most_neck = 6;
const most_chain = 5;
/// The most a knee or an elbow folds from straight, degrees.
const most_fold = 145.0;
/// A rest pose bent more than this says which way a joint bends.
const bent_at_rest = 12.0;
/// Frames looked at in each clip.
const clip_frames = 24;
/// How far the clips fold a knee, degrees, before they say which way it folds,
/// and how much further than across that way.
const clip_fold = 20.0;
const clip_plain = 6.0;
/// Added round the angles a clip reaches, degrees.
const clip_margin = 5.0;
/// Most bones the clips are looked at with, each once a frame: a stranger's file
/// may have five hundred clips of sixty thousand bones.
const most_looks = 1 << 23;

/// A body for `model`. `import_root` is its import settings' matrix.
pub fn fit(allocator: Allocator, model: *const gltf.Model, import_root: Mat, options: Options) Error!Body {
    var rig = try rig_mod.of(allocator, model, import_root);
    defer rig.deinit();
    return (try fitRig(allocator, model, import_root, &rig, options)).body;
}

/// `fit` for a caller that has the skeleton read already.
pub fn fitRig(allocator: Allocator, model: *const gltf.Model, import_root: Mat, rig: *const Rig, options: Options) Error!Fitted {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    var fitter = Fitter{ .arena = arena_state.allocator(), .scratch = &scratch_state, .model = model, .rig = rig };
    try fitter.pickParts();
    try fitter.shareFlesh();
    for (fitter.picks.items) |*pick| try fitter.shape(pick);
    fitter.partTwins();
    for (fitter.picks.items) |*pick| fitter.bendJoint(pick);
    fitter.weigh(options.mass);
    var hinges: [skeleton_body.max_parts]bool = @splat(false);
    var body = fitter.write(&hinges);
    try widenByClips(arena_state.allocator(), model, import_root, rig, &hinges, &body);
    return .{ .body = body, .stiff = try stiffLimbs(allocator, model, rig, &body) };
}

/// How many of `rig`'s limbs have no part in `body`, of those long enough for
/// one: they go stiff with what they hang from.
pub fn stiffLimbs(allocator: Allocator, model: *const gltf.Model, rig: *const Rig, body: *const Body) error{OutOfMemory}!u32 {
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var fitter = Fitter{ .arena = arena_state.allocator(), .scratch = &scratch_state, .model = model, .rig = rig };
    const named = try fitter.namesOfTheirOwn();
    var stiff: u32 = 0;
    for (rig.limbs) |*limb| {
        if ((try fitter.partsOf(limb, 1)) == 0) continue;
        stiff += for (limb.bones) |bone| {
            if (named[bone] and body.find(model.nodes[bone].name) != null) break @as(u32, 0);
        } else 1;
    }
    return stiff;
}

/// One part as it is worked out.
const Pick = struct {
    bone: u32,
    role: Role,
    /// Which limb of the rig it is of, `trunk_line` for the trunk and the neck.
    line: usize,
    /// Its place in that line, and the bone the next part starts at (`no_node`
    /// at the end of a line).
    place: usize,
    next: u32 = rig_mod.no_node,
    /// The pick above it in the skeleton.
    above: ?usize = null,
    flesh: std.ArrayList([3]f32) = .empty,
    /// What `shape` finds: the row, less its joint.
    part: Part = .{},
    /// A foot flat on the ground: an ankle over a box, not one more joint.
    flat: bool = false,
};

const trunk_line = std.math.maxInt(usize);

const Fitter = struct {
    arena: Allocator,
    /// Cleared for each limb it is asked about.
    scratch: *std.heap.ArenaAllocator,
    model: *const gltf.Model,
    rig: *const Rig,
    picks: std.ArrayList(Pick) = .empty,
    /// By node: whether a body file can mean it. It names a bone, and a name
    /// means the first node that has it.
    named: []const bool = &.{},
    /// By limb: whether it is an arm or a leg of the body's own, and whether it
    /// was left out.
    own: []bool = &.{},
    out: []bool = &.{},

    // ─── Which bones ────────────────────────────────────────────────────────

    fn pickParts(self: *Fitter) !void {
        const rig = self.rig;
        self.named = try self.namesOfTheirOwn();
        self.own = try self.ownLimbs();
        self.out = try self.arena.alloc(bool, rig.limbs.len);
        @memset(self.out, false);
        try self.pickAll(.{});
        if (self.picks.items.len > skeleton_body.max_parts) try self.pickAll(try self.makeRoom());
        for (self.picks.items) |*pick| {
            var walk = rig.parents[pick.bone];
            while (walk != rig_mod.no_node) : (walk = rig.parents[walk]) {
                pick.above = for (self.picks.items, 0..) |other, index| {
                    if (other.bone == walk) break index;
                } else continue;
                break;
            }
        }
    }

    /// How many times longer than usual the stretches of each are.
    const Detail = struct { trunk: f32 = 1, own: f32 = 1, others: f32 = 1 };

    fn pickAll(self: *Fitter, detail: Detail) !void {
        self.picks.clearRetainingCapacity();
        try self.pickTrunk(detail.trunk);
        for (self.rig.limbs, 0..) |*limb, line| {
            if (self.out[line]) continue;
            _ = self.scratch.reset(.retain_capacity);
            const first = self.picks.items.len;
            for (try self.jointsOf(limb, if (self.own[line]) detail.own else detail.others)) |bone| {
                try self.add(bone, self.rig.roles[bone], line, self.picks.items.len - first);
            }
            self.join(first);
        }
    }

    /// There are more limbs than a body has parts. The trunk, the head, the
    /// arms and the legs have theirs first, in longer stretches until there is
    /// room for them. The others (wings, tails, spikes, the strands of a skirt)
    /// share what is left, in longer stretches too. Where one part each is too
    /// much, the longest that there is room for have one.
    fn makeRoom(self: *Fitter) !Detail {
        const most = skeleton_body.max_parts;
        var others: usize = 0;
        for (self.own) |own| others += @intFromBool(!own);
        const kept = @min(others, kept_others);
        var detail = Detail{};
        var trunk: usize = 0;
        var used: usize = 0;
        for (0..most_rounds + 1) |round| {
            if (round > 0) detail.own *= coarser;
            if (round > 0 and round <= trunk_rounds) detail.trunk *= coarser;
            self.picks.clearRetainingCapacity();
            try self.pickTrunk(detail.trunk);
            trunk = self.picks.items.len;
            used = try self.partsOfAll(true, detail.own);
            if (trunk + used + kept <= most) break;
        } else used = try self.keepLongest(true, detail.own, most - kept -| trunk);
        const room = most -| (trunk + used);
        for (0..most_rounds + 1) |round| {
            if (round > 0) detail.others *= coarser;
            if (try self.partsOfAll(false, detail.others) <= room) break;
        } else _ = try self.keepLongest(false, detail.others, room);
        return detail;
    }

    /// How many parts `limb` has with stretches `share` times as long.
    fn partsOf(self: *Fitter, limb: *const rig_mod.Limb, share: f32) !usize {
        _ = self.scratch.reset(.retain_capacity);
        return (try self.jointsOf(limb, share)).len;
    }

    /// The same of all its own limbs, or of all the others.
    fn partsOfAll(self: *Fitter, own: bool, share: f32) !usize {
        var count: usize = 0;
        for (self.rig.limbs, self.own) |*limb, mine| {
            if (mine == own) count += try self.partsOf(limb, share);
        }
        return count;
    }

    /// Limbs that go together: on one bone, each about as long as the next. One
    /// reaches `reach`, the shortest `least`.
    const Alike = struct { first: usize, count: usize, reach: f32, least: f32, parts: usize };

    /// Leave out what `room` parts are not enough for of its own limbs, or of
    /// the others, the longest last; how many parts are taken. Those that are
    /// alike stay together or go together: half of a skirt would hang and the
    /// other half stand.
    fn keepLongest(self: *Fitter, own: bool, share: f32, room: usize) !usize {
        const rig = self.rig;
        var lines: std.ArrayList(usize) = .empty;
        for (self.own, 0..) |mine, line| {
            if (mine == own) try lines.append(self.arena, line);
        }
        std.mem.sort(usize, lines.items, self, fromLonger);
        var groups: std.ArrayList(Alike) = .empty;
        for (lines.items, 0..) |line, index| {
            const reach = self.reachOf(line);
            const parts = try self.partsOf(&rig.limbs[line], share);
            if (groups.items.len > 0) {
                const last = &groups.items[groups.items.len - 1];
                if (rig.limbs[lines.items[last.first]].from == rig.limbs[line].from and reach >= alike_share * last.least) {
                    last.count += 1;
                    last.least = reach;
                    last.parts += parts;
                    continue;
                }
            }
            try groups.append(self.arena, .{ .first = index, .count = 1, .reach = reach, .least = reach, .parts = parts });
        }
        std.mem.sort(Alike, groups.items, {}, isLonger);
        var used: usize = 0;
        for (groups.items) |group| {
            if (used + group.parts <= room) used += group.parts else for (lines.items[group.first..][0..group.count]) |line| {
                self.out[line] = true;
            }
        }
        return used;
    }

    /// How far limb `line` reaches from the bone of it that hangs on the trunk,
    /// which may be above the first with a part of its own: one strand of a
    /// skirt in the very middle.
    fn reachOf(self: *const Fitter, line: usize) f32 {
        const limb = &self.rig.limbs[line];
        const parents = self.rig.parents;
        var bone = limb.bones[0];
        while (parents[bone] != limb.from and parents[bone] != rig_mod.no_node) bone = parents[bone];
        return self.rig.reach[bone];
    }

    /// The limbs of one bone together, the longest first.
    fn fromLonger(self: *const Fitter, first: usize, second: usize) bool {
        const from = [2]u32{ self.rig.limbs[first].from, self.rig.limbs[second].from };
        if (from[0] != from[1]) return from[0] < from[1];
        return self.reachOf(first) > self.reachOf(second);
    }

    fn isLonger(_: void, first: Alike, second: Alike) bool {
        return first.reach > second.reach;
    }

    /// The arms and legs a body is known by: those whose bones' names say so,
    /// or with none of a kind named those at least half as long as its longest.
    /// To the rig every short bone that leaves the trunk sideways is an arm.
    fn ownLimbs(self: *Fitter) ![]bool {
        const own = try self.arena.alloc(bool, self.rig.limbs.len);
        @memset(own, false);
        for ([_]rig_mod.LimbKind{ .arm, .leg }) |kind| {
            var named = false;
            var longest: f32 = 0;
            for (self.rig.limbs, 0..) |*limb, line| if (limb.kind == kind) {
                named = named or self.saysLimb(limb);
                longest = @max(longest, self.reachOf(line));
            };
            for (self.rig.limbs, own, 0..) |*limb, *mine, line| if (limb.kind == kind) {
                mine.* = if (named) self.saysLimb(limb) else self.reachOf(line) >= 0.5 * longest;
            };
        }
        return own;
    }

    /// Whether a bone of `limb` is called an arm's or a leg's.
    fn saysLimb(self: *const Fitter, limb: *const rig_mod.Limb) bool {
        for (limb.bones) |bone| {
            const kind = self.rig.names[bone].kind;
            if (kind.ofArm() or kind.ofLeg() or kind == .collar) return true;
        }
        return false;
    }

    /// By node, whether it is the first of its name.
    fn namesOfTheirOwn(self: *Fitter) ![]bool {
        const named = try self.arena.alloc(bool, self.model.nodes.len);
        var first: std.StringHashMapUnmanaged(void) = .empty;
        for (self.model.nodes, named) |node, *own| own.* = !(try first.getOrPut(self.arena, node.name)).found_existing;
        return named;
    }

    fn pickTrunk(self: *Fitter, share: f32) !void {
        const rig = self.rig;
        const first = self.picks.items.len;
        _ = self.scratch.reset(.retain_capacity);
        try self.add(rig.trunk[0], .pelvis, trunk_line, 0);
        // The hips alone hold what the next part starts from; the rest of the
        // trunk is cut in stretches from the chest down.
        const neck_start: ?u32 = if (rig.neck.len > 0) rig.neck[0] else null;
        for (try self.cut(rig.trunk[1..], neck_start, trunk_share * share, trunk_share, most_trunk)) |bone| {
            try self.add(bone, rig.roles[bone], trunk_line, self.picks.items.len - first);
        }
        if (rig.neck.len > 0) {
            const last = rig.neck[rig.neck.len - 1];
            const long = math.length3(rig.origin(last) - rig.origin(rig.neck[0]))[0] >= neck_share * share * rig.size;
            if (long) {
                for (try self.cut(rig.neck[0 .. rig.neck.len - 1], last, neck_share * share, neck_share, most_neck)) |bone| {
                    try self.add(bone, .neck, trunk_line, self.picks.items.len - first);
                }
                try self.add(last, rig.roles[last], trunk_line, self.picks.items.len - first);
            } else if (rig.reach[rig.neck[0]] >= limb_share * rig.size) {
                // A short neck and the head on it are one part, bent where
                // the neck starts.
                try self.add(rig.neck[0], .head, trunk_line, self.picks.items.len - first);
            }
        }
        self.join(first);
    }

    /// The bones of `limb` that get a part, with stretches `share` times as
    /// long: one at least, where it has one at all. Kept in `scratch`.
    fn jointsOf(self: *Fitter, limb: *const rig_mod.Limb, share: f32) ![]const u32 {
        const rig = self.rig;
        const memory = self.scratch.allocator();
        var start: usize = 0;
        while (start < limb.bones.len and rig.roles[limb.bones[start]] == .collar) start += 1;
        const bones = limb.bones[start..];
        if (bones.len == 0) return &.{};
        switch (limb.kind) {
            .arm, .leg => {
                var joints: std.ArrayList(u32) = .empty;
                for (bones, 0..) |bone, index| {
                    if (index > 0) {
                        // A bone split in two is one stretch: the same role,
                        // and straight on.
                        if (rig.roles[bone] == rig.roles[bones[index - 1]] and !self.turnsAt(bones, index)) continue;
                        const ends = for (bones[index + 1 ..], index + 1..) |after, place| {
                            if (rig.roles[after] != rig.roles[bone] or self.turnsAt(bones, place)) break rig.origin(after);
                        } else null;
                        const length = if (ends) |end| math.length3(end - rig.origin(bone))[0] else rig.reach[bone];
                        if (length < limb_share * share * rig.size) continue;
                    }
                    try joints.append(memory, bone);
                }
                return joints.items;
            },
            .tail, .wing, .chain => return self.cut(bones, null, chain_share * share, chain_share, if (limb.kind == .chain) most_chain + 3 else most_chain),
        }
    }

    fn turnsAt(self: *const Fitter, bones: []const u32, index: usize) bool {
        if (index == 0 or index + 1 >= bones.len) return false;
        const before = self.rig.origin(bones[index]) - self.rig.origin(bones[index - 1]);
        const after = self.rig.origin(bones[index + 1]) - self.rig.origin(bones[index]);
        return limb_ik.angleBetween(before, after) > math.toRadians(bent_at_rest);
    }

    fn add(self: *Fitter, bone: u32, role: Role, line: usize, place: usize) !void {
        // A name the file can't hold, or that means another bone: this one goes
        // with the one above it.
        const name = self.model.nodes[bone].name;
        if (name.len == 0 or name.len >= skeleton_body.bone_capacity or !self.named[bone]) return;
        try self.picks.append(self.arena, .{ .bone = bone, .role = role, .line = line, .place = place });
    }

    /// Say where each part of a line ends: where the next one starts.
    fn join(self: *Fitter, first: usize) void {
        const line = self.picks.items[first..];
        for (line, 0..) |*pick, index| {
            if (index + 1 < line.len) pick.next = line[index + 1].bone;
        }
    }

    /// The bones of `line` a joint is worth having at: from the far end (where
    /// the line goes on at `end`, or its flesh stops) back, each stretch at
    /// least `share` of the body, at most `most` of them. A line shorter than
    /// that is one stretch, down to `least_line` of the body. Kept in `scratch`.
    fn cut(self: *Fitter, line: []const u32, end: ?u32, share: f32, least_line: f32, most: usize) ![]const u32 {
        if (line.len == 0) return &.{};
        const rig = self.rig;
        var total: f32 = 0;
        const memory = self.scratch.allocator();
        const lengths = try memory.alloc(f32, line.len);
        for (lengths, line, 0..) |*length, bone, index| {
            const after: ?u32 = if (index + 1 < line.len) line[index + 1] else end;
            length.* = if (after) |next| math.length3(rig.origin(next) - rig.origin(bone))[0] else rig.reach[bone];
            total += length.*;
        }
        var least = @max(share * rig.size, 0.999 * total / @as(f32, @floatFromInt(most)));
        if (share > least_line and total >= least_line * rig.size) least = @min(least, 0.999 * total);
        var out: std.ArrayList(u32) = .empty;
        var run: f32 = 0;
        var index = line.len;
        while (index > 0) {
            index -= 1;
            run += lengths[index];
            if (run < least) continue;
            try out.insert(memory, 0, line[index]);
            run = 0;
        }
        return out.items;
    }

    // ─── What each part moves ───────────────────────────────────────────────

    fn shareFlesh(self: *Fitter) !void {
        const count = self.model.nodes.len;
        const owner = try self.arena.alloc(u32, count);
        for (owner, 0..) |*part, index| {
            part.* = rig_mod.no_node;
            var walk: u32 = @intCast(index);
            var steps: u32 = 0;
            search: while (walk != rig_mod.no_node and steps <= gltf.max_node_depth) : (steps += 1) {
                for (self.picks.items, 0..) |pick, pick_index| {
                    if (pick.bone != walk) continue;
                    part.* = @intCast(pick_index);
                    break :search;
                }
                walk = self.rig.parents[walk];
            }
        }
        for (self.rig.points) |point| {
            var parts: [4]u32 = @splat(rig_mod.no_node);
            for (point.bones, point.shares, &parts) |bone, share, *part| {
                if (share > 0) part.* = owner[bone];
            }
            for (parts, 0..) |part, lane| {
                if (part == rig_mod.no_node or std.mem.indexOfScalar(u32, parts[0..lane], part) != null) continue;
                var share: f32 = 0;
                for (parts, point.shares) |other, of_other| share += if (other == part) of_other else 0;
                if (share < flesh_share and part != owner[point.bone]) continue;
                try self.picks.items[part].flesh.append(self.arena, point.at);
            }
        }
    }

    // ─── Shapes ─────────────────────────────────────────────────────────────

    /// How far the flesh spreads along `axis` from `origin`, the farthest few
    /// left out; null with too little of it to say.
    fn spread(self: *Fitter, pick: *const Pick, origin: Vec, axis: Vec) !?[2]f32 {
        const points = pick.flesh.items;
        if (points.len < 4) return null;
        const along = try self.arena.alloc(f32, points.len);
        defer self.arena.free(along);
        for (along, points) |*value, point| value.* = math.dot3(math.vec3(point[0], point[1], point[2]) - origin, axis)[0];
        std.mem.sort(f32, along, {}, std.sort.asc(f32));
        const skip = points.len / 50;
        return .{ along[skip], along[points.len - 1 - skip] };
    }

    /// The middle of the flesh, or null with none.
    fn centre(pick: *const Pick) ?Vec {
        if (pick.flesh.items.len == 0) return null;
        var sum = [3]f64{ 0, 0, 0 };
        for (pick.flesh.items) |point| {
            for (0..3) |axis| sum[axis] += point[axis];
        }
        const count: f64 = @floatFromInt(pick.flesh.items.len);
        return math.vec3(@floatCast(sum[0] / count), @floatCast(sum[1] / count), @floatCast(sum[2] / count));
    }

    fn shape(self: *Fitter, pick: *Pick) !void {
        switch (pick.role) {
            .pelvis, .spine, .chest => try self.shapeTrunk(pick),
            .head => try self.shapeHead(pick),
            .foot => if (!try self.shapeFlatFoot(pick)) try self.shapePill(pick),
            .hand => try self.shapeHand(pick),
            else => try self.shapePill(pick),
        }
    }

    /// From the joint to where the part ends, and the way there.
    const Stretch = struct { start: Vec, along: Vec, length: f32 };

    fn stretchOf(self: *const Fitter, pick: *const Pick) Stretch {
        const start = self.rig.origin(pick.bone);
        const end = if (pick.next != rig_mod.no_node)
            self.rig.origin(pick.next)
        else if (centre(pick)) |middle|
            start + (middle - start) * math.splat3(2)
        else
            start;
        const length = math.length3(end - start)[0];
        if (length > 1e-4 * self.rig.size) return .{ .start = start, .along = (end - start) / math.splat3(length), .length = length };
        // Nothing of its own says which way: on from the part above.
        const above = if (pick.above) |index| self.rig.origin(self.picks.items[index].bone) else start - math.vec3_up;
        const on = start - above;
        return .{ .start = start, .along = if (math.length3(on)[0] > 1e-6) limb_ik.normalized(on) else math.vec3_up, .length = 0.05 * self.rig.size };
    }

    /// A pill round the flesh, along the part.
    fn shapePill(self: *Fitter, pick: *Pick) !void {
        const stretch = self.stretchOf(pick);
        const wide = body_plan.squareTo(self.rig.left, stretch.along);
        try self.pillAlong(pick, stretch, wide, math.cross3(stretch.along, wide));
    }

    fn pillAlong(self: *Fitter, pick: *Pick, stretch: Stretch, wide: Vec, deep: Vec) !void {
        const least = 0.008 * self.rig.size;
        var from = [2]f32{ 0, stretch.length };
        var radius = @min(0.2 * stretch.length, 0.08 * self.rig.size);
        var off = math.vec3_zero;
        if (try self.spread(pick, stretch.start, stretch.along)) |along| {
            const across = (try self.spread(pick, stretch.start, wide)).?;
            const through = (try self.spread(pick, stretch.start, deep)).?;
            radius = 0.25 * (across[1] - across[0] + through[1] - through[0]);
            // The flesh is not always round its bone.
            off = wide * math.splat3(0.5 * (across[0] + across[1])) + deep * math.splat3(0.5 * (through[0] + through[1]));
            // From the joint, or where the flesh starts before it, to the next
            // joint or the end of the flesh.
            from = .{ std.math.clamp(along[0], -radius, 0.25 * stretch.length), along[1] };
            if (pick.next != rig_mod.no_node) from[1] = std.math.clamp(along[1], stretch.length, stretch.length + radius);
        }
        const length = @max(from[1] - from[0], 2 * least);
        radius = std.math.clamp(radius, @max(least, 0.06 * length), 0.5 * length);
        const slack = math.length3(off)[0];
        if (slack > radius) off = off * math.splat3(radius / slack);
        // A round end reaches half its thickness past a joint, so two parts
        // meet in one another; where the body ends, it ends.
        const begins = from[0] + radius * (if (pick.above == null) @as(f32, 1) else 0.5);
        const ends = from[1] - radius * (if (pick.next == rig_mod.no_node) @as(f32, 1) else 0.5);
        const start = stretch.start + off;
        pick.part.radius = self.tidy(radius);
        if (ends - begins < 0.15 * radius) {
            pick.part.shape = .sphere;
            pick.part.from = self.tidyVec(start + stretch.along * math.splat3(0.5 * (from[0] + from[1])));
            return;
        }
        pick.part.shape = .capsule;
        pick.part.from = self.tidyVec(start + stretch.along * math.splat3(begins));
        pick.part.to = self.tidyVec(start + stretch.along * math.splat3(ends));
    }

    /// How much room a box round the flesh takes with its length along `along`.
    fn roomAlong(self: *Fitter, pick: *const Pick, along: Vec) !f32 {
        const wide = body_plan.squareTo(self.rig.left, along);
        var room: f32 = 1;
        for ([3]Vec{ along, wide, math.cross3(along, wide) }) |axis| {
            const reach = (try self.spread(pick, self.rig.origin(pick.bone), axis)) orelse return 0;
            room *= reach[1] - reach[0];
        }
        return room;
    }

    /// A stretch of the trunk: a box for a person's, wide and flat, so the
    /// body lies on its back; a pill for an animal's, round and long.
    fn shapeTrunk(self: *Fitter, pick: *Pick) !void {
        var stretch = self.stretchOf(pick);
        if (pick.next == rig_mod.no_node and pick.role == .pelvis) stretch.along = self.rig.front;
        // A bone often leans where the flesh round it does not (an animal's
        // rump): the box is level, or upright, unless leaning it holds the
        // flesh in clearly less room.
        const level = if (@abs(stretch.along[1]) > 0.7) math.vec3_up else self.rig.front;
        const lean = math.dot3(stretch.along, level)[0];
        if (@abs(lean) > 0.7) {
            const straight = level * math.splat3(std.math.sign(lean));
            if (try self.roomAlong(pick, straight) < 1.1 * try self.roomAlong(pick, stretch.along)) {
                stretch.length *= @abs(lean);
                stretch.along = straight;
            }
        }
        const wide = body_plan.squareTo(self.rig.left, stretch.along);
        const deep = math.cross3(stretch.along, wide);
        var along = (try self.spread(pick, stretch.start, stretch.along)) orelse return self.shapePill(pick);
        const across = (try self.spread(pick, stretch.start, wide)).?;
        const through = (try self.spread(pick, stretch.start, deep)).?;
        // However little flesh is its own, no hole is left in the trunk.
        if (pick.above != null) along[0] = @min(along[0], 0);
        if (pick.next != rig_mod.no_node) along[1] = @max(along[1], stretch.length);
        const width = across[1] - across[0];
        const depth = through[1] - through[0];
        const round = @max(width, depth) < 1.35 * @min(width, depth);
        if (round and along[1] - along[0] > 1.1 * @max(width, depth)) return self.pillAlong(pick, stretch, wide, deep);
        const middle = stretch.start + wide * math.splat3(0.5 * (across[0] + across[1])) + deep * math.splat3(0.5 * (through[0] + through[1]));
        self.box(pick, middle + stretch.along * math.splat3(along[0]), middle + stretch.along * math.splat3(along[1]), width, depth);
    }

    fn box(self: *Fitter, pick: *Pick, from: Vec, to: Vec, width: f32, depth: f32) void {
        const least = 0.02 * self.rig.size;
        var end = to;
        const length = math.length3(to - from)[0];
        if (length < least) end = from + (if (length > 1e-6) (to - from) / math.splat3(length) else math.vec3_up) * math.splat3(least);
        pick.part.shape = .box;
        pick.part.from = self.tidyVec(from);
        pick.part.to = self.tidyVec(end);
        pick.part.width = self.tidy(@max(width, least));
        pick.part.depth = self.tidy(@max(depth, least));
    }

    /// A ball for a round head, a pill for a long one.
    fn shapeHead(self: *Fitter, pick: *Pick) !void {
        const start = self.rig.origin(pick.bone);
        const axes = [3]Vec{ math.vec3_up, self.rig.front, self.rig.left };
        var low: [3]f32 = undefined;
        var size: [3]f32 = undefined;
        for (axes, 0..) |axis, lane| {
            const reach = (try self.spread(pick, start, axis)) orelse return self.shapePill(pick);
            low[lane] = reach[0];
            size[lane] = reach[1] - reach[0];
        }
        var middle = start;
        for (axes, 0..) |axis, lane| middle += axis * math.splat3(low[lane] + 0.5 * size[lane]);
        var longest: usize = 0;
        for (size, 0..) |length, lane| {
            if (length > size[longest]) longest = lane;
        }
        const others = 0.5 * (size[0] + size[1] + size[2] - size[longest]);
        const radius = @max(0.5 * @min(others, size[longest]), 0.008 * self.rig.size);
        pick.part.radius = self.tidy(radius);
        const half = 0.5 * size[longest] - radius;
        if (half < 0.2 * radius) {
            pick.part.shape = .sphere;
            pick.part.from = self.tidyVec(middle);
            return;
        }
        pick.part.shape = .capsule;
        pick.part.from = self.tidyVec(middle - axes[longest] * math.splat3(half));
        pick.part.to = self.tidyVec(middle + axes[longest] * math.splat3(half));
    }

    /// A foot that lies on the ground, longer than it is high: a box from heel
    /// to toe. False for any other.
    fn shapeFlatFoot(self: *Fitter, pick: *Pick) !bool {
        const start = self.rig.origin(pick.bone);
        const high = (try self.spread(pick, start, math.vec3_up)) orelse return false;
        const long = (try self.spread(pick, start, self.rig.front)).?;
        const wide = (try self.spread(pick, start, self.rig.left)).?;
        if (long[1] - long[0] < 1.2 * (high[1] - high[0])) return false;
        // It lies under its joint, not on from it.
        if (0.5 * (high[0] + high[1]) > 0) return false;
        pick.flat = true;
        const middle = start + math.vec3_up * math.splat3(0.5 * (high[0] + high[1])) + self.rig.left * math.splat3(0.5 * (wide[0] + wide[1]));
        self.box(pick, middle + self.rig.front * math.splat3(long[0]), middle + self.rig.front * math.splat3(long[1]), wide[1] - wide[0], high[1] - high[0]);
        return true;
    }

    /// A hand: the tightest box round it, turned about the arm, which it goes
    /// on from. It bends across its wider side.
    fn shapeHand(self: *Fitter, pick: *Pick) !void {
        var stretch = self.stretchOf(pick);
        if (pick.above) |above| {
            // A thumb out to the side doesn't turn the hand.
            const arm = limb_ik.normalized(stretch.start - self.rig.origin(self.picks.items[above].bone));
            if (limb_ik.angleBetween(arm, stretch.along) < math.toRadians(30.0)) stretch.along = arm;
        }
        const along = (try self.spread(pick, stretch.start, stretch.along)) orelse return self.shapePill(pick);
        const first = body_plan.squareTo(self.rig.front, stretch.along);
        var wide = first;
        var least = std.math.inf(f32);
        for (0..8) |step| {
            const turn = math.quatFromNormAxisAngle(stretch.along, 0.5 * std.math.pi * @as(f32, @floatFromInt(step)) / 8);
            const axis = math.rotate(turn, first);
            const one = (try self.spread(pick, stretch.start, axis)).?;
            const two = (try self.spread(pick, stretch.start, math.cross3(stretch.along, axis))).?;
            const area = (one[1] - one[0]) * (two[1] - two[0]);
            if (area > 0.97 * least) continue;
            least = area;
            wide = if (one[1] - one[0] >= two[1] - two[0]) axis else math.cross3(stretch.along, axis);
        }
        const deep = math.cross3(stretch.along, wide);
        const across = (try self.spread(pick, stretch.start, wide)).?;
        const through = (try self.spread(pick, stretch.start, deep)).?;
        const middle = stretch.start + wide * math.splat3(0.5 * (across[0] + across[1])) + deep * math.splat3(0.5 * (through[0] + through[1]));
        self.box(pick, middle + stretch.along * math.splat3(@min(along[0], 0)), middle + stretch.along * math.splat3(along[1]), across[1] - across[0], through[1] - through[0]);
        pick.part.axis = tidyAxis(wide);
    }

    /// Two limbs side by side (a person's thighs) keep to their own side: each
    /// at most half of what is between them.
    fn partTwins(self: *Fitter) void {
        const picks = self.picks.items;
        for (picks, 0..) |*pick, index| {
            if (pick.line == trunk_line or pick.part.shape == .box) continue;
            for (picks[index + 1 ..]) |*other| {
                if (other.line == trunk_line or other.line == pick.line or other.role != pick.role or other.part.shape == .box) continue;
                const between = betweenSegments(pick.part.from, endOf(&pick.part), other.part.from, endOf(&other.part));
                if (between >= pick.part.radius + other.part.radius) continue;
                const most = self.tidy(@max(0.49 * between, 0.008 * self.rig.size));
                pick.part.radius = @min(pick.part.radius, most);
                other.part.radius = @min(other.part.radius, most);
            }
        }
    }

    fn endOf(part: *const Part) Vec {
        return if (part.shape == .sphere) part.from else part.to;
    }

    // ─── Joints ─────────────────────────────────────────────────────────────

    const Limits = struct { axis: Vec, bend: [2]f32, side: [2]f32, twist: [2]f32 };

    fn bendJoint(self: *const Fitter, pick: *Pick) void {
        const above = pick.above orelse {
            pick.part.axis = tidyAxis(self.rig.left);
            return;
        };
        const limits = self.limitsOf(pick, &self.picks.items[above]);
        pick.part.axis = tidyAxis(limits.axis);
        pick.part.bend = degreesOf(limits.bend);
        pick.part.side = degreesOf(limits.side);
        pick.part.twist = degreesOf(limits.twist);
    }

    fn limitsOf(self: *const Fitter, pick: *const Pick, above: *const Pick) Limits {
        const rig = self.rig;
        const along = self.stretchOf(pick).along;
        const left = rig.left;
        const forward = math.cross3(along, rig.front);
        switch (pick.role) {
            .spine, .chest => return .{ .axis = left, .bend = .{ -15, 30 }, .side = .{ -15, 15 }, .twist = .{ -15, 15 } },
            .neck => return .{ .axis = left, .bend = .{ -25, 30 }, .side = .{ -25, 25 }, .twist = .{ -20, 20 } },
            .head => return .{ .axis = left, .bend = .{ -35, 45 }, .side = .{ -35, 35 }, .twist = .{ -45, 45 } },
            .upper_arm => {
                // Down to the side and up past the head from wherever it rests.
                const lowered = 90 - math.toDegrees(limb_ik.angleBetween(along, math.vec3_down));
                const down = 100 - lowered;
                const up = 90 + lowered;
                // `side` turns it toward the axis: down when the axis points down.
                const axis = unitOr(forward, left);
                const side: [2]f32 = if (axis[1] < 0) .{ -up, down } else .{ -down, up };
                return .{ .axis = axis, .bend = .{ -45, 110 }, .side = side, .twist = .{ -45, 45 } };
            },
            .hand => return .{ .axis = pick.part.axis, .bend = .{ -60, 60 }, .side = .{ -20, 20 }, .twist = .{ -10, 10 } },
            .thigh => {
                const axis = unitOr(forward, left);
                if (rig.count(.leg) == 2 and rig.count(.arm) + rig.count(.wing) + rig.count(.leg) >= 2 and @abs(along[1]) > 0.7) {
                    return .{ .axis = axis, .bend = .{ -25, 100 }, .side = .{ -35, 35 }, .twist = .{ -25, 25 } };
                }
                return .{ .axis = axis, .bend = .{ -45, 45 }, .side = .{ -25, 25 }, .twist = .{ -15, 15 } };
            },
            .forearm => return self.hinge(pick, above, along, forward, 20),
            .shin => return self.hinge(pick, above, along, if (self.frontLeg(pick)) forward else -forward, 5),
            .foot => {
                if (pick.flat) return .{ .axis = left, .bend = .{ -30, 35 }, .side = .{ -15, 15 }, .twist = .{ -10, 10 } };
                return self.hinge(pick, above, along, forward, 5);
            },
            .tail => return .{ .axis = left, .bend = .{ -40, 40 }, .side = .{ -40, 40 }, .twist = .{ -15, 15 } },
            .wing => return .{ .axis = rig.front, .bend = .{ -60, 60 }, .side = .{ -50, 50 }, .twist = .{ -20, 20 } },
            else => return .{ .axis = left, .bend = .{ -35, 35 }, .side = .{ -35, 35 }, .twist = .{ -15, 15 } },
        }
    }

    /// Whether the leg hangs from the trunk ahead of the hips: its elbow folds
    /// forward where a knee folds back.
    fn frontLeg(self: *const Fitter, pick: *const Pick) bool {
        return pick.line != trunk_line and self.rig.limbs[pick.line].from != self.rig.pelvis and self.rig.count(.leg) >= 4;
    }

    /// A joint that folds one way: the way it is bent at rest, else about
    /// `expected`. It goes from straight to folded, however bent it rests.
    fn hinge(self: *const Fitter, pick: *const Pick, above: *const Pick, along: Vec, expected: Vec, twist: f32) Limits {
        const before = limb_ik.normalized(self.rig.origin(pick.bone) - self.rig.origin(above.bone));
        const rest = math.toDegrees(limb_ik.angleBetween(before, along));
        const fold = math.cross3(before, along);
        const guess = unitOr(expected, self.rig.left);
        if (rest > bent_at_rest) {
            const axis = limb_ik.normalized(fold);
            // Bent a little the wrong way is a knee drawn straight.
            if (rest > 2 * bent_at_rest or math.dot3(axis, guess)[0] > -0.3) {
                return .{ .axis = axis, .bend = .{ -rest, @max(most_fold - rest, 20) }, .side = .{ 0, 0 }, .twist = .{ -twist, twist } };
            }
        }
        return .{ .axis = guess, .bend = .{ 0, most_fold - 5 }, .side = .{ 0, 0 }, .twist = .{ -twist, twist } };
    }

    // ─── Weights ────────────────────────────────────────────────────────────

    fn weigh(self: *Fitter, wanted: f32) void {
        const unit = metresPerUnit(self.rig.size);
        for (self.picks.items) |*pick| {
            const furry = self.rig.names[pick.bone].kind == .tail;
            pick.part.mass = volumeOf(&pick.part) * unit * unit * unit * density * (if (furry) @as(f32, tail_density) else 1);
        }
        // Down each line, so a raised part raises what hangs from it.
        for (self.picks.items) |*pick| {
            const above = pick.above orelse continue;
            pick.part.mass = @max(pick.part.mass, self.picks.items[above].part.mass * least_share);
        }
        var total: f32 = 0;
        for (self.picks.items) |pick| total += pick.part.mass;
        var whole = if (wanted > 0) wanted else total;
        if (!(wanted > 0) and self.rig.count(.arm) == 2 and self.rig.count(.leg) == 2 and self.rig.limbs.len == 4) {
            const height = self.rig.height() * unit;
            const cube = height * height * height;
            whole = std.math.clamp(whole, slim * cube, big * cube);
        }
        const scale = if (total > 0) whole / total else 1;
        for (self.picks.items) |*pick| {
            pick.part.mass = std.math.clamp(roundTo(pick.part.mass * scale, 2), skeleton_body.min_mass, skeleton_body.max_mass);
        }
    }

    // ─── The file ───────────────────────────────────────────────────────────

    /// The rows, and which of them fold one way.
    fn write(self: *const Fitter, hinges: *[skeleton_body.max_parts]bool) Body {
        var body: Body = .{};
        for (self.picks.items) |pick| {
            var part = pick.part;
            if (!part.setBone(self.model.nodes[pick.bone].name)) continue;
            hinges[body.part_count] = pick.above != null and !pick.flat and switch (pick.role) {
                .forearm, .shin, .foot => true,
                else => false,
            };
            body.parts[body.part_count] = part;
            body.part_count += 1;
        }
        return body;
    }

    /// Lengths to a thousandth of the body's size: numbers a person can read.
    fn tidy(self: *const Fitter, value: f32) f32 {
        const places = 3 - steady.magnitude(@max(@as(f64, self.rig.size), 1e-6));
        const step = std.math.pow(f64, 10, @floatFromInt(places));
        return @floatCast(@round(@as(f64, value) * step) / step);
    }

    fn tidyVec(self: *const Fitter, value: Vec) Vec {
        return math.vec3(self.tidy(value[0]), self.tidy(value[1]), self.tidy(value[2]));
    }
};

fn tidyAxis(value: Vec) Vec {
    const unit = limb_ik.normalized(value);
    return math.vec3(roundPlaces(unit[0], 3), roundPlaces(unit[1], 3), roundPlaces(unit[2], 3));
}

/// Metres in one unit of a model this big, when it says nothing itself: a body
/// thirty units long is drawn in centimetres, not a whale.
pub fn metresPerUnit(size: f32) f32 {
    if (size > 3000) return 0.001;
    if (size > 30) return 0.01;
    return 1;
}

fn degreesOf(limits: [2]f32) Vec {
    return .{ @round(limits[0]) + 0, @round(limits[1]) + 0, 0, 0 };
}

/// `value` to `digits` digits after its first.
fn roundTo(value: f32, digits: i32) f32 {
    if (!(value > 0)) return 0;
    const step = std.math.pow(f64, 10, @floatFromInt(digits - steady.magnitude(value)));
    return @floatCast(@round(@as(f64, value) * step) / step);
}

fn roundPlaces(value: f32, places: f64) f32 {
    const step = std.math.pow(f64, 10, places);
    return @floatCast(@round(@as(f64, value) * step) / step + 0);
}

fn unitOr(value: Vec, otherwise: Vec) Vec {
    return if (math.length3(value)[0] > 0.05) limb_ik.normalized(value) else otherwise;
}

fn volumeOf(part: *const Part) f32 {
    const round = std.math.pi * part.radius * part.radius;
    const length = math.length3(part.to - part.from)[0];
    return switch (part.shape) {
        .capsule => round * (length + part.radius * 4.0 / 3.0),
        .sphere => round * part.radius * 4.0 / 3.0,
        // A trunk, a hand and a foot are round in their box.
        .box => 0.25 * std.math.pi * length * part.width * part.depth,
    };
}

/// The least distance between two straight lines from end to end.
fn betweenSegments(first: Vec, first_end: Vec, second: Vec, second_end: Vec) f32 {
    var least = std.math.inf(f32);
    for (0..9) |step| {
        const share = math.splat3(@as(f32, @floatFromInt(step)) / 8);
        least = @min(least, toSegment(first + (first_end - first) * share, second, second_end));
        least = @min(least, toSegment(second + (second_end - second) * share, first, first_end));
    }
    return least;
}

fn toSegment(point: Vec, start: Vec, end: Vec) f32 {
    const along = end - start;
    const squared = math.dot3(along, along)[0];
    const share = if (squared > 1e-12) std.math.clamp(math.dot3(point - start, along)[0] / squared, 0, 1) else 0;
    return math.length3(point - start - along * math.splat3(share))[0];
}

// ─── The model's own clips ──────────────────────────────────────────────────

/// What the clips do to one joint, degrees.
const Moved = struct {
    /// Least and most of bend, side and twist.
    reached: [3][2]f32 = @splat(.{ 0, 0 }),
    /// The bends and sides folded together: how much of each, and of both.
    bends: f32 = 0,
    sides: f32 = 0,
    both: f32 = 0,
    /// The one farthest from rest.
    farthest: [2]f32 = .{ 0, 0 },

    fn add(self: *Moved, bent: body_plan.Bent) void {
        const degrees = [3]f32{ math.toDegrees(bent.bend), math.toDegrees(bent.side), math.toDegrees(bent.twist) };
        for (degrees, &self.reached) |angle, *range| {
            if (!std.math.isFinite(angle)) return;
            range[0] = @min(range[0], angle);
            range[1] = @max(range[1], angle);
        }
        self.bends += degrees[0] * degrees[0];
        self.sides += degrees[1] * degrees[1];
        self.both += degrees[0] * degrees[1];
        if (std.math.hypot(degrees[0], degrees[1]) > std.math.hypot(self.farthest[0], self.farthest[1])) self.farthest = degrees[0..2].*;
    }

    /// The one way the clips fold this joint, as shares of its two axes, when
    /// they fold it far and always the same way.
    fn fold(self: *const Moved) ?[2]f32 {
        if (std.math.hypot(self.farthest[0], self.farthest[1]) < clip_fold) return null;
        const angle = 0.5 * std.math.atan2(2 * self.both, self.bends - self.sides);
        const middle = 0.5 * (self.bends + self.sides);
        const off = std.math.hypot(0.5 * (self.bends - self.sides), self.both);
        if (middle + off < clip_plain * clip_plain * (middle - off)) return null;
        const sine, const cosine = zm.sincos(@as(f32, angle));
        const way = [2]f32{ cosine, sine };
        const forward = way[0] * self.farthest[0] + way[1] * self.farthest[1] >= 0;
        return if (forward) way else .{ -way[0], -way[1] };
    }
};

/// Let every joint take every pose the model's clips put it in, never more
/// than 100° sideways or along. A knee that stands straight at rest folds the
/// way the clips fold it.
fn widenByClips(arena: Allocator, model: *const gltf.Model, import_root: Mat, rig: *const Rig, hinges: []const bool, body: *Body) Error!void {
    if (model.animations.len == 0) return;
    const rest_pose = try pose_mod.Pose.initRest(arena, model);
    var pose = try rest_pose.clone(arena);
    for (0..2) |pass| {
        const plan = try body_plan.put(arena, model, rig.rest, body, null);
        var moved: [skeleton_body.max_parts]Moved = @splat(.{});
        var looks: usize = 0;
        for (model.animations) |*clip| {
            // A pose somebody made is no proof of how far the joint goes.
            if (clip.source != .model) continue;
            looks += clip_frames * model.nodes.len;
            if (looks > most_looks) break;
            for (0..clip_frames) |frame| {
                const time = clip.duration * @as(f32, @floatFromInt(frame)) / (clip_frames - 1);
                pose.copyFrom(&rest_pose);
                pose.sample(clip, time);
                const world = try limb_ik.worldOf(arena, model, &pose);
                for (world) |*matrix| matrix.* = math.mul(matrix.*, import_root);
                const places = plan.inPose(rig.rest, world);
                for (plan.list(), 0..) |*part, index| {
                    if (part.above != body_plan.no_part) moved[index].add(plan.bentIn(&places, index));
                }
                arena.free(world);
            }
        }
        for (plan.list(), 0..) |*part, index| {
            if (part.above == body_plan.no_part) continue;
            const row = &body.parts[part.row];
            if (pass == 0) {
                // Only one that says nothing at rest: a leg already bent does.
                if (!hinges[part.row] or row.bend[0] < 0) continue;
                const way = moved[index].fold() orelse continue;
                row.axis = tidyAxis(part.joint.across * math.splat3(way[0]) + part.joint.square * math.splat3(way[1]));
                continue;
            }
            widen(&row.bend, moved[index].reached[0], 175);
            widen(&row.side, moved[index].reached[1], 100);
            widen(&row.twist, moved[index].reached[2], 100);
        }
    }
}

/// `limits` opened to `reached` and a little more, never past `most`.
fn widen(limits: *Vec, reached: [2]f32, most: f32) void {
    if (reached[0] < limits[0] - 0.5) limits[0] = @round(@max(reached[0] - clip_margin, @min(limits[0], -most)));
    if (reached[1] > limits[1] + 0.5) limits[1] = @round(@min(reached[1] + clip_margin, @max(limits[1], most)));
}

test {
    _ = @import("body_fit_tests.zig");
}
