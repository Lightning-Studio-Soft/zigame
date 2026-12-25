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
//!    there over `step_time`, lifted `step_height` off the surface in an arc
//!    (a `find` one with nothing under it any more, nor where it looks, lets go);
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
const limb_chain = @import("limb_chain.zig");
const limb_match = @import("limb_match.zig");
const look_at = @import("look_at.zig");
const root_motion = @import("root_motion.zig");
const system = @import("system.zig");
const limb_component = @import("../components/limb_ik.zig");
const clear_mod = @import("limb_ik_clear.zig");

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
/// How far along its chain a limb's first step starts from where the clip
/// holds its contact (`approachClear`).
pub const approach_from: f32 = 0.9;

/// A point on a surface (world).
const Surface = clear_mod.Surface;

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
        limb_match.follow(scratch, world, entity, &entry.model, &solve, null, dt);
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
    // Where each limb's contact goes this tick, for the turn of its middle
    // joint once the body has moved.
    var fitted: [limb_ik.max_limbs]?Surface = @splat(null);
    const rows = ik.listMut();
    solve.count = @intCast(rows.len);
    const ranges = rangesFor(world, entity, library, rows);
    if (ranges) |known| solve.ranges = known.digest;
    // Clearance (`limb_ik_clear.zig`): against the world's surfaces, the body
    // where the last tick left it.
    const check: ?clear_mod.Check = if (hooks.raycast) |ray| .{
        .allocator = scratch,
        .model = model,
        .pose = &pose,
        .world = clip_world,
        .rest = rest,
        .body = bodyBone(ik, model) orelse limb_ik.no_node,
        .offset = math.vec3(ik.offset[0], ik.offset[1], ik.offset[2]),
        .to_world = to_world,
        .to_model = to_model,
        .ray = ray,
        .ranges = ranges,
    } else null;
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
        var goal = solverLimb(limb, end, ranges != null);
        const wanted = desiredOf(limb, root, hooks.raycast);
        limb.found = limb.mode == .find and wanted != null;
        // Where it can go without a bone through something, and whether where
        // it holds still clears (`limb_ik_clear.zig`).
        var clearing: Clearing = .{ .cleared = if (wanted) |there| .{ .surface = there } else null };
        if (check) |*clearance| {
            const body_root = pointThrough(to_world, limb_ik.positionOf(clip_world[joints[0]]) + clearance.offset);
            clearing = clearingOf(clearance, limb, &goal, wanted, body_root) catch clearing;
        }
        if (clearing.cleared) |cleared| limb.blocked = cleared.blocked;
        desired[index] = if (clearing.cleared) |cleared| cleared.surface else null;
        if (check) |*clearance| {
            if (clearing.cleared) |cleared| approachClear(clearance, limb, &goal, cleared.surface, model, clip_world, rest, to_world);
        }
        const turn = advanceContact(limb, clearing.cleared, clearing.held_blocked, root, reach_world, dt);
        goal.twist = turn.twist;
        goal.flat = turn.flat;

        const holds = limb.planted or limb.stepping() or desired[index] != null;
        limb.shown = approach(limb.shown, if (holds) std.math.clamp(limb.weight, 0, 1) else 0, dt, limb.fade);
        var point = limb.goal;
        if (check) |*clearance| {
            // A limb on its way (a step) keeps its bones out of what lies
            // between: this tick's point is pushed out of it.
            if (limb.stepping()) {
                point = clearance.push(&goal, .{ .point = limb.goal, .normal = limb.goal_normal }, limb.radius) catch limb.goal;
                limb.pushed = math.length3(point - limb.goal)[0];
            }
        }
        fitted[index] = if (holds) .{ .point = point, .normal = limb.goal_normal } else null;
        goal.goal = limb_ik.lanesOf(pointThrough(to_model, point));
        goal.normal = limb_ik.lanesOf(directionThrough(to_model, limb.goal_normal));
        goal.weight = limb.shown;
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
    // The elbows and knees turned clear of what they would meet, the body
    // where it is now.
    if (check) |clearance| {
        var moved = clearance;
        moved.offset = limb_ik.vec(solve.offset);
        for (rows, 0..) |*limb, index| {
            const there = fitted[index] orelse continue;
            if (moved.fitTurning(&solve.limbs[index], there, limb.radius)) |fit| solve.limbs[index].pole = fit.pole else |_| {}
        }
    }
    lookOf(world, ik, &solve, model, to_model);

    // Measure the solve, and close the fingers on what they find.
    var solved = pose.clone(scratch) catch return;
    limb_ik.applyWithin(scratch, model, &solved, &solve, ranges) catch return;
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
    limb_match.follow(scratch, world, entity, model, &solve, ranges, dt);
}

/// `limb` as the solver takes it, its goal still to be said; `within`, that
/// the joints of the character's body are known.
pub fn solverLimb(limb: *const Limb, end: u32, within: bool) limb_ik.Limb {
    return .{
        .end = end,
        .bends = limb.bends,
        .sole = limb_ik.lanesOf(limb_ik.normalized(limb.sole)),
        .pad = limb_ik.lanesOf(limb.pad),
        .pole = limb_ik.lanesOf(limb.pole),
        .turn = std.math.degreesToRadians(limb.turn),
        .bend = std.math.degreesToRadians(limb.bend),
        .twist = std.math.degreesToRadians(limb.twist),
        .flat = 1 - limb.perch,
        .limits = @intFromBool(limb.limits and within),
    };
}

/// The joints of the character's body, left beside it for every reader of its
/// pose, when one of its limbs keeps within them; null when none does.
fn rangesFor(world: *World, entity: Entity, library: *library_mod.Library, rows: []const Limb) ?*const limb_chain.Ranges {
    const asked = for (rows) |*limb| {
        if (limb.limits and limb.bends > 2) break true;
    } else false;
    if (!asked) {
        if (world.hasComponent(entity, limb_chain.Ranges)) world.removeComponent(entity, limb_chain.Ranges);
        return null;
    }
    const mesh = world.getComponent(entity, components.MeshRenderer) orelse return null;
    const file = if (world.getComponent(entity, components.Ragdoll)) |ragdoll| ragdoll.getBody() else "";
    const body = library.body(mesh.getMesh(), file) orelse return null;
    world.setComponent(entity, limb_chain.Ranges, limb_chain.rangesOf(&body.plan, body.import_root)) catch return null;
    return world.getComponent(entity, limb_chain.Ranges);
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
    limb.blocked = false;
    limb.pushed = 0;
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

/// A limb that starts to reach from the clip's pose (nothing of the IK shows
/// yet), whose bones would pass through something as it fades in toward
/// `there`: it steps there from just inside where the clip holds its contact
/// (`approach_from`), so its way is a step's, pushed clear.
fn approachClear(check: *const clear_mod.Check, limb: *Limb, template: *const limb_ik.Limb, there: Surface, model: *const gltf.Model, clip_world: []const Mat, rest: []const Mat, to_world: Mat) void {
    if (limb.planted or limb.stepping() or limb.shown > 0) return;
    if (!(check.fadeBlocked(template, there, limb.radius) catch false)) return;
    const held = limb_ik.contactOf(model, clip_world, rest, template) orelse return;
    // A little inside the clip's reach, its arm or leg not quite straight:
    // a step from full stretch would pull the body after it.
    const from = held.root + (held.point - held.root) * math.splat3(approach_from);
    limb.goal = pointThrough(to_world, from + check.offset);
    limb.goal_normal = there.normal;
    startStep(limb);
}

/// What clearance says of one limb this tick: where it can go, and whether
/// where it holds no longer clears.
const Clearing = struct { cleared: ?clear_mod.Cleared = null, held_blocked: bool = false };

/// The `Clearing` of `limb`, which wants `wanted` (world); `root` is its
/// chain's first joint with the body moved. A planted limb checks only where
/// it holds and where it wants to be; the search for a stand-in runs when
/// one of those is blocked.
fn clearingOf(check: *const clear_mod.Check, limb: *const Limb, template: *const limb_ik.Limb, wanted: ?Surface, root: Vec) !Clearing {
    const want = wanted orelse return .{};
    const held: Surface = .{ .point = limb.goal, .normal = limb.goal_normal };
    const holding = limb.planted and !limb.stepping();
    if (holding and limb.stand_in) {
        // Held at a stand-in: back onto the wanted point once it clears by a
        // margin; held while the stand-in clears.
        if (try check.fitting(template, want, limb.radius + clear_mod.leave_margin)) |fitted| return .{ .cleared = .{ .surface = want, .twist = fitted.twist, .flat = fitted.flat } };
        if ((try check.fitTurning(template, held, limb.radius)).hit == null) return .{ .cleared = .{ .surface = held, .stand_in = true, .blocked = true, .twist = template.twist, .flat = template.flat } };
        return .{ .cleared = try check.clear(template, want, root, limb.radius), .held_blocked = true };
    }
    if (holding and math.length3(limb.goal - want.point)[0] < plant_gap) {
        if ((try check.fitTurning(template, want, limb.radius)).hit == null) return .{ .cleared = .{ .surface = want, .twist = template.twist, .flat = template.flat } };
        return .{ .cleared = try check.clear(template, want, root, limb.radius), .held_blocked = true };
    }
    const cleared = try check.clear(template, want, root, limb.radius);
    const held_blocked = holding and (try check.fitTurning(template, held, limb.radius)).hit != null;
    return .{ .cleared = cleared, .held_blocked = held_blocked };
}

/// The end bone's turn this tick beyond facing the surface: its twist about
/// the normal (radians) and how flat it lies (`limb_ik.Limb.flat`).
const EndTurn = clear_mod.EndTurn;

/// Planted, stepping or going: where the limb's goal is this tick, and the
/// end bone's turn this tick. `cleared` is where it can go (a `stand_in` when
/// what it wants is blocked); `held_blocked`, that a bone would pass through
/// something where it holds.
fn advanceContact(limb: *Limb, cleared: ?clear_mod.Cleared, held_blocked: bool, root: Vec, reach: f32, dt: f32) EndTurn {
    const held: EndTurn = .{ .twist = std.math.degreesToRadians(limb.twist), .flat = 1 - limb.perch };
    if (limb.planted) {
        const out_of_reach = math.length3(limb.goal - root)[0] > reach;
        if (cleared) |there| {
            // Pulled `step` from where it wants to be, or out of reach with
            // somewhere else to be: a step. Out of reach of the very point it
            // wants, it holds on as far as it reaches. A bone through
            // something where it holds, or a stand-in whose wanted point now
            // clears: a step too, to where it can go.
            const pulled = math.length3(limb.goal - there.surface.point)[0];
            const unclear = held_blocked or (limb.stand_in and !there.stand_in);
            if (pulled > limb.step or ((out_of_reach or unclear) and pulled > plant_gap)) startStep(limb);
        } else if (out_of_reach) {
            // Nowhere to step to: it lets go where it was.
            limb.planted = false;
        }
        if (limb.planted) return held;
    }
    if (limb.stepping()) {
        const there = cleared orelse {
            // What it stepped toward is gone: it stops where it is.
            limb.step_left = 0;
            return held;
        };
        limb.step_left = @max(0, limb.step_left - dt);
        if (limb.step_left == 0 or !(limb.step_time > 0)) {
            arrive(limb, there);
            limb.step_left = 0;
            if (limb.plant) limb.planted = true;
            return .{ .twist = there.twist, .flat = there.flat };
        }
        const progress = 1 - limb.step_left / limb.step_time;
        const eased = progress * progress * (3 - 2 * progress);
        var normal = limb_ik.normalized(math.lerp(limb.step_from_normal, there.surface.normal, eased));
        if (math.length3(normal)[0] < 0.5) normal = math.vec3(0, 1, 0);
        const lift = limb.step_height * @sin(std.math.pi * progress);
        limb.goal = math.lerp(limb.step_from, there.surface.point, eased) + normal * math.splat3(lift);
        limb.goal_normal = normal;
        // The turn it left with until it lands: eased toward the new one.
        return .{
            .twist = held.twist + turnBetween(held.twist, there.twist) * eased,
            .flat = held.flat + (there.flat - held.flat) * eased,
        };
    }
    const there = cleared orelse return held;
    // Far from where it was reaching, with the IK showing: a step, not a jump.
    if (limb.shown > 0 and math.length3(limb.goal - there.surface.point)[0] > step_beyond) {
        startStep(limb);
        return advanceContact(limb, cleared, held_blocked, root, reach, dt);
    }
    arrive(limb, there);
    return .{ .twist = there.twist, .flat = there.flat };
}

/// `limb` where `there` says: its goal, the surface's normal, whether a
/// stand-in, the end bone's turn.
fn arrive(limb: *Limb, there: clear_mod.Cleared) void {
    limb.goal = there.surface.point;
    limb.goal_normal = there.surface.normal;
    limb.stand_in = there.stand_in;
    limb.twist = std.math.radiansToDegrees(there.twist);
    limb.perch = 1 - there.flat;
}

/// The shortest turn from angle `from` to angle `to`, radians.
fn turnBetween(from: f32, to: f32) f32 {
    return @mod(to - from + std.math.pi, 2 * std.math.pi) - std.math.pi;
}

fn startStep(limb: *Limb) void {
    limb.planted = false;
    limb.contact_held = false;
    limb.step_from = limb.goal;
    limb.step_from_normal = limb.goal_normal;
    limb.step_left = @max(limb.step_time, 1e-6);
}

/// The bone the body moves by: `body`, or the skin's root joint.
fn bodyBone(ik: *const LimbIk, model: *const gltf.Model) ?u32 {
    return if (ik.body_len > 0) limb_ik.nodeNamed(model, ik.getBody()) else root_motion.rootJoint(model);
}

/// The body toward what the limbs cannot reach: from where the clip has it,
/// the average of how far each limb is short, a few times over, within
/// `body_reach`; the state `offset` moves there at `body_speed`.
fn moveBody(ik: *LimbIk, solve: *limb_ik.Solve, model: *const gltf.Model, clip_world: []const Mat, rest: []const Mat, lengths: *const [limb_ik.max_limbs]f32, scale: f32, dt: f32) void {
    const bone = bodyBone(ik, model) orelse return;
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

/// What the solved pose says about one limb; one that holds on to nothing lets go.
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
    // From above the contact, but short of anything over it (a wall a hold
    // tilts toward): a ray from inside the rock would find its far side.
    const lift = clear_mod.room(ray, point, normal, 0.1);
    const hit = ray.cast(ray.ctx, point + normal * math.splat3(lift), -normal, lift + 0.1) orelse {
        // Nor does its own ray find anything: what it held was dug away, or has
        // moved off. It lets go, and the clip takes it back.
        if (limb.mode == .find and !limb.found and limb.gap < plant_gap) {
            limb.planted = false;
            limb.contact_held = false;
        }
        return;
    };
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
    _ = @import("limb_ik_clear.zig");
    // The gate: the climb up the mesh cliff (docs/RENDERING.md → "Limb IK").
    _ = @import("climb_tests.zig");
}
