//! **The same bone on two characters** (docs/RENDERING.md → "Clips from
//! another model"): which bone of one skeleton does what a bone of the other
//! does, whatever both are called and however many bones either has there.
//!
//! In this order, the first that knows a bone has it:
//!
//! 1. **The file** beside the model, where a person or an agent corrected it.
//! 2. **The same name**, when the two skeletons share most of theirs: they are
//!    one rig, or came from one tool.
//! 3. **The place in the body** (`rig.zig`): the hips, the back, the neck and
//!    the head; each arm, leg, tail and wing with the one on the same side at
//!    the same place along the body, and in it the upper stretch with the
//!    upper, the lower with the lower. Where one has more bones than the other
//!    each takes the turn of the place it stands at along the other's.
//! 4. **What its name says** of a finger or a toe, under a hand or a foot that
//!    has its like.
//!
//! A bone with no like stays as the bone above it has it.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("limb_ik.zig");
const rig_mod = @import("rig.zig");

const Allocator = std.mem.Allocator;
const Quat = math.Quat;
const Vec = math.Vec;
const Rig = rig_mod.Rig;
const Role = rig_mod.Role;
const no_node = rig_mod.no_node;

/// What a correction file says of a bone.
pub const Named = struct {
    /// The bone of this model.
    bone: []const u8,
    /// The other's, or empty: it has none there and stays with the bone above.
    from: []const u8,
};

/// Who paired a bone.
pub const Why = enum { file, name, place };

/// One bone and what moves it.
pub const Pair = struct {
    /// This model's.
    bone: u32,
    /// The other's; where this one stands between two of them, the turn is
    /// `share` of the way from `from`'s to `to`'s.
    from: u32,
    to: u32,
    share: f32 = 0,
    why: Why = .place,
    /// Points where the other's does, whatever way its own points at rest:
    /// arms held out on one and hanging on the other come to the same.
    points: bool = false,
};

/// Two limbs that do the same.
pub const LimbPair = struct { mine: *const rig_mod.Limb, theirs: *const rig_mod.Limb };

pub const Pairs = struct {
    list: []const Pair = &.{},
    limbs: []const LimbPair = &.{},

    /// What moves `bone`, or null.
    pub fn of(self: *const Pairs, bone: u32) ?*const Pair {
        for (self.list) |*pair| if (pair.bone == bone) return pair;
        return null;
    }
};

/// A share of a skeleton's bones named alike that makes it the same skeleton.
const same_names = 0.6;

/// Pair the bones of `mine` with those of `theirs`. The lists are `arena`'s.
/// A name in `corrections` neither model has is left out: the check names it.
pub fn of(arena: Allocator, mine: *const gltf.Model, my_rig: *const Rig, theirs: *const gltf.Model, their_rig: *const Rig, corrections: []const Named) error{OutOfMemory}!Pairs {
    var maker = Maker{
        .arena = arena,
        .mine = mine,
        .theirs = theirs,
        .my_rig = my_rig,
        .their_rig = their_rig,
        .slots = try arena.alloc(Slot, mine.nodes.len),
    };
    @memset(maker.slots, .open);
    for (corrections) |*correction| {
        const bone = limb_ik.nodeNamed(mine, correction.bone) orelse continue;
        if (correction.from.len == 0) {
            maker.slots[bone] = .left_out;
            continue;
        }
        const from = limb_ik.nodeNamed(theirs, correction.from) orelse continue;
        maker.slots[bone] = .{ .pair = .{ .bone = bone, .from = from, .to = from, .why = .file } };
    }
    if (maker.oneSkeleton()) try maker.pairNames();
    maker.pairOne(my_rig.pelvis, their_rig.pelvis);
    try maker.pairTrunks();
    try maker.pairLimbs();
    try maker.pairRiders();
    return maker.finish();
}

const Slot = union(enum) { open, left_out, pair: Pair };

/// A bone of a chain, by where it ends: 0 where the chain starts, 1 its end.
const Stop = struct { bone: u32, end: f32 };

/// Bones that follow each other, the one they hang on, and the one that goes on
/// from them.
const Stretch = struct { bones: []const u32, above: u32, next: ?u32 = null };

const Maker = struct {
    arena: Allocator,
    mine: *const gltf.Model,
    theirs: *const gltf.Model,
    my_rig: *const Rig,
    their_rig: *const Rig,
    slots: []Slot,
    limbs: std.ArrayList(LimbPair) = .empty,

    fn put(self: *Maker, pair: Pair) void {
        if (self.slots[pair.bone] == .open) self.slots[pair.bone] = .{ .pair = pair };
    }

    fn pairOne(self: *Maker, bone: u32, from: u32) void {
        self.put(.{ .bone = bone, .from = from, .to = from });
    }

    /// Whether most of this body's bones are the other's by name.
    fn oneSkeleton(self: *const Maker) bool {
        var bones: usize = 0;
        var alike: usize = 0;
        for (self.my_rig.roles, 0..) |role, node| {
            if (role == .none or role == .rider) continue;
            bones += 1;
            const other = self.sameName(@intCast(node)) orelse continue;
            alike += @intFromBool(self.their_rig.roles[other] == role);
        }
        return bones > 0 and @as(f32, @floatFromInt(alike)) >= same_names * @as(f32, @floatFromInt(bones));
    }

    fn sameName(self: *const Maker, node: u32) ?u32 {
        const name = self.mine.nodes[node].name;
        if (name.len == 0) return null;
        for (self.theirs.nodes, 0..) |*other, index| if (sameWord(name, other.name)) return @intCast(index);
        return null;
    }

    fn pairNames(self: *Maker) !void {
        for (self.my_rig.roles, 0..) |role, node| {
            if (role == .none) continue;
            const other = self.sameName(@intCast(node)) orelse continue;
            if (self.their_rig.roles[other] == .none) continue;
            const limb = role == .upper_arm or role == .forearm or role == .hand or role == .thigh or role == .shin or role == .wing;
            self.put(.{ .bone = @intCast(node), .from = other, .to = other, .why = .name, .points = limb });
        }
    }

    fn pairTrunks(self: *Maker) !void {
        const mine = self.my_rig;
        const theirs = self.their_rig;
        const my_head = mine.head();
        const their_head = theirs.head();
        const my_neck = mine.neck[0 .. mine.neck.len - @intFromBool(my_head != null)];
        const their_neck = theirs.neck[0 .. theirs.neck.len - @intFromBool(their_head != null)];
        const their_chest = lastOr(theirs.trunk, theirs.pelvis);
        try self.pairChain(
            .{ .bones = mine.trunk[@min(1, mine.trunk.len)..], .above = mine.pelvis, .next = firstOf(mine.neck) },
            .{ .bones = theirs.trunk[@min(1, theirs.trunk.len)..], .above = theirs.pelvis, .next = firstOf(theirs.neck) },
            false,
        );
        if (their_neck.len > 0) {
            try self.pairChain(
                .{ .bones = my_neck, .above = lastOr(mine.trunk, mine.pelvis), .next = my_head },
                .{ .bones = their_neck, .above = their_chest, .next = their_head },
                false,
            );
        } else if (their_head) |head| {
            // A neck where the other has none leans with its head.
            for (my_neck, 1..) |bone, number| self.put(.{ .bone = bone, .from = their_chest, .to = head, .share = @as(f32, @floatFromInt(number)) / @as(f32, @floatFromInt(my_neck.len + 1)) });
        }
        if (my_head) |head| if (their_head orelse (if (their_neck.len > 0) their_neck[their_neck.len - 1] else null)) |other| self.pairOne(head, other);
    }

    fn lastOr(bones: []const u32, otherwise: u32) u32 {
        return if (bones.len > 0) bones[bones.len - 1] else otherwise;
    }

    fn firstOf(bones: []const u32) ?u32 {
        return if (bones.len > 0) bones[0] else null;
    }

    /// Each limb with the other's of the same kind and side; where there are
    /// several (four legs, six) the first from the front with the first.
    fn pairLimbs(self: *Maker) !void {
        for (std.enums.values(rig_mod.LimbKind)) |kind| for (std.enums.values(rig_mod.Side)) |side| {
            const mine = try self.limbsOf(self.my_rig, kind, side);
            const theirs = try self.limbsOf(self.their_rig, kind, side);
            for (mine[0..@min(mine.len, theirs.len)], theirs[0..@min(mine.len, theirs.len)]) |my_limb, their_limb| {
                try self.limbs.append(self.arena, .{ .mine = my_limb, .theirs = their_limb });
                switch (kind) {
                    .arm => try self.pairStretches(my_limb, their_limb, &.{ .collar, .upper_arm, .forearm, .hand }),
                    .leg => try self.pairStretches(my_limb, their_limb, &.{ .thigh, .shin, .foot }),
                    .wing, .tail, .chain => try self.pairChain(.{ .bones = my_limb.bones, .above = my_limb.from }, .{ .bones = their_limb.bones, .above = their_limb.from }, kind == .wing),
                }
            }
        };
    }

    fn limbsOf(self: *Maker, rig: *const Rig, kind: rig_mod.LimbKind, side: rig_mod.Side) ![]const *const rig_mod.Limb {
        var found: std.ArrayList(*const rig_mod.Limb) = .empty;
        for (rig.limbs) |*limb| if (limb.kind == kind and limb.side == side and limb.bones.len > 0) try found.append(self.arena, limb);
        const front = struct {
            fn before(of_rig: *const Rig, first: *const rig_mod.Limb, second: *const rig_mod.Limb) bool {
                return along(of_rig, first) > along(of_rig, second);
            }
            fn along(of_rig: *const Rig, limb: *const rig_mod.Limb) f32 {
                return math.dot3(of_rig.origin(limb.bones[0]), of_rig.front)[0];
            }
        };
        std.mem.sort(*const rig_mod.Limb, found.items, rig, front.before);
        return found.items;
    }

    /// The bones of a limb stretch by stretch, so a thigh of one bone goes
    /// with a thigh of two.
    fn pairStretches(self: *Maker, my_limb: *const rig_mod.Limb, their_limb: *const rig_mod.Limb, stretches: []const Role) !void {
        for (stretches) |role| {
            const mine = stretchOf(self.my_rig, my_limb, role);
            const theirs = stretchOf(self.their_rig, their_limb, role);
            // A sole and a collarbone keep how they stand; the bones between
            // point where the other's do.
            try self.pairChain(mine, theirs, role != .foot and role != .collar);
        }
    }

    /// The bones of `limb` that are its `role`: they follow each other.
    fn stretchOf(rig: *const Rig, limb: *const rig_mod.Limb, role: Role) Stretch {
        var first: usize = 0;
        while (first < limb.bones.len and rig.roles[limb.bones[first]] != role) first += 1;
        var end = first;
        while (end < limb.bones.len and rig.roles[limb.bones[end]] == role) end += 1;
        return .{ .bones = limb.bones[first..end], .above = if (first > 0) limb.bones[first - 1] else limb.from, .next = if (end < limb.bones.len) limb.bones[end] else null };
    }

    /// `mine` with `theirs`, two chains that do the same: one to one when they
    /// have as many bones, else by where each ends.
    fn pairChain(self: *Maker, mine: Stretch, theirs: Stretch, points: bool) !void {
        if (mine.bones.len == 0 or theirs.bones.len == 0) return;
        if (mine.bones.len == theirs.bones.len) {
            for (mine.bones, theirs.bones) |bone, other| self.put(.{ .bone = bone, .from = other, .to = other, .points = points });
            return;
        }
        const my_stops = try self.stopsOf(self.my_rig, mine);
        const their_stops = try self.stopsOf(self.their_rig, theirs);
        for (my_stops) |stop| {
            var before = Stop{ .bone = theirs.above, .end = 0 };
            const after = for (their_stops) |candidate| {
                if (candidate.end >= stop.end - 1e-4) break candidate;
                before = candidate;
            } else their_stops[their_stops.len - 1];
            const gap = after.end - before.end;
            const share = if (gap > 1e-5) std.math.clamp((stop.end - before.end) / gap, 0, 1) else 1;
            const pair: Pair = if (share > 0.999)
                .{ .bone = stop.bone, .from = after.bone, .to = after.bone, .points = points }
            else
                .{ .bone = stop.bone, .from = before.bone, .to = after.bone, .share = share, .points = points };
            self.put(pair);
        }
    }

    /// How far along the chain each bone ends: where the next starts, and the
    /// last of a limb where its flesh does.
    fn stopsOf(self: *Maker, rig: *const Rig, stretch: Stretch) ![]const Stop {
        const bones = stretch.bones;
        const stops = try self.arena.alloc(Stop, bones.len);
        var length: f32 = 0;
        for (bones, stops, 0..) |bone, *stop, index| {
            const next = if (index + 1 < bones.len) bones[index + 1] else stretch.next;
            length += @max(if (next) |after| math.length3(rig.origin(after) - rig.origin(bone))[0] else rig.reach[bone], 1e-5);
            stop.* = .{ .bone = bone, .end = length };
        }
        for (stops) |*stop| stop.end /= length;
        return stops;
    }

    /// Fingers, toes and what else rides along: with the other's of the same
    /// name, under the bone that goes with the one they hang on.
    fn pairRiders(self: *Maker) !void {
        for (self.my_rig.roles, 0..) |role, node| {
            if (role != .rider or self.slots[node] != .open) continue;
            const said = self.my_rig.names[node];
            if (!said.kind.isFinger() and said.kind != .toe) continue;
            const owner = self.my_rig.owner(@intCast(node)) orelse continue;
            const of_owner = switch (self.slots[owner]) {
                .pair => |pair| if (pair.share > 0.5 or pair.from == pair.to) pair.to else pair.from,
                else => continue,
            };
            const like = self.likeRider(said, @intCast(node), of_owner) orelse continue;
            self.put(.{ .bone = @intCast(node), .from = like, .to = like, .points = said.kind.isFinger() });
        }
    }

    /// The rider of `owner` that is the same finger and the same joint of it:
    /// by how many of its kind are above it, since tools count from 0 or 1.
    fn likeRider(self: *const Maker, said: rig_mod.Name, node: u32, owner: u32) ?u32 {
        const depth = depthOf(self.my_rig, node);
        for (self.their_rig.roles, 0..) |role, other| {
            if (role != .rider or self.their_rig.names[other].kind != said.kind) continue;
            if (self.their_rig.owner(@intCast(other)) != owner) continue;
            if (depthOf(self.their_rig, @intCast(other)) == depth) return @intCast(other);
        }
        return null;
    }

    fn depthOf(rig: *const Rig, node: u32) u32 {
        var depth: u32 = 0;
        var walk = rig.parents[node];
        while (walk != no_node and rig.names[walk].kind == rig.names[node].kind and depth < 16) : (walk = rig.parents[walk]) depth += 1;
        return depth;
    }

    fn finish(self: *Maker) !Pairs {
        var list: std.ArrayList(Pair) = .empty;
        for (self.slots) |slot| switch (slot) {
            // A clip doesn't turn a bone whose matrix shears.
            .pair => |pair| if (!self.mine.nodes[pair.bone].isSheared()) try list.append(self.arena, pair),
            else => {},
        };
        return .{ .list = list.items, .limbs = self.limbs.items };
    }
};

/// Two names of the same letters and digits, whatever their case and signs and
/// whatever a tool put before a colon.
pub fn sameWord(first: []const u8, second: []const u8) bool {
    var one = Letters{ .text = afterColon(first) };
    var other = Letters{ .text = afterColon(second) };
    var any = false;
    while (true) {
        const mine = one.next();
        const theirs = other.next();
        if (mine == null or theirs == null) return any and mine == null and theirs == null;
        if (mine.? != theirs.?) return false;
        any = true;
    }
}

fn afterColon(name: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, name, ':')) |at| name[at + 1 ..] else name;
}

const Letters = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Letters) ?u8 {
        while (self.at < self.text.len) {
            const letter = self.text[self.at];
            self.at += 1;
            if (std.ascii.isAlphanumeric(letter) or letter >= 0x80) return std.ascii.toLower(letter);
        }
        return null;
    }
};

test {
    _ = @import("bone_pairs_tests.zig");
}
