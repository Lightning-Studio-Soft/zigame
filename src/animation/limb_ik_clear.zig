//! Limb IK's clearance (docs/RENDERING.md → "Animation" → "Limb IK"): a limb
//! never passes through what it reaches.
//!
//! A limb is checked by bending its chain toward a point (`limb_ik.chainPoints`,
//! the limb alone, the body where it is) and casting rays along its bones
//! through the animation hooks' `raycast`. Each bone, joint to joint, is its
//! centre line and, with a `radius`, eight lines that far around it, each
//! reached from the centre by a spoke (a ray sees only what it crosses: a side
//! line wholly inside the rock would pass). The end bone runs from its joint to
//! just above its contact and to its top over the contact (a foot's instep),
//! with lines across it in its own frame. A line that ends no more than `touch`
//! past a surface only touches it, and the end bone's own surface near its
//! contact is where it rests; the bones above it rest on nothing (a forearm
//! lying on the ledge its hand holds is in it).
//!
//! The tick asks four things of a limb:
//!
//! - **fitting**: how its bones clear at a point. The pole first: a ring of
//!   turns of the middle joint (`fitTurning`) when its own pole is blocked.
//!   Then the end bone: as the clip turns it, twisted away from the chain's
//!   root about its surface's normal, then perched (`flat` below 1: up on its
//!   toes, on its knuckles) over a ring of twists.
//! - **clear**: the point a limb wants, or when nothing there clears its
//!   stand-in: the nearest point of the same surface toward the chain's first
//!   joint whose bones clear — on a ledge whose top a hand cannot reach
//!   without its forearm through the edge, the lip. The surface is followed
//!   by rays along its normal, so its edge is where they stop finding it.
//!   Where nothing clears, the twist and perch that go least deep.
//! - **push**: a step's point for this tick moved out of what a bone would
//!   pass through, along that surface's normal, a few times over: a hand on its
//!   way from a hold to a ledge stays in front of the face until it can go over.
//! - **fadeBlocked**: whether a first reach would swing a bone through
//!   something on its way from the clip's pose (`fade_samples`); then it
//!   steps from near its goal instead.
//!
//! Every answer depends only on the pose, the body's offset, the limb and the
//! world's surfaces: the same input, the same goals.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const pose_mod = @import("pose.zig");
const limb_ik = @import("limb_ik.zig");
const limb_chain = @import("limb_chain.zig");
const system = @import("system.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const Pose = pose_mod.Pose;

/// How far above its contact the end bone's ray stops, metres: the contact
/// touches its surface by design.
pub const end_lift: f32 = 0.01;
/// How far apart a hit and the contact's own surface may be and still be
/// that surface, metres.
pub const same_surface: f32 = 0.01;
/// How far above a surface a ray looking for it starts, metres.
pub const probe_lift: f32 = 0.05;
/// Halvings of the searches along a surface (its edge, the nearest point
/// that clears): to about a millimetre over 30 cm.
pub const halvings = 8;
/// How many times a step's point is pushed out in one tick.
pub const pushes = 3;
/// How many times a middle joint swings away from what it meets.
pub const swings = 3;
/// Steps of a thorough turn of a middle joint each way, to half a turn
/// (`Check.fitTurning`): 22.5° each.
pub const turns = 8;
/// Halvings back toward its own turn once a step clears.
pub const turn_halvings = 3;
/// Halvings of the search for the flattest perch that clears.
pub const perch_halvings = 4;
/// How much farther than a surface a push takes a point, metres.
pub const push_margin: f32 = 0.005;
/// How much more than its radius a stand-in's wanted point must clear before
/// the limb steps back onto it, metres: a body that hovers at the edge does
/// not make the hand go back and forth.
pub const leave_margin: f32 = 0.01;
/// The least turn of an end bone worth trying, radians (5°).
pub const least_twist: f32 = 0.0873;
/// The twists of a perched end bone tried after the way it points
/// (`Check.fitting`), degrees, nearest that way first.
pub const perch_twists = [_]f32{ 0, 30, -30, 60, -60, 90, -90 };
/// Blends of the chain between the clip's and the goal's a fade-in is
/// checked at (`Check.fadeBlocked`).
pub const fade_samples = [_]f32{ 0.25, 0.5, 0.75 };
/// How far a line may end past a surface and only touch it, metres: a foot
/// on a hold against the wall above it, a hand on a lip.
pub const touch: f32 = 0.005;

/// A point on a surface (world).
pub const Surface = struct { point: Vec, normal: Vec };

/// What a bone would pass through.
pub const Hit = struct {
    /// Where its ray met the surface (world).
    point: Vec,
    /// The surface's normal there, turned to face the bone's way in.
    normal: Vec,
    /// How far past that surface the bone's far end goes, metres.
    depth: f32,
    /// Which bone: 0 the chain's first, the end bone last.
    bone: usize = 0,
    /// How far from the bone's centre the line that met it ran, metres (0
    /// for its centre line, its radius for a side).
    off_centre: f32 = 0,
};

/// How a limb's bones fit at a point (`Check.fit`).
pub const Fit = struct {
    /// What is still in the way, or null.
    hit: ?Hit,
    /// The pole that bends its middle joint (model space).
    pole: [4]f32,
};

/// The point a limb goes to, and whether it is a stand-in.
pub const Cleared = struct {
    surface: Surface,
    /// Short of the point wanted, which is blocked.
    stand_in: bool = false,
    /// The point wanted is blocked (a stand-in or not, the limb is short of it
    /// or still blocked).
    blocked: bool = false,
    /// The end bone's turn about the surface's normal there, radians
    /// (`limb_ik.Limb.twist`).
    twist: f32 = 0,
    /// How much of its turn to the surface the end bone takes there
    /// (`limb_ik.Limb.flat`): less than 1, perched.
    flat: f32 = 1,
};

/// A turn of the end bone about its surface's normal and how flat to the
/// surface it lies (`limb_ik.Limb.twist`, `flat`).
pub const EndTurn = struct { twist: f32 = 0, flat: f32 = 1 };

/// A turn of the end bone with which a limb's bones clear, and the pole that
/// bends its middle joint then.
pub const Fitted = struct { twist: f32, pole: [4]f32, flat: f32 = 1 };

/// One character's pose and world, to ask about any of its limbs this tick.
pub const Check = struct {
    /// Scratch (the tick's arena: nothing is freed one by one).
    allocator: Allocator,
    model: *const gltf.Model,
    /// The clip's pose with its layers: what the limbs bend from, and its
    /// world matrices (model space).
    pose: *const Pose,
    world: []const Mat,
    rest: []const Mat,
    /// The body bone and how far it is moved, model space.
    body: u32,
    offset: Vec,
    /// The joints a limb with `limits` keeps within.
    ranges: ?*const limb_chain.Ranges = null,
    to_world: Mat,
    to_model: Mat,
    ray: system.Raycast,
    /// Every line cast and the deepest hit kept rather than the first: what
    /// `leastDeep` ranks by.
    deepest: bool = false,
    /// No `touch`: a line that crosses a surface at all meets it (a limb in
    /// the air touches nothing: `push`).
    strict: bool = false,

    /// `template` (every field of the limb but its goal) with its contact at
    /// `surface`.
    pub fn at(self: *const Check, template: *const limb_ik.Limb, surface: Surface) limb_ik.Limb {
        var limb = template.*;
        limb.goal = limb_ik.lanesOf(pointThrough(self.to_model, surface.point));
        limb.normal = limb_ik.lanesOf(directionThrough(self.to_model, surface.normal));
        return limb;
    }

    /// How `limb`'s bones clear with its contact on `surface`: with the clip's
    /// own turn of the end bone or, when that is blocked, the end bone turned
    /// about the surface's normal to point away from the chain's first joint
    /// (`limb_ik.awayTwist`: fingers over a lip, toes onto a hold); when the
    /// end bone itself is still in the way, perched: turned less than flat
    /// to the surface (`limb_ik.Limb.flat`), as little less as clears, at the
    /// first of `perch_twists` nearest that way that clears (a foot on a small
    /// hold under the wall turned along it, on its edge). Null when none of
    /// these clears.
    pub fn fitting(self: *const Check, template: *const limb_ik.Limb, surface: Surface, radius: f32) !?Fitted {
        var limb = template.*;
        limb.twist = 0;
        limb.flat = 1;
        const own = try self.fit(&limb, surface, radius);
        const own_hit = own.hit orelse return .{ .twist = 0, .pole = own.pole };
        const placed = self.at(&limb, surface);
        const away_twist = limb_ik.awayTwist(self.world, self.rest, &placed, self.rootOf(&placed) orelse return null);
        var end_blocked = own_hit.bone == limb.bends;
        var way: f32 = 0;
        if (@abs(away_twist) >= least_twist) {
            limb.twist = away_twist;
            const away = try self.fit(&limb, surface, radius);
            const away_hit = away.hit orelse return .{ .twist = away_twist, .pole = away.pole };
            end_blocked = end_blocked or away_hit.bone == limb.bends;
            way = away_twist;
        }
        if (!end_blocked) return null;
        // Perched: at the twist nearest `way` whose clip's turn (none of the
        // turn to the surface) clears, the flattest turn that clears.
        var twists: [perch_twists.len + 1]f32 = undefined;
        twists[0] = way;
        for (perch_twists, 1..) |degrees, index| twists[index] = std.math.degreesToRadians(degrees);
        std.mem.sort(f32, twists[1..], way, nearerTwist);
        limb.flat = 0;
        const unturned = for (twists, 0..) |twist, index| {
            if (index > 0 and @abs(twist - way) < least_twist) continue;
            limb.twist = twist;
            const tried = try self.fit(&limb, surface, radius);
            if (tried.hit == null) break tried;
        } else return null;
        var best: Fitted = .{ .twist = limb.twist, .pole = unturned.pole, .flat = 0 };
        var clear_flat: f32 = 0;
        var blocked_flat: f32 = 1;
        for (0..perch_halvings) |_| {
            limb.flat = (clear_flat + blocked_flat) / 2;
            const tried = try self.fit(&limb, surface, radius);
            if (tried.hit == null) {
                clear_flat = limb.flat;
                best = .{ .twist = limb.twist, .pole = tried.pole, .flat = limb.flat };
            } else blocked_flat = limb.flat;
        }
        return best;
    }

    /// When no turn of the end bone clears (`fitting`), the one with which
    /// its bones go the least deep into what they meet: the clip's, away
    /// from the chain's first joint, or any of `perch_twists`, flat to the
    /// surface or perched; the flattest and nearest the clip's on a tie.
    fn leastDeep(self: *const Check, template: *const limb_ik.Limb, surface: Surface, radius: f32) !EndTurn {
        var scanning = self.*;
        scanning.deepest = true;
        var limb = template.*;
        limb.twist = 0;
        limb.flat = 1;
        const placed = self.at(&limb, surface);
        const away = if (self.rootOf(&placed)) |root| limb_ik.awayTwist(self.world, self.rest, &placed, root) else 0;
        var twists: [perch_twists.len + 1]f32 = undefined;
        twists[0] = if (@abs(away) >= least_twist) away else 0;
        for (perch_twists, 1..) |degrees, index| twists[index] = std.math.degreesToRadians(degrees);
        var best: EndTurn = .{};
        var least = std.math.inf(f32);
        for ([2]f32{ 1, 0 }) |flat| {
            for (twists) |twist| {
                limb.twist = twist;
                limb.flat = flat;
                const depth = if ((try scanning.fit(&limb, surface, radius)).hit) |hit| hit.depth else 0;
                if (depth < least) {
                    least = depth;
                    best = .{ .twist = twist, .flat = flat };
                }
                if (least == 0) return best;
            }
        }
        return best;
    }

    /// The chain's first joint with the body moved (model space).
    fn rootOf(self: *const Check, limb: *const limb_ik.Limb) ?Vec {
        var buffer: [limb_ik.max_bends + 1]u32 = undefined;
        const joints = limb_ik.chainOf(self.model, limb.end, limb.bends, &buffer) orelse return null;
        return limb_ik.positionOf(self.world[joints[0]]) + self.offset;
    }

    /// The first thing one of `limb`'s bones would pass through, its contact
    /// on `surface` and its end bone turned by `template.twist`, after any
    /// swing of its middle joint (`fit`); null when they clear.
    pub fn blocked(self: *const Check, template: *const limb_ik.Limb, surface: Surface, radius: f32) !?Hit {
        return (try self.fit(template, surface, radius)).hit;
    }

    /// How `limb`'s bones fit with its contact on `surface`, its middle joint
    /// (an elbow, a knee) turned about the line from the chain's first joint
    /// to its end as little as clears what a bone above the end meets: each
    /// way by `turns` steps to half a turn, then halved `turn_halvings` times
    /// toward its own. When no turn clears, the one that goes least deep. Only
    /// a two-bone chain turns.
    pub fn fitTurning(self: *const Check, template: *const limb_ik.Limb, surface: Surface, radius: f32) !Fit {
        const limb = self.at(template, surface);
        var placed: [limb_ik.chain_points]Vec = undefined;
        const points = (try self.place(&limb, &placed)) orelse return .{ .hit = null, .pole = limb.pole };
        const first = self.cast(points, surface.normal, radius) orelse return .{ .hit = null, .pole = limb.pole };
        if (limb.bends != 2 or first.bone >= limb.bends) return .{ .hit = first, .pole = limb.pole };
        const axis = limb_ik.normalized(points[2] - points[0]);
        const side = limb_ik.normalized(reject(points[1] - points[0], axis));
        if (math.length3(side)[0] < 0.5 or math.length3(axis)[0] < 0.5) return .{ .hit = first, .pole = limb.pole };
        var best: Fit = .{ .hit = first, .pole = limb.pole };
        for (1..turns + 1) |step| {
            for ([2]f32{ 1, -1 }) |sign| {
                if (step == turns and sign < 0) continue;
                const angle = sign * @as(f32, @floatFromInt(step)) * std.math.pi / @as(f32, turns);
                const tried = try self.turned(&limb, surface, radius, axis, side, angle);
                if (aboveEndClear(tried, limb.bends)) {
                    // Back toward its own, as far as it still clears.
                    var near = sign * @as(f32, @floatFromInt(step - 1)) * std.math.pi / @as(f32, turns);
                    var far = angle;
                    var found = tried;
                    for (0..turn_halvings) |_| {
                        const middle = (near + far) / 2;
                        const between = try self.turned(&limb, surface, radius, axis, side, middle);
                        if (aboveEndClear(between, limb.bends)) {
                            far = middle;
                            found = between;
                        } else near = middle;
                    }
                    return found;
                }
                if (tried.hit.?.depth < best.hit.?.depth) best = tried;
            }
        }
        return best;
    }

    /// `limb` with its middle joint toward `side` (world, square to `axis`)
    /// turned `angle` radians about `axis`, and what its bones meet.
    fn turned(self: *const Check, limb: *const limb_ik.Limb, surface: Surface, radius: f32, axis: Vec, side: Vec, angle: f32) !Fit {
        var bent = limb.*;
        const direction = side * math.splat3(@cos(angle)) + math.cross3(axis, side) * math.splat3(@sin(angle));
        bent.pole = limb_ik.lanesOf(directionThrough(self.to_model, direction));
        var placed: [limb_ik.chain_points]Vec = undefined;
        const points = (try self.place(&bent, &placed)) orelse return .{ .hit = null, .pole = bent.pole };
        return .{ .hit = self.cast(points, surface.normal, radius), .pole = bent.pole };
    }

    /// Whether `limb`'s bones would pass through something while it fades in
    /// toward `surface` from the clip's pose: its chain at each of
    /// `fade_samples` between the two (an arm raised in the clip swings
    /// forward to a hold below it),
    /// its middle joint turned as it will be there (`fitTurning`).
    pub fn fadeBlocked(self: *const Check, template: *const limb_ik.Limb, surface: Surface, radius: f32) !bool {
        var limb = self.at(template, surface);
        limb.pole = (try self.fitTurning(&limb, surface, radius)).pole;
        var placed: [limb_ik.chain_points]Vec = undefined;
        for (fade_samples) |weight| {
            const points = (try self.placeAt(&limb, weight, &placed)) orelse continue;
            if (self.cast(points, surface.normal, radius) != null) return true;
        }
        return false;
    }

    /// How `limb`'s bones fit with its contact on `surface`: with its own pole
    /// or, when a bone above the end meets something, its middle joint (an
    /// elbow, a knee) swung away from what it met about the line from the
    /// chain's first joint to its end, up to `swings` times. The pole that
    /// fits (or its own, when none does) and what is still in the way.
    pub fn fit(self: *const Check, template: *const limb_ik.Limb, surface: Surface, radius: f32) !Fit {
        var limb = self.at(template, surface);
        const own = limb.pole;
        var tries: usize = 0;
        while (true) : (tries += 1) {
            var placed: [limb_ik.chain_points]Vec = undefined;
            const points = (try self.place(&limb, &placed)) orelse return .{ .hit = null, .pole = own };
            const hit = self.cast(points, surface.normal, radius) orelse return .{ .hit = null, .pole = limb.pole };
            // Only a two-bone chain's middle joint swings, and only away from
            // what a bone above the end met.
            if (limb.bends != 2 or hit.bone >= limb.bends or tries >= swings) return .{ .hit = hit, .pole = own };
            const axis = limb_ik.normalized(points[2] - points[0]);
            const side = limb_ik.normalized(reject(points[1] - points[0], axis));
            const away = limb_ik.normalized(reject(hit.normal, axis));
            if (math.length3(side)[0] < 0.5 or math.length3(away)[0] < 0.5) return .{ .hit = hit, .pole = own };
            const swung = limb_ik.normalized(side + away);
            limb.pole = limb_ik.lanesOf(directionThrough(self.to_model, if (math.length3(swung)[0] > 0.5) swung else away));
        }
    }

    /// `limb`'s chain bent toward its goal: its joints and contact (world), in
    /// `out`.
    fn place(self: *const Check, limb: *const limb_ik.Limb, out: *[limb_ik.chain_points]Vec) !?[]const Vec {
        return self.placeAt(limb, 1, out);
    }

    /// `place` with the chain bent by `weight` of the way from the clip's.
    fn placeAt(self: *const Check, limb: *const limb_ik.Limb, weight: f32, out: *[limb_ik.chain_points]Vec) !?[]const Vec {
        var buffer: [limb_ik.chain_points]Vec = undefined;
        const points = (try limb_ik.chainPoints(self.allocator, self.model, self.pose, self.rest, self.body, self.offset, limb, weight, self.ranges, &buffer)) orelse return null;
        for (points, 0..) |point, index| out[index] = pointThrough(self.to_world, point);
        return out[0..points.len];
    }

    /// The first thing the bones through `points` (`limb_ik.chainPoints`:
    /// joints, the contact, the end bone's top) meet: each joint to the next,
    /// then the end bone to just above the contact, whose surface faces
    /// `surface_normal`, and to its top.
    fn cast(self: *const Check, points: []const Vec, surface_normal: Vec, radius: f32) ?Hit {
        const contact = points[points.len - 2];
        const top = points[points.len - 1];
        const normal = limb_ik.normalized(surface_normal);
        const end = points.len - 3;
        const resting = Resting{ .point = contact, .normal = normal, .within = math.length3(points[end] - contact)[0] + 2 * radius };
        // The bones above the end bone rest on nothing: a forearm lying on
        // the ledge its hand is on is in it by its thickness.
        const unrested = Resting{ .point = contact, .normal = normal, .within = -1 };
        var deepest: ?Hit = null;
        for (0..end) |index| {
            if (self.bone(points[index], points[index + 1], radius, unrested, normal, false)) |found| {
                if (self.keep(&deepest, found, index)) |hit| return hit;
            }
        }
        // The end bone: from its joint down to its contact, and from its joint
        // to its top (a foot as tall as its ankle, its top edge as wide as its
        // sole), each with its sides square to the bone's own up (perched or
        // turned, a foot is not flat to its surface).
        const rise = top - contact;
        const height = math.length3(rise)[0];
        const up = if (height > 1e-3) rise * math.splat3(1 / height) else normal;
        if (self.bone(points[end], contact + up * math.splat3(end_lift), radius, resting, up, true)) |found| {
            if (self.keep(&deepest, found, end)) |hit| return hit;
        }
        if (height > 1e-3) {
            if (self.bone(points[end], top, radius, resting, up, true)) |found| {
                if (self.keep(&deepest, found, end)) |hit| return hit;
            }
        }
        return deepest;
    }

    /// `found`, met by bone `index`: the answer at once (the first hit), or,
    /// when the check scans for the `deepest`, null after keeping it in `kept`
    /// if it is the deepest yet.
    fn keep(self: *const Check, kept: *?Hit, found: Hit, index: usize) ?Hit {
        var hit = found;
        hit.bone = index;
        if (!self.deepest) return hit;
        if (kept.* == null or hit.depth > kept.*.?.depth) kept.* = hit;
        return null;
    }

    /// The point `limb` goes to for `wanted`: it, or its stand-in when it is
    /// blocked (see the file comment), with the end bone's turn that clears
    /// there (`fitting`). `root` is the chain's first joint (world); `radius`
    /// the limb's.
    pub fn clear(self: *const Check, template: *const limb_ik.Limb, wanted: Surface, root: Vec, radius: f32) !Cleared {
        if (try self.fitting(template, wanted, radius)) |fitted| return .{ .surface = wanted, .twist = fitted.twist, .flat = fitted.flat };
        const normal = limb_ik.normalized(wanted.normal);
        const toward = reject(root - wanted.point, normal);
        const span = math.length3(toward)[0];
        if (!(span > 0.01)) return blockedAt(wanted, false, try self.leastDeep(template, wanted, radius));
        const direction = toward * math.splat3(1 / span);
        // Where the surface ends toward the root (its edge), or the root's foot.
        var on: f32 = 0;
        if (self.surfaceAt(wanted, direction, span) != null) {
            on = span;
        } else {
            var off = span;
            for (0..halvings) |_| {
                const middle = (on + off) / 2;
                if (self.surfaceAt(wanted, direction, middle) != null) on = middle else off = middle;
            }
        }
        const edge = self.surfaceAt(wanted, direction, on) orelse return blockedAt(wanted, false, try self.leastDeep(template, wanted, radius));
        // Nothing on it clears: the edge, the least of it.
        const at_edge = (try self.fitting(template, edge, radius)) orelse return blockedAt(edge, true, try self.leastDeep(template, edge, radius));
        var near: f32 = 0;
        var far = on;
        var best: Cleared = .{ .surface = edge, .stand_in = true, .blocked = true, .twist = at_edge.twist, .flat = at_edge.flat };
        for (0..halvings) |_| {
            const middle = (near + far) / 2;
            const there = self.surfaceAt(wanted, direction, middle) orelse {
                near = middle;
                continue;
            };
            if (try self.fitting(template, there, radius)) |fitted| {
                far = middle;
                best = .{ .surface = there, .stand_in = true, .blocked = true, .twist = fitted.twist, .flat = fitted.flat };
            } else near = middle;
        }
        return best;
    }

    /// `surface`'s point moved out of whatever a bone would pass through,
    /// along the normal of what it meets, at most `pushes` times.
    pub fn push(self: *const Check, template: *const limb_ik.Limb, surface: Surface, radius: f32) !Vec {
        var flying = self.*;
        flying.strict = true;
        var point = surface.point;
        for (0..pushes) |_| {
            const hit = (try flying.blocked(template, .{ .point = point, .normal = surface.normal }, radius)) orelse break;
            point += hit.normal * math.splat3(hit.depth + @max(0, radius - hit.off_centre) + push_margin);
        }
        return point;
    }

    /// The point of the surface of `wanted` (the same surface: its normal
    /// within 25°) `distance` along `direction`, found by a ray along its
    /// normal; null past its edge.
    fn surfaceAt(self: *const Check, wanted: Surface, direction: Vec, distance: f32) ?Surface {
        const normal = limb_ik.normalized(wanted.normal);
        const probe = wanted.point + direction * math.splat3(distance);
        const lift = room(self.ray, probe, normal, probe_lift);
        const hit = self.ray.cast(self.ray.ctx, probe + normal * math.splat3(lift), -normal, lift + probe_lift) orelse return null;
        var found = limb_ik.normalized(hit.normal);
        if (math.dot3(found, normal)[0] < 0) found = -found;
        if (math.dot3(found, normal)[0] < 0.9) return null;
        return .{ .point = hit.point, .normal = found };
    }

    /// A bone from `from` to `to`: its centre line, and with a `radius` eight
    /// lines that far around it (its sides and between them), the first side
    /// toward `facing`, each reached from the centre first (a ray sees only
    /// what it crosses: a side line wholly inside the rock is not clear). The
    /// end bone (`end`): its centre line and the two lines across `facing`
    /// (`cast` gives it a second bone, to its top).
    fn bone(self: *const Check, from: Vec, to: Vec, radius: f32, resting: Resting, facing: Vec, end: bool) ?Hit {
        var deepest: ?Hit = null;
        if (self.line(from, to, resting)) |hit| {
            if (self.keep(&deepest, hit, hit.bone)) |first| return first;
        }
        if (!(radius > 0)) return deepest;
        const along = to - from;
        const length = math.length3(along)[0];
        if (!(length > 1e-5)) return deepest;
        const direction = along * math.splat3(1 / length);
        // The sides: toward `facing` and across it.
        var side = limb_ik.normalized(reject(facing, direction));
        if (math.length3(side)[0] < 0.5) side = limb_ik.normalized(reject(math.vec3(0, 1, 0), direction));
        if (math.length3(side)[0] < 0.5) side = limb_ik.normalized(reject(math.vec3(1, 0, 0), direction));
        const across = limb_ik.normalized(math.cross3(direction, side));
        const half = math.splat3(std.math.sqrt1_2);
        const ways = [_]Vec{ across, -across, side, -side, (side + across) * half, (side - across) * half, (across - side) * half, -(side + across) * half };
        for (ways[0..if (end) 2 else ways.len]) |way| {
            const offset = way * math.splat3(radius);
            for ([2][2]Vec{ .{ from, from + offset }, .{ from + offset, to + offset } }) |segment| {
                if (self.line(segment[0], segment[1], resting)) |found| {
                    var hit = found;
                    hit.off_centre = radius;
                    if (self.keep(&deepest, hit, hit.bone)) |first| return first;
                }
            }
        }
        return deepest;
    }

    /// The first surface the segment `from`-`to` meets and goes more than
    /// `touch` past, other than the one `resting` describes; its normal faces
    /// `from`, which is clear of it (a bone's joint, or a side line's start
    /// that its spoke reached). `depth` is how far `to` lies past it.
    fn line(self: *const Check, from: Vec, to: Vec, resting: Resting) ?Hit {
        var start = from;
        for (0..4) |_| {
            const along = to - start;
            const length = math.length3(along)[0];
            if (!(length > 1e-5)) return null;
            const direction = along * math.splat3(1 / length);
            const hit = self.ray.cast(self.ray.ctx, start, direction, length) orelse return null;
            var normal = limb_ik.normalized(hit.normal);
            if (math.dot3(normal, from - hit.point)[0] < 0) normal = -normal;
            const depth = @max(0, math.dot3(hit.point - to, normal)[0]);
            const touching = if (self.strict) depth <= 0 else depth <= touch;
            if (touching or resting.holds(hit.point, normal)) {
                start = hit.point + direction * math.splat3(1e-3);
                continue;
            }
            return .{ .point = hit.point, .normal = normal, .depth = depth };
        }
        return null;
    }
};

/// The surface a contact lies on, near it: not in a bone's way.
const Resting = struct {
    point: Vec,
    normal: Vec,
    /// How far from the contact it counts (the end bone's length and the
    /// bones' thickness).
    within: f32,

    fn holds(self: Resting, point: Vec, normal: Vec) bool {
        if (math.dot3(normal, self.normal)[0] < 0.9) return false;
        if (@abs(math.dot3(point - self.point, self.normal)[0]) > same_surface) return false;
        return math.length3(point - self.point)[0] <= self.within;
    }
};

/// How far above `point` along `normal` a ray may start and still be on the
/// near side of everything there: half the way to the first thing above, at
/// most `most` (a hold whose top tilts toward a wall has the wall close
/// above it).
pub fn room(ray: system.Raycast, point: Vec, normal: Vec, most: f32) f32 {
    const above = ray.cast(ray.ctx, point + normal * math.splat3(1e-3), normal, 2 * most) orelse return most;
    return @min(most, math.length3(above.point - point)[0] / 2);
}

/// The point a limb goes to when nothing clears: `surface`, with the end
/// bone's turn that goes least deep.
fn blockedAt(surface: Surface, stand_in: bool, turn: EndTurn) Cleared {
    return .{ .surface = surface, .stand_in = stand_in, .blocked = true, .twist = turn.twist, .flat = turn.flat };
}

/// Whether the bones above the end clear in `fitted`: what turning the
/// middle joint can do (the end bone's own hit stays for its caller).
fn aboveEndClear(fitted: Fit, bends: u32) bool {
    const hit = fitted.hit orelse return true;
    return hit.bone >= bends;
}

/// Whether twist `first` is nearer `way` than `second` (`std.mem.sort`).
fn nearerTwist(way: f32, first: f32, second: f32) bool {
    return @abs(first - way) < @abs(second - way);
}

/// `value` without its part along the unit `axis`.
fn reject(value: Vec, axis: Vec) Vec {
    return value - axis * math.splat3(math.dot3(value, axis)[0]);
}

fn pointThrough(matrix: Mat, point: Vec) Vec {
    const moved = math.mul(math.vec4(point[0], point[1], point[2], 1), matrix);
    return math.vec3(moved[0], moved[1], moved[2]);
}

fn directionThrough(matrix: Mat, direction: Vec) Vec {
    const moved = math.mul(math.vec4(direction[0], direction[1], direction[2], 0), matrix);
    return limb_ik.normalized(math.vec3(moved[0], moved[1], moved[2]));
}

test {
    _ = @import("limb_ik_clear_tests.zig");
}
