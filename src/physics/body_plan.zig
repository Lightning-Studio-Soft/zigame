//! **A body file put on its model** (docs/PHYSICS.md → "A body from a
//! skeleton"): every row's bone found, the part above it, where its joint sits
//! and which way it bends, the shape's own frame, which parts pass through
//! each other. The one place that turns `skeleton_body.zig`'s numbers into
//! geometry, so the simulation, the fitter, `zigame check` and the picture of
//! a body cannot read a file differently.
//!
//! **A part's own frame** starts where its bone starts and has the model's
//! axes at rest. So a part's turn IS how far its bone turned from the rest
//! pose, whatever axes the file gave the bone, and two parts at rest are not
//! turned from each other at all.
//!
//! Turns are quaternions composed the way the animation composes them:
//! `math.qmul(a, b)` is "a, then b" (`animation/limb_ik.zig`).
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const skeleton_body = @import("skeleton_body.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const Quat = math.Quat;
const Body = skeleton_body.Body;
const Part = skeleton_body.Part;
pub const Shape = skeleton_body.Shape;
pub const max_parts = skeleton_body.max_parts;

/// No part.
pub const no_part: u8 = std.math.maxInt(u8);
/// A set of parts, one bit each.
pub const PartSet = std.bit_set.IntegerBitSet(max_parts);

/// How a joint bends: three axes square to each other in the model's frame at
/// rest, and how far about each, radians from the rest pose.
pub const Joint = struct {
    /// Along the part, from the joint on.
    along: Vec = math.vec3(0, 1, 0),
    /// What it bends about.
    across: Vec = math.vec3(1, 0, 0),
    /// Square to both: `along × across`. Turning about it takes the part
    /// toward `across`.
    square: Vec = math.vec3(0, 0, -1),
    bend: [2]f32 = .{ 0, 0 },
    side: [2]f32 = .{ 0, 0 },
    twist: [2]f32 = .{ 0, 0 },

    /// The turn the middle of its range is, from the rest pose.
    pub fn middle(self: *const Joint) Quat {
        return self.turnOf(.{ .bend = mid(self.bend), .side = mid(self.side), .twist = 0 });
    }

    /// The turn that bends it so.
    pub fn turnOf(self: *const Joint, bent: Bent) Quat {
        const swing = self.across * math.splat3(bent.bend) + self.square * math.splat3(bent.side);
        const angle = math.length3(swing)[0];
        const twisted = math.quatFromNormAxisAngle(self.along, bent.twist);
        if (!(angle > 1e-7)) return twisted;
        return math.qmul(twisted, math.quatFromNormAxisAngle(swing / math.splat3(angle), angle));
    }

    /// How far each way `turn` bends it: the twist along the part, then the
    /// one swing that is left, as its shares about the two other axes.
    pub fn bentBy(self: *const Joint, turn: Quat) Bent {
        const lengthwise = math.dot3(turn, self.along)[0];
        var twist = 2 * std.math.atan2(lengthwise, turn[3]);
        if (twist > std.math.pi) twist -= 2 * std.math.pi;
        if (twist < -std.math.pi) twist += 2 * std.math.pi;
        var swing = math.qmul(math.quatFromNormAxisAngle(self.along, -twist), turn);
        if (swing[3] < 0) swing = -swing;
        const sine = math.length3(swing)[0];
        if (!(sine > 1e-7)) return .{ .bend = 0, .side = 0, .twist = twist };
        const share = math.splat3(2 * std.math.atan2(sine, swing[3]) / sine);
        const spread = swing * share;
        return .{ .bend = math.dot3(spread, self.across)[0], .side = math.dot3(spread, self.square)[0], .twist = twist };
    }
};

fn mid(range: [2]f32) f32 {
    return (range[0] + range[1]) * 0.5;
}

/// How far a joint is bent, radians from the rest pose.
pub const Bent = struct { bend: f32 = 0, side: f32 = 0, twist: f32 = 0 };

/// One part on the model.
pub const Placed = struct {
    /// Its row in the file.
    row: u8,
    bone: u32,
    /// The part above it, `no_part` for the first.
    above: u8 = no_part,
    /// Where its bone starts at rest.
    origin: Vec,
    shape: Shape,
    /// The shape's middle from there, and how its own axes (X its width, Y
    /// its length, Z its depth) lie at rest.
    middle: Vec,
    turn: Quat,
    /// Half its width, length and depth. A capsule's length is between the
    /// middles of its round ends.
    half: [3]f32,
    radius: f32,
    mass: f32,
    joint: Joint = .{},

    /// Cubic metres (of the model).
    pub fn volume(self: *const Placed) f32 {
        const round = std.math.pi * self.radius * self.radius;
        return switch (self.shape) {
            .capsule => round * (2 * self.half[1] + self.radius * 4.0 / 3.0),
            .sphere => round * self.radius * 4.0 / 3.0,
            .box => 8 * self.half[0] * self.half[1] * self.half[2],
        };
    }

    /// The farthest any of it is from its joint.
    pub fn farthest(self: *const Placed) f32 {
        const from_middle = switch (self.shape) {
            .capsule => self.half[1] + self.radius,
            .sphere => self.radius,
            .box => @sqrt(self.half[0] * self.half[0] + self.half[1] * self.half[1] + self.half[2] * self.half[2]),
        };
        return math.length3(self.middle)[0] + from_middle;
    }
};

/// Where a part is: its joint, and its turn from the rest pose.
pub const Place = struct {
    at: Vec = math.vec3_zero,
    turn: Quat = math.qidentity,

    /// A point given from the joint at rest, moved with the part.
    pub fn point(self: Place, from_joint: Vec) Vec {
        return self.at + math.rotate(self.turn, from_joint);
    }

    /// Whether a body can be there: a clip may hold a key that is no number, or
    /// one past the end of the world.
    pub fn isInWorld(self: Place) bool {
        return @reduce(.And, held(self.at) == self.at) and std.math.isFinite(@reduce(.Add, self.turn));
    }
};

/// No body is farther out than this along any axis, metres: beyond it a
/// simulation can't tell a hand from a foot.
pub const world_edge: f32 = 1e6;

/// A place or a push out of a component, near enough for a body: a file and
/// another machine may write any number there (docs/PHYSICS.md → "Hostile
/// numbers").
pub fn held(value: Vec) Vec {
    var out = value;
    inline for (0..3) |axis| out[axis] = if (std.math.isNan(value[axis])) 0 else std.math.clamp(value[axis], -world_edge, world_edge);
    return out;
}

/// Where a body stands: from the model's frame at rest to the world. A body
/// has one size, so a stretched entity's is the mean of its three.
pub const Frame = struct {
    at: Vec = math.vec3_zero,
    turn: Quat = math.qidentity,
    scale: f32 = 1,

    const least_scale: f32 = 1e-4;
    const most_scale: f32 = 1e4;

    /// Why no body can stand in an entity's world matrix, which a file makes
    /// anything; null when one can.
    pub fn unfit(matrix: Mat) ?[]const u8 {
        const at = limb_ik.positionOf(matrix);
        if (@reduce(.Or, held(at) != at)) return "it stands too far out for a body";
        inline for (0..3) |axis| {
            const size = math.length3(matrix[axis])[0];
            if (!(size >= least_scale and size <= most_scale)) return "its scale makes it too small or too big for a body";
        }
        const mirrors = math.dot3(math.cross3(matrix[0], matrix[1]), matrix[2])[0] < 0;
        return if (mirrors) "its negative scale mirrors it, and no body is mirrored; turn it round instead" else null;
    }

    /// The frame an entity's world matrix is, or the nearest to it that a body
    /// can have (`unfit`).
    pub fn of(matrix: Mat) Frame {
        const sizes = (math.length3(matrix[0]) + math.length3(matrix[1]) + math.length3(matrix[2])) / math.splat3(3);
        const scale = if (std.math.isFinite(sizes[0])) sizes[0] else 1;
        const turn = limb_ik.rotationOf(matrix);
        return .{
            .at = held(limb_ik.positionOf(matrix)),
            .turn = if (std.math.isFinite(math.length3(turn)[0] + turn[3])) turn else math.qidentity,
            .scale = std.math.clamp(scale, least_scale, most_scale),
        };
    }

    pub fn point(self: Frame, from: Vec) Vec {
        return self.at + math.rotate(self.turn, from * math.splat3(self.scale));
    }

    /// The point `out` is, given from the frame.
    pub fn pointWithin(self: Frame, out: Vec) Vec {
        return math.rotate(limb_ik.conjugate(self.turn), out - self.at) / math.splat3(self.scale);
    }

    /// A place in the frame, in the world.
    pub fn place(self: Frame, inner: Place) Place {
        return .{ .at = self.point(inner.at), .turn = math.qmul(inner.turn, self.turn) };
    }

    /// A place in the world, in the frame: `place` undone.
    pub fn within(self: Frame, outer: Place) Place {
        return .{ .at = self.pointWithin(outer.at), .turn = math.qmul(outer.turn, limb_ik.conjugate(self.turn)) };
    }
};

/// What is wrong with a row. `row` is the row's place in the file.
pub const Problem = struct {
    row: u8,
    /// The other row it is about, where there is one.
    other: u8 = 0,
    kind: Kind,

    pub const Kind = enum {
        /// The model has no bone of that name.
        no_bone,
        /// Another row has the same bone.
        twice,
        /// No thickness, or no length.
        no_size,
        /// No other part is above it, and the first is not either: it is not
        /// one body.
        apart,
        /// A least angle above the most.
        backwards,
        /// Its shape is nowhere near its bone: fitted to another size.
        far,
        /// More than twenty times lighter or heavier than the part above.
        weight,
        /// A pair to `ignore` names a bone with no part. `row` is the pair's
        /// place in `ignore`; `other` is 1 when it is the pair's second name.
        no_pair,
    };
};

/// A body on its model. `part_of` lives in the allocator `put` was given.
pub const Plan = struct {
    /// The parts, each after the one above it.
    parts: [max_parts]Placed = undefined,
    count: u8 = 0,
    /// The part each node of the model moves with, `no_part` for none.
    part_of: []u8 = &.{},
    /// The parts each part passes through: its neighbours, what overlaps it
    /// at rest, what the file says.
    through: [max_parts]PartSet = @splat(.empty),

    pub fn list(self: *const Plan) []const Placed {
        return self.parts[0..self.count];
    }

    /// All of its parts.
    pub fn every(self: *const Plan) PartSet {
        var out = PartSet.empty;
        out.setRangeValue(.{ .start = 0, .end = self.count }, true);
        return out;
    }

    /// Whether part `part` is `top` or hangs from it.
    pub fn isUnder(self: *const Plan, part: usize, top: u8) bool {
        var at: u8 = @intCast(part);
        while (at != no_part) : (at = self.parts[at].above) {
            if (at == top) return true;
        }
        return false;
    }

    pub fn deinit(self: *Plan, allocator: Allocator) void {
        allocator.free(self.part_of);
        self.* = undefined;
    }

    /// The part of the bone called `name`, or null when no part has that bone.
    pub fn partNamed(self: *const Plan, model: *const gltf.Model, name: []const u8) ?u8 {
        const bone = limb_ik.nodeNamed(model, name) orelse return null;
        for (self.list(), 0..) |*part, index| {
            if (part.bone == bone) return @intCast(index);
        }
        return null;
    }

    /// Where each part is while the model stands at rest.
    pub fn atRest(self: *const Plan) [max_parts]Place {
        var places: [max_parts]Place = @splat(.{});
        for (self.list(), 0..) |*part, index| places[index] = .{ .at = part.origin };
        return places;
    }

    /// Where each part is in a pose: `world` is every node's matrix in the
    /// frame `rest` is in.
    pub fn inPose(self: *const Plan, rest: []const Mat, world: []const Mat) [max_parts]Place {
        var places: [max_parts]Place = @splat(.{});
        for (self.list(), 0..) |*part, index| places[index] = placeOf(rest, world, part.bone);
        return places;
    }

    /// How far part `index`'s joint is bent in `places`.
    pub fn bentIn(self: *const Plan, places: []const Place, index: usize) Bent {
        const part = &self.parts[index];
        if (part.above == no_part) return .{};
        return part.joint.bentBy(math.qmul(places[index].turn, limb_ik.conjugate(places[part.above].turn)));
    }

    /// The pairs of parts whose shapes overlap in `places`, neighbours left out.
    pub fn overlaps(self: *const Plan, places: []const Place, margin: f32) [max_parts]PartSet {
        var out: [max_parts]PartSet = @splat(.empty);
        for (self.list(), 0..) |*part, index| {
            for (self.list()[0..index], 0..) |*other, other_index| {
                if (part.above == other_index or other.above == index) continue;
                if (gapBetween(part, places[index], other, places[other_index]) >= margin) continue;
                out[index].set(other_index);
                out[other_index].set(index);
            }
        }
        return out;
    }
};

/// How far a bone turned and moved from the rest pose.
pub fn placeOf(rest: []const Mat, world: []const Mat, bone: u32) Place {
    return .{
        .at = limb_ik.positionOf(world[bone]),
        .turn = math.qmul(limb_ik.conjugate(limb_ik.rotationOf(rest[bone])), limb_ik.rotationOf(world[bone])),
    };
}

/// Every node's matrix with `model` standing at rest, its import settings
/// (`import_root`) applied. Caller frees.
pub fn restOf(allocator: Allocator, model: *const gltf.Model, import_root: Mat) error{OutOfMemory}![]Mat {
    const rest = try limb_ik.restWorld(allocator, model);
    for (rest) |*matrix| matrix.* = math.mul(matrix.*, import_root);
    return rest;
}

/// Put `body` on `model`, whose nodes stand at `rest` (`restOf`). A row that
/// can't be used is left out and told in `problems`; what is left is still one
/// body.
pub fn put(allocator: Allocator, model: *const gltf.Model, rest: []const Mat, body: *const Body, problems: ?*std.ArrayList(Problem)) error{OutOfMemory}!Plan {
    var plan = Plan{ .part_of = try allocator.alloc(u8, model.nodes.len) };
    errdefer allocator.free(plan.part_of);
    @memset(plan.part_of, no_part);

    // The rows that name a bone, by bone.
    var bones: [max_parts]u32 = undefined;
    var rows: [max_parts]u8 = undefined;
    var found: usize = 0;
    for (body.list(), 0..) |*part, index| {
        const row: u8 = @intCast(index);
        const bone = limb_ik.nodeNamed(model, part.getBone()) orelse {
            try tell(allocator, problems, .{ .row = row, .kind = .no_bone });
            continue;
        };
        const before = for (bones[0..found], rows[0..found]) |other, other_row| {
            if (other == bone) break other_row;
        } else null;
        if (before) |other_row| {
            try tell(allocator, problems, .{ .row = row, .other = other_row, .kind = .twice });
            continue;
        }
        if (!hasSize(part)) {
            try tell(allocator, problems, .{ .row = row, .kind = .no_size });
            continue;
        }
        bones[found] = bone;
        rows[found] = row;
        found += 1;
    }

    // Each after the part above it, else in the file's order.
    var placed: PartSet = .empty;
    while (plan.count < found) {
        const before = plan.count;
        for (0..found) |index| {
            if (placed.isSet(index)) continue;
            const above_bone = boneAbove(model, bones[index], bones[0..found]);
            var above: u8 = no_part;
            if (above_bone) |bone| {
                above = plan.part_of[bone];
                if (above == no_part) continue;
            } else if (plan.count > 0) {
                // A second beginning: hang it from the first, so the body
                // stays in one piece.
                above = 0;
                try tell(allocator, problems, .{ .row = rows[index], .other = plan.parts[0].row, .kind = .apart });
            }
            placed.set(index);
            plan.part_of[bones[index]] = plan.count;
            plan.parts[plan.count] = placeRow(&body.list()[rows[index]], rows[index], bones[index], above, limb_ik.positionOf(rest[bones[index]]));
            plan.count += 1;
        }
        if (plan.count == before) break;
    }

    // Every other bone goes with the nearest part above it.
    const own = try allocator.dupe(u8, plan.part_of);
    defer allocator.free(own);
    for (plan.part_of, 0..) |*part, index| {
        var walk: ?u32 = @intCast(index);
        var steps: u32 = 0;
        while (walk) |node| : (steps += 1) {
            if (steps > gltf.max_node_depth) break;
            if (own[node] != no_part) {
                part.* = own[node];
                break;
            }
            walk = model.nodes[node].parent;
        }
    }

    if (problems != null) try judge(allocator, &plan, rest, body, problems);
    plan.through = plan.overlaps(&plan.atRest(), 0.004 * reachOf(&plan));
    for (plan.list(), 0..) |*part, index| {
        plan.through[index].set(index);
        if (part.above == no_part) continue;
        plan.through[index].set(part.above);
        plan.through[part.above].set(index);
    }
    for (body.ignored(), 0..) |*pair, index| {
        const part = plan.partNamed(model, pair.getPart()) orelse {
            try tell(allocator, problems, .{ .row = @intCast(index), .other = 0, .kind = .no_pair });
            continue;
        };
        const other = plan.partNamed(model, pair.getOther()) orelse {
            try tell(allocator, problems, .{ .row = @intCast(index), .other = 1, .kind = .no_pair });
            continue;
        };
        plan.through[part].set(other);
        plan.through[other].set(part);
    }
    return plan;
}

fn tell(allocator: Allocator, problems: ?*std.ArrayList(Problem), problem: Problem) !void {
    if (problems) |list| try list.append(allocator, problem);
}

/// The nearest bone above `bone` that is one of `parts`.
fn boneAbove(model: *const gltf.Model, bone: u32, parts: []const u32) ?u32 {
    var walk = model.nodes[bone].parent;
    var steps: u32 = 0;
    while (walk) |node| : (steps += 1) {
        if (steps > gltf.max_node_depth) return null;
        if (std.mem.indexOfScalar(u32, parts, node) != null) return node;
        walk = model.nodes[node].parent;
    }
    return null;
}

/// Whether the row's shape has a size to collide with.
fn hasSize(part: *const Part) bool {
    const length = math.length3(part.to - part.from)[0];
    return switch (part.shape) {
        .capsule, .sphere => part.radius > 0,
        .box => part.width > 0 and part.depth > 0 and length > 0,
    };
}

fn placeRow(part: *const Part, row: u8, bone: u32, above: u8, origin: Vec) Placed {
    const from = part.from - origin;
    const to = part.to - origin;
    const length = math.length3(to - from)[0];
    var out = Placed{
        .row = row,
        .bone = bone,
        .above = above,
        .origin = origin,
        .shape = if (part.shape == .capsule and !(length > 1e-3 * part.radius)) .sphere else part.shape,
        .middle = (from + to) * math.splat3(0.5),
        .turn = math.qidentity,
        .half = .{ if (part.shape == .box) part.width * 0.5 else 0, length * 0.5, if (part.shape == .box) part.depth * 0.5 else 0 },
        .radius = if (part.shape == .box) 0 else part.radius,
        .mass = std.math.clamp(part.mass, skeleton_body.min_mass, skeleton_body.max_mass),
    };
    if (part.shape == .sphere) {
        out.middle = from;
        out.half = .{ 0, 0, 0 };
    }
    const lengthwise = if (length > 1e-9 and out.shape != .sphere) (to - from) / math.splat3(length) else math.vec3(0, 1, 0);
    const wide = squareTo(part.axis, lengthwise);
    out.turn = turnFrom(wide, lengthwise, math.cross3(wide, lengthwise));

    const along = if (math.length3(out.middle)[0] > 0.02 * out.farthest()) limb_ik.normalized(out.middle) else lengthwise;
    const across = squareTo(part.axis, along);
    out.joint = .{
        .along = along,
        .across = across,
        .square = math.cross3(along, across),
        .bend = radiansOf(part.bend),
        .side = radiansOf(part.side),
        .twist = radiansOf(part.twist),
    };
    return out;
}

/// `axis` made square to the unit `to`; any axis square to it when they are
/// the same one.
pub fn squareTo(axis: Vec, to: Vec) Vec {
    const flat = axis - to * math.dot3(axis, to);
    if (math.length3(flat)[0] > 1e-3 * @max(math.length3(axis)[0], 1e-6)) return limb_ik.normalized(flat);
    const other = if (@abs(to[0]) < 0.8) math.vec3(1, 0, 0) else math.vec3(0, 0, 1);
    return limb_ik.normalized(other - to * math.dot3(other, to));
}

/// The turn that takes X, Y and Z onto these three.
fn turnFrom(wide: Vec, lengthwise: Vec, deep: Vec) Quat {
    return limb_ik.rotationOf(.{ wide, lengthwise, deep, math.vec4(0, 0, 0, 1) });
}

/// A range of the file in radians, the lesser first.
fn radiansOf(degrees: Vec) [2]f32 {
    return .{ math.toRadians(@min(degrees[0], degrees[1])), math.toRadians(@max(degrees[0], degrees[1])) };
}

/// The farthest any part's bone is from the first's: how big the body is.
fn reachOf(plan: *const Plan) f32 {
    var farthest: f32 = 0;
    for (plan.list()) |*part| farthest = @max(farthest, math.length3(part.origin - plan.parts[0].origin)[0] + part.farthest());
    return farthest;
}

/// What only a person asks about: angles the wrong way round, a shape far from
/// its bone, a part too light for the one it hangs from.
fn judge(allocator: Allocator, plan: *const Plan, rest: []const Mat, body: *const Body, problems: ?*std.ArrayList(Problem)) !void {
    // How far the bones themselves are spread, those with no part of their own
    // too: what no shape's size changes.
    var bones: f32 = 0;
    for (plan.part_of, rest) |part, *matrix| {
        if (part != no_part) bones = @max(bones, math.length3(limb_ik.positionOf(matrix.*) - plan.parts[0].origin)[0]);
    }
    for (plan.list()) |*part| {
        const row = &body.list()[part.row];
        for ([_]Vec{ row.bend, row.side, row.twist }) |limits| {
            if (limits[0] <= limits[1]) continue;
            try tell(allocator, problems, .{ .row = part.row, .kind = .backwards });
            break;
        }
        const away = math.length3(part.middle)[0];
        const own = part.farthest() - away;
        if (away > 2 * own + 0.1 * bones or (bones > 0 and own > 1.5 * bones)) try tell(allocator, problems, .{ .row = part.row, .kind = .far });
        if (part.above == no_part) continue;
        const above = &plan.parts[part.above];
        if (part.mass * 20 < above.mass or part.mass > above.mass * 20) {
            try tell(allocator, problems, .{ .row = part.row, .other = above.row, .kind = .weight });
        }
    }
}

// ─── How far two parts are apart ────────────────────────────────────────────

/// The gap between two parts where they stand, less than zero when they
/// overlap: from a handful of points of each to the other's shape, near enough
/// to say who passes through whom.
pub fn gapBetween(part: *const Placed, place: Place, other: *const Placed, other_place: Place) f32 {
    return @min(gapTo(part, place, other, other_place), gapTo(other, other_place, part, place));
}

/// The least distance from `probe`'s sample points to `solid`.
fn gapTo(probe: *const Placed, probe_place: Place, solid: *const Placed, solid_place: Place) f32 {
    var least = std.math.inf(f32);
    switch (probe.shape) {
        .sphere => least = distanceTo(solid, solid_place, probe_place.point(probe.middle)) - probe.radius,
        .capsule => for (0..9) |step| {
            const share = @as(f32, @floatFromInt(step)) / 4 - 1;
            const along = math.rotate(probe.turn, math.vec3(0, share * probe.half[1], 0));
            least = @min(least, distanceTo(solid, solid_place, probe_place.point(probe.middle + along)) - probe.radius);
        },
        .box => for (0..27) |step| {
            const corner = math.vec3(
                (@as(f32, @floatFromInt(step % 3)) - 1) * probe.half[0],
                (@as(f32, @floatFromInt(step / 3 % 3)) - 1) * probe.half[1],
                (@as(f32, @floatFromInt(step / 9)) - 1) * probe.half[2],
            );
            least = @min(least, distanceTo(solid, solid_place, probe_place.point(probe.middle + math.rotate(probe.turn, corner))));
        },
    }
    return least;
}

/// How far `point` is from the surface of `part`, less than zero inside it.
pub fn distanceTo(part: *const Placed, place: Place, point: Vec) f32 {
    // Into the part's frame at rest, then the shape's.
    const unturned = math.rotate(limb_ik.conjugate(place.turn), point - place.at) - part.middle;
    const local = math.rotate(limb_ik.conjugate(part.turn), unturned);
    switch (part.shape) {
        .sphere => return math.length3(local)[0] - part.radius,
        .capsule => {
            const nearest = std.math.clamp(local[1], -part.half[1], part.half[1]);
            return math.length3(local - math.vec3(0, nearest, 0))[0] - part.radius;
        },
        .box => {
            const over = math.vec3(@abs(local[0]) - part.half[0], @abs(local[1]) - part.half[1], @abs(local[2]) - part.half[2]);
            const outside = math.length3(@max(over, math.vec3_zero))[0];
            return if (outside > 0) outside else @max(over[0], @max(over[1], over[2]));
        },
    }
}

test {
    _ = @import("body_plan_tests.zig");
}
