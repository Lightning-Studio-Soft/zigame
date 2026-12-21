//! Limb IK in the tick (docs/RENDERING.md → "Animation" → "Limb IK"): where
//! each limb of a `LimbIk` goes, whether it holds or steps, how far the body
//! follows, how far each finger closes, and what that measured.
//!
//! Each tick, for a character with a `LimbIk`:
//!
//! 1. the clip's pose with its layers is evaluated (no IK: what the limbs
//!    bend from), in the model library's scratch;
//! 2. each limb's **desired** point: `reach`'s target, or the surface `find`'s
//!    ray hits; none for `free`;
//! 3. **holding and stepping**: a planted limb keeps its world point until
//!    the desired one is `step` away or the point is out of reach, then steps
//!    there over `step_time`, lifted `step_height` off the surface in an arc;
//!    a limb that is not planted goes to the desired point (a far one by a
//!    step too) and plants when its contact is within a centimetre of it;
//! 4. the **body** moves toward what the limbs cannot reach, within
//!    `body_reach`, at `body_speed`;
//! 5. the solve is applied to the pose to **measure** it: each contact's
//!    distance from its goal and from the surface, how far a planted one
//!    drifted since the last tick, the palm's angle to the surface; and each
//!    finger closes, a ray along each of its bones, until one touches;
//! 6. the goals, in the model's space, are left beside the entity
//!    (`limb_ik.Solve`, a hidden side table) for every reader of the pose.
//!
//! Every ray goes through the animation hooks' `raycast` (the physics world,
//! never a character). No hook: `reach` and planting still work, `find` finds
//! nothing and fingers take their `grip`.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const gltf = @import("../assets/gltf.zig");
const library_mod = @import("library.zig");
const layers_mod = @import("layers.zig");
const limb_ik = @import("limb_ik.zig");
const look_at = @import("look_at.zig");
const root_motion = @import("root_motion.zig");
const system = @import("system.zig");
const limb_component = @import("../components/limb_ik.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;
const Mat = math.Mat;
const LimbIk = limb_component.LimbIk;
const Limb = limb_component.Limb;

/// A contact within this of its goal has arrived (and plants), metres.
pub const plant_gap: f32 = 0.01;
/// How far past the end of a finger bone its ray reaches: the finger's
/// thickness, metres.
pub const finger_reach: f32 = 0.01;
/// Halvings of a finger's search for the angle where it touches.
pub const finger_halvings = 7;
/// How far `find` reaches past its target when it casts from the limb, metres.
pub const find_beyond: f32 = 0.25;
/// A free limb whose point is farther than this from where it is steps there
/// (an arc over `step_time`) rather than jump; closer, it follows, metres.
pub const step_beyond: f32 = 0.02;

/// A point on a surface (world).
const Surface = struct { point: Vec, normal: Vec };

fn pointThrough(matrix: Mat, point: Vec) Vec {
    const moved = math.mul(math.vec4(point[0], point[1], point[2], 1), matrix);
    return math.vec3(moved[0], moved[1], moved[2]);
}

fn directionThrough(matrix: Mat, direction: Vec) Vec {
    const moved = math.mul(math.vec4(direction[0], direction[1], direction[2], 0), matrix);
    return limb_ik.normalized(math.vec3(moved[0], moved[1], moved[2]));
}

/// `now` toward `wanted` by `dt` of a `fade` that takes a whole 0 to 1.
fn approach(now: f32, wanted: f32, dt: f32, fade: f32) f32 {
    if (!(fade > 0)) return wanted;
    const step = dt / fade;
    return if (now < wanted) @min(wanted, now + step) else @max(wanted, now - step);
}

/// One tick of `entity`'s limbs (see the file comment). Nothing without the
/// model library.
pub fn update(world: *World, entity: Entity, entry: *const library_mod.Entry, hooks: system.Hooks, dt: f32) void {
    const ik = world.getComponentMut(entity, LimbIk) orelse return;
    const library = hooks.library orelse return;
    const scratch = library.frameAllocator();
    var solve = limb_ik.Solve{};
    defer world.setComponent(entity, limb_ik.Solve, solve) catch {};
    for (ik.listMut()) |*limb| clearMeasures(limb);
    if (!ik.enabled) {
        for (ik.listMut()) |*limb| limb.contact_held = false;
        return;
    }
    const model = &entry.model;

    var plan = layers_mod.clipPlanOf(scratch, world, entity, model) orelse layers_mod.Plan{ .base = .{} };
    var pose = layers_mod.evaluate(scratch, model, &plan) catch return;
    const clip_world = limb_ik.worldOf(scratch, model, &pose) catch return;
    const rest = limb_ik.restWorld(scratch, model) catch return;
    const to_world = math.mul(entry.import_root, world_matrices.worldOf(world, entity));
    const to_model = zm.inverse(to_world);
    const scale = math.length3(to_world[0])[0];
    if (!(scale > 1e-9)) return;

    var lengths: [limb_ik.max_limbs]f32 = @splat(0);
    var desired: [limb_ik.max_limbs]?Surface = @splat(null);
    const rows = ik.listMut();
    solve.count = @intCast(rows.len);
    for (rows, 0..) |*limb, index| {
        const end = limb_ik.nodeNamed(model, limb.getBone()) orelse {
            limb.missing = true;
            continue;
        };
        var buffer: [limb_ik.max_bends + 1]u32 = undefined;
        const joints = limb_ik.chainOf(model, end, limb.bends, &buffer) orelse {
            limb.missing = true;
            continue;
        };
        var length: f32 = 0;
        for (joints[1..], joints[0 .. joints.len - 1]) |joint, above| length += math.length3(limb_ik.positionOf(clip_world[joint]) - limb_ik.positionOf(clip_world[above]))[0];
        lengths[index] = length;
        const root = pointThrough(to_world, limb_ik.positionOf(clip_world[joints[0]]));
        const reach_world = (length + ik.body_reach / scale) * scale;
        desired[index] = desiredOf(limb, root, hooks.raycast);
        limb.found = limb.mode == .find and desired[index] != null;
        advanceContact(limb, desired[index], root, reach_world, dt);

        const holds = limb.planted or limb.stepping() or desired[index] != null;
        limb.shown = approach(limb.shown, if (holds) std.math.clamp(limb.weight, 0, 1) else 0, dt, limb.fade);
        var goal = limb_ik.Limb{
            .end = end,
            .bends = limb.bends,
            .goal = limb_ik.lanesOf(pointThrough(to_model, limb.goal)),
            .normal = limb_ik.lanesOf(directionThrough(to_model, limb.goal_normal)),
            .sole = limb_ik.lanesOf(limb_ik.normalized(limb.sole)),
            .pad = limb_ik.lanesOf(limb.pad),
            .pole = limb_ik.lanesOf(limb.pole),
            .weight = limb.shown,
            .turn = std.math.degreesToRadians(limb.turn),
            .bend = std.math.degreesToRadians(limb.bend),
        };
        var names = limb_component.FingerNames.init(limb.getFingers());
        var finger: usize = 0;
        while (names.next()) |name| {
            if (finger >= limb_ik.max_fingers) break;
            goal.fingers[finger] = limb_ik.nodeNamed(model, name) orelse limb_ik.no_node;
            finger += 1;
        }
        solve.limbs[index] = goal;
    }

    moveBody(ik, &solve, model, clip_world, rest, &lengths, scale, dt);
    lookOf(world, ik, &solve, model, to_model);

    // Measure the solve, and close the fingers on what they find.
    var solved = pose.clone(scratch) catch return;
    limb_ik.apply(scratch, model, &solved, &solve) catch return;
    const solved_world = limb_ik.worldOf(scratch, model, &solved) catch return;
    for (rows, 0..) |*limb, index| {
        const goal = &solve.limbs[index];
        const measured = if (goal.end == limb_ik.no_node or !(goal.weight > 0)) null else limb_ik.contactOf(model, solved_world, rest, goal);
        const contact = measured orelse {
            limb.contact_held = false;
            continue;
        };
        measure(limb, contact, to_world, hooks.raycast);
        limb.reach_ratio = reachRatio(goal, model, clip_world, rest, &solve, lengths[index]);
        closeFingers(limb, goal, model, &solved, solved_world, rest, to_world, hooks.raycast);
        if (!limb.planted and !limb.stepping() and limb.plant and desired[index] != null and limb.gap < plant_gap) {
            limb.planted = true;
        }
    }
}

fn clearMeasures(limb: *Limb) void {
    limb.reach_ratio = 0;
    limb.gap = 0;
    limb.drift = 0;
    limb.palm = -1;
    limb.surface = std.math.nan(f32);
    limb.touching = 0;
    limb.found = false;
    limb.missing = false;
}

/// Where `limb` wants to be this tick, or null.
fn desiredOf(limb: *const Limb, root: Vec, raycast: ?system.Raycast) ?Surface {
    switch (limb.mode) {
        .free => return null,
        .reach => return .{ .point = math.vec3(limb.target[0], limb.target[1], limb.target[2]), .normal = limb_ik.normalized(limb.normal) },
        .find => {
            const ray = raycast orelse return null;
            const target = math.vec3(limb.target[0], limb.target[1], limb.target[2]);
            const along = math.vec3(limb.cast[0], limb.cast[1], limb.cast[2]);
            const span = math.length3(along)[0];
            var direction = if (span > 1e-6) along * math.splat3(1 / span) else math.vec3_zero;
            const hit = if (span > 1e-6)
                ray.cast(ray.ctx, target - along * math.splat3(0.5), direction, span)
            else blk: {
                const toward = target - root;
                const distance = math.length3(toward)[0];
                if (!(distance > 1e-6)) return null;
                direction = toward * math.splat3(1 / distance);
                break :blk ray.cast(ray.ctx, root, direction, distance + find_beyond);
            };
            const found = hit orelse return null;
            // What a limb touches faces the limb: a ray that met a face from
            // behind (a physics mesh reports the face's own normal) turns it.
            var normal = limb_ik.normalized(found.normal);
            if (math.dot3(normal, direction)[0] > 0) normal = -normal;
            return .{ .point = math.vec3(found.point[0], found.point[1], found.point[2]), .normal = normal };
        },
    }
}

/// Planted, stepping or going: where the limb's goal is this tick.
fn advanceContact(limb: *Limb, desired: ?Surface, root: Vec, reach: f32, dt: f32) void {
    if (limb.planted) {
        const out_of_reach = math.length3(limb.goal - root)[0] > reach;
        if (desired) |there| {
            // Pulled `step` from where it wants to be, or out of reach with
            // somewhere else to be: a step. Out of reach of the very point it
            // wants, it holds on as far as it reaches.
            const pulled = math.length3(limb.goal - there.point)[0];
            if (pulled > limb.step or (out_of_reach and pulled > plant_gap)) startStep(limb);
        } else if (out_of_reach) {
            // Nowhere to step to: it lets go where it was.
            limb.planted = false;
        }
        if (limb.planted) return;
    }
    if (limb.stepping()) {
        const there = desired orelse {
            // What it stepped toward is gone: it stops where it is.
            limb.step_left = 0;
            return;
        };
        limb.step_left = @max(0, limb.step_left - dt);
        if (limb.step_left == 0 or !(limb.step_time > 0)) {
            limb.goal = there.point;
            limb.goal_normal = there.normal;
            limb.step_left = 0;
            if (limb.plant) limb.planted = true;
            return;
        }
        const progress = 1 - limb.step_left / limb.step_time;
        const eased = progress * progress * (3 - 2 * progress);
        var normal = limb_ik.normalized(math.lerp(limb.step_from_normal, there.normal, eased));
        if (math.length3(normal)[0] < 0.5) normal = math.vec3(0, 1, 0);
        const lift = limb.step_height * @sin(std.math.pi * progress);
        limb.goal = math.lerp(limb.step_from, there.point, eased) + normal * math.splat3(lift);
        limb.goal_normal = normal;
        return;
    }
    const there = desired orelse return;
    // Far from where it was reaching, with the IK showing: a step, not a jump.
    if (limb.shown > 0 and math.length3(limb.goal - there.point)[0] > step_beyond) {
        startStep(limb);
        advanceContact(limb, desired, root, reach, dt);
        return;
    }
    limb.goal = there.point;
    limb.goal_normal = there.normal;
}

fn startStep(limb: *Limb) void {
    limb.planted = false;
    limb.contact_held = false;
    limb.step_from = limb.goal;
    limb.step_from_normal = limb.goal_normal;
    limb.step_left = @max(limb.step_time, 1e-6);
}

/// The body toward what the limbs cannot reach: from where the clip has it,
/// the average of how far each limb is short, a few times over, within
/// `body_reach`; the state `offset` moves there at `body_speed`.
fn moveBody(ik: *LimbIk, solve: *limb_ik.Solve, model: *const gltf.Model, clip_world: []const Mat, rest: []const Mat, lengths: *const [limb_ik.max_limbs]f32, scale: f32, dt: f32) void {
    const body = if (ik.body_len > 0) limb_ik.nodeNamed(model, ik.getBody()) else root_motion.rootJoint(model);
    const bone = body orelse return;
    solve.body = bone;
    const limit = ik.body_reach / scale;
    var wanted = math.vec3_zero;
    for (0..4) |_| {
        var short = math.vec3_zero;
        var count: f32 = 0;
        for (solve.list(), 0..) |*limb, index| {
            if (!(limb.weight > 0)) continue;
            var buffer: [limb_ik.max_bends + 1]u32 = undefined;
            const joints = limb_ik.chainOf(model, limb.end, limb.bends, &buffer) orelse continue;
            const toward = limb_ik.endTarget(clip_world, rest, limb).origin - (limb_ik.positionOf(clip_world[joints[0]]) + wanted);
            const excess = math.length3(toward)[0] - lengths[index] * 0.995;
            if (!(excess > 0)) continue;
            short += limb_ik.normalized(toward) * math.splat3(excess * limb.weight);
            count += limb.weight;
        }
        if (!(count > 0)) break;
        wanted += short * math.splat3(1 / count);
        const length = math.length3(wanted)[0];
        if (length > limit) wanted = wanted * math.splat3(limit / length);
    }
    const now = math.vec3(ik.offset[0], ik.offset[1], ik.offset[2]);
    const gap = wanted - now;
    const distance = math.length3(gap)[0];
    const most = ik.body_speed / scale * dt;
    ik.offset = if (distance > most and distance > 0) now + gap * math.splat3(most / distance) else wanted;
    solve.offset = limb_ik.lanesOf(ik.offset);
}

/// The look's bones and point, into the solve.
fn lookOf(world: *const World, ik: *const LimbIk, solve: *limb_ik.Solve, model: *const gltf.Model, to_model: Mat) void {
    if (!(ik.look_weight > 0) or ik.look_bones_len == 0) return;
    var names = limb_component.LookBones.init(ik.getLookBones());
    var look = look_at.Look{ .weight = std.math.clamp(ik.look_weight, 0, 1) };
    while (names.next()) |named| {
        if (look.count >= look_at.max_bones) break;
        const bone = limb_ik.nodeNamed(model, named.name) orelse continue;
        look.bones[look.count] = bone;
        look.limits[look.count] = std.math.degreesToRadians(named.degrees);
        look.count += 1;
    }
    var target = math.vec3(ik.look_target[0], ik.look_target[1], ik.look_target[2]);
    if (ik.look_entity != @import("../ecs/sparse_set.zig").null_entity and world.isAlive(ik.look_entity)) {
        target = limb_ik.positionOf(world_matrices.worldOf(world, ik.look_entity));
    }
    look.target = limb_ik.lanesOf(pointThrough(to_model, target));
    solve.look = look;
}

/// How far the end bone must go from the chain's first joint (the body
/// moved), over the chain's length: past 1, it cannot reach.
fn reachRatio(goal: *const limb_ik.Limb, model: *const gltf.Model, clip_world: []const Mat, rest: []const Mat, solve: *const limb_ik.Solve, length: f32) f32 {
    if (!(length > 0)) return 0;
    var buffer: [limb_ik.max_bends + 1]u32 = undefined;
    const joints = limb_ik.chainOf(model, goal.end, goal.bends, &buffer) orelse return 0;
    const root = limb_ik.positionOf(clip_world[joints[0]]) + limb_ik.vec(solve.offset);
    return math.length3(limb_ik.endTarget(clip_world, rest, goal).origin - root)[0] / length;
}

/// What the solved pose says about one limb.
fn measure(limb: *Limb, contact: limb_ik.Contact, to_world: Mat, raycast: ?system.Raycast) void {
    const point = pointThrough(to_world, contact.point);
    const sole = directionThrough(to_world, contact.sole);
    limb.drift = if (limb.planted and limb.contact_held) math.length3(point - limb.contact)[0] else 0;
    limb.contact = point;
    limb.has_contact = true;
    limb.contact_held = limb.planted;
    limb.gap = math.length3(point - limb.goal)[0];
    const normal = limb_ik.normalized(limb.goal_normal);
    if (math.length3(normal)[0] < 0.5) return;
    limb.palm = std.math.radiansToDegrees(limb_ik.angleBetween(sole, -normal));
    const ray = raycast orelse return;
    const hit = ray.cast(ray.ctx, point + normal * math.splat3(0.1), -normal, 0.2) orelse return;
    limb.surface = math.dot3(point - hit.point, normal)[0];
}

/// Each finger of `limb` closed until one of its bones' rays meets something
/// (searching up to `curl`), or to `grip` when nothing is there to touch.
fn closeFingers(limb: *Limb, goal: *limb_ik.Limb, model: *const gltf.Model, pose: *const limb_ik_pose.Pose, world: []const Mat, rest: []const Mat, to_world: Mat, raycast: ?system.Raycast) void {
    const most = std.math.degreesToRadians(limb.curl);
    const grip = std.math.degreesToRadians(limb.grip);
    const sole = limb_ik.vec(goal.sole);
    const on_surface = limb.planted and goal.turnsToSurface();
    for (&goal.fingers, &goal.curls) |finger, *curl| {
        if (finger == limb_ik.no_node) continue;
        const ray = raycast orelse {
            curl.* = grip;
            continue;
        };
        const probe = Probe{ .model = model, .pose = pose, .world = world, .rest = rest, .root = finger, .sole = sole, .to_world = to_world, .ray = ray };
        if (!on_surface or !probe.touches(most)) {
            curl.* = grip;
            continue;
        }
        limb.touching += 1;
        if (probe.touches(0)) {
            curl.* = 0;
            continue;
        }
        var open: f32 = 0;
        var shut: f32 = most;
        for (0..finger_halvings) |_| {
            const middle = (open + shut) / 2;
            if (probe.touches(middle)) shut = middle else open = middle;
        }
        curl.* = open;
    }
}

const limb_ik_pose = @import("pose.zig");

/// One finger at a trial angle, its bones as rays.
const Probe = struct {
    model: *const gltf.Model,
    pose: *const limb_ik_pose.Pose,
    world: []const Mat,
    rest: []const Mat,
    root: u32,
    sole: Vec,
    to_world: Mat,
    ray: system.Raycast,

    fn touches(self: *const Probe, angle: f32) bool {
        var points: [limb_ik.max_finger_joints + 1]Vec = undefined;
        const joints = limb_ik.fingerPoints(self.model, self.pose, self.world, self.rest, self.root, self.sole, angle, &points);
        if (joints.len < 2) return false;
        var from = pointThrough(self.to_world, joints[0]);
        for (joints[1..]) |next| {
            const to = pointThrough(self.to_world, next);
            const along = to - from;
            const length = math.length3(along)[0];
            if (length > 1e-6) {
                if (self.ray.cast(self.ray.ctx, from, along * math.splat3(1 / length), length + finger_reach) != null) return true;
            }
            from = to;
        }
        return false;
    }
};

test {
    _ = @import("limb_ik_tick_tests.zig");
    // The gate: the climb up the mesh cliff (docs/RENDERING.md → "Limb IK").
    _ = @import("climb_tests.zig");
}
