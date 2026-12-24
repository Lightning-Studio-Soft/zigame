//! **Characters as they were drawn some ticks ago** (docs/NETWORKING.md → "Lag
//! compensation"): what a shot fired as seen by a player needs to say which
//! bone it hit. A capsule tells where a character was; where its hands were is
//! up to what it played.
//!
//! So beside the capsules of each tick (`lag_comp.zig`) the host keeps the
//! recipe of every player's character that has hit shapes (`Ragdoll`), and with
//! `net.fair_hits` of every one that is sent: which clips, how far in, the bones
//! turned by hand and the limbs that reach (`layers.Plan`): 1.4 KB, and 4 KB of
//! one that lies. The pose is made of it only when a ray comes near, the way it
//! is in the present (`physics/jolt_part_queries.zig`). Of one that lies its
//! parts are all there is, so a sphere and a box meet those too.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const body_plan = @import("../physics/body_plan.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const gltf = @import("../assets/gltf.zig");
const layers = @import("../animation/layers.zig");
const library_mod = @import("../animation/library.zig");
const limb_chain = @import("../animation/limb_chain.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const physics = @import("../physics/physics.zig");
const lag_comp = @import("lag_comp.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Library = library_mod.Library;
const Place = body_plan.Place;
const max_parts = body_plan.max_parts;

/// One character at one tick.
pub const Figure = struct {
    /// The entity with the `Ragdoll`, and what carries it.
    entity: Entity,
    carrier: Entity,
    slot: u8,
    /// Where it was drawn (its world matrix).
    matrix: math.Mat,
    /// What it played. What it points at is the tick's own copy.
    plan: layers.Plan,
    /// How many bones and clips the model had, which the plan names by number.
    bones: usize,
    clips: usize,
    /// It lay, or was falling: there was no capsule, only its parts.
    lies: bool,
    /// Where its pelvis was in the world, and how thick it is there.
    middle: math.Vec,
    thick: f32,

    /// Whether the plan is one for `model`: the file may be another one since.
    fn fits(self: *const Figure, model: *const gltf.Model) bool {
        return self.bones == model.nodes.len and self.clips == model.animations.len;
    }
};

/// Every player's character that a ray meets by its parts, as the world is now:
/// one with hit shapes, and one that lies; with `all_sent` the others that are
/// sent as well. By what carries them. All of it lives in `arena`.
pub fn collect(arena: Allocator, world: *const World, library: *Library, all_sent: bool, out: *std.ArrayList(Figure)) error{OutOfMemory}!void {
    for (world.entitiesWith(components.Ragdoll)) |entity| {
        const ragdoll = world.getComponent(entity, components.Ragdoll).?;
        const lies = ragdoll.state == .limp;
        if (!ragdoll.hit_shapes and !lies) continue;
        const slot = lag_comp.slotOf(world, entity);
        if (slot == 0 and (!all_sent or lag_comp.sentWith(world, entity) == null)) continue;
        const mesh = body_sample.meshOf(world, entity) orelse continue;
        const loaded = library.get(mesh) orelse continue;
        if (loaded.model.skins.len == 0) continue;
        // One no body can be made for is met by its capsule, then as now.
        const matrix = world_matrices.worldOf(world, entity);
        const body = library.body(mesh, ragdoll.getBody()) orelse continue;
        if (body.unfit(matrix) != null) continue;
        const frame = body_plan.Frame.of(matrix);
        var plan = layers.planOf(arena, world, entity, &loaded.model) orelse layers.Plan{ .base = .{} };
        if (plan.limbs) |solve| plan.limbs = try kept(limb_ik.Solve, arena, solve);
        if (plan.ranges) |ranges| plan.ranges = try kept(limb_chain.Ranges, arena, ranges);
        var middle = frame.point(body.plan.parts[0].origin);
        if (plan.body) |laid| {
            plan.body = try kept(body_pose.BodyPose, arena, laid);
            if (lies) middle = (body_pose.Laid{ .body = laid.*, .matrix = matrix }).pelvisAt();
        }
        try out.append(arena, .{
            .entity = entity,
            .carrier = components.ragdoll_mod.carrierOf(world, entity),
            .slot = slot,
            .matrix = matrix,
            .plan = plan,
            .bones = loaded.model.nodes.len,
            .clips = loaded.model.animations.len,
            .lies = lies,
            .middle = middle,
            .thick = body.plan.parts[0].farthest() * frame.scale,
        });
    }
    std.mem.sort(Figure, out.items, {}, isBefore);
}

fn isBefore(_: void, a: Figure, b: Figure) bool {
    return if (a.carrier != b.carrier) a.carrier < b.carrier else a.entity < b.entity;
}

/// Those of `figures` that `carrier` carried: two, for a rider and a horse.
pub fn under(figures: []const Figure, carrier: Entity) []const Figure {
    const range = std.sort.equalRange(Figure, figures, carrier, byCarrier);
    return figures[range[0]..range[1]];
}

fn byCarrier(carrier: Entity, figure: Figure) std.math.Order {
    return std.math.order(carrier, figure.carrier);
}

fn kept(comptime T: type, arena: Allocator, value: *const T) error{OutOfMemory}!*const T {
    const copy = try arena.create(T);
    copy.* = value.*;
    return copy;
}

/// The characters around a moment between two ticks.
pub const View = struct {
    older: []const Figure,
    newer: []const Figure = &.{},
    /// The tick after the newer one. A client puts a character where the
    /// snapshots have it and then runs its own tick, in which the clips go one
    /// tick on: what it draws are the clips of a tick later.
    after: []const Figure = &.{},
    /// How far from the older tick to the newer it is, 0 to 1.
    blend: f32,
};

/// Where one of them was drawn, and each part of its body in the model's frame.
pub const Posed = struct { matrix: math.Mat, places: [max_parts]Place };

/// How `figure` was drawn at the moment `view` is of, or null when its model is
/// another one now. `scratch` holds the poses.
pub fn posedOf(scratch: Allocator, world: *const World, library: *Library, view: *const View, figure: *const Figure) ?Posed {
    const ragdoll = world.getComponent(figure.entity, components.Ragdoll) orelse return null;
    const mesh = body_sample.meshOf(world, figure.entity) orelse return null;
    const body = library.body(mesh, ragdoll.getBody()) orelse return null;
    const loaded = library.get(mesh) orelse return null;
    if (!figure.fits(&loaded.model)) return null;
    const later = of(view.newer, figure.entity, &loaded.model);
    const plan = drawnPlan(figure, later);
    var posed = Posed{ .matrix = figure.matrix, .places = body_sample.placesOfPlan(scratch, loaded, body, &plan) orelse return null };
    if (!(view.blend > 0) or later == null) return posed;
    const next_plan = drawnPlan(later.?, of(view.after, figure.entity, &loaded.model));
    const next = body_sample.placesOfPlan(scratch, loaded, body, &next_plan) orelse return posed;
    // Who falls or gets up is turned and set down under a body that lies where it
    // lay: between the two its parts go straight in the world, not round with it.
    const turns = figure.lies != later.?.lies;
    const from = body_plan.Frame.of(posed.matrix);
    const to_frame = body_plan.Frame.of(later.?.matrix);
    for (&posed.matrix, later.?.matrix) |*row, to| row.* = math.lerp(row.*, to, view.blend);
    const between = body_plan.Frame.of(posed.matrix);
    for (posed.places[0..body.plan.count], next[0..body.plan.count]) |*place, to| {
        const one = if (turns) from.place(place.*) else place.*;
        const other = if (turns) to_frame.place(to) else to;
        const at: Place = .{ .at = math.lerp(one.at, other.at, view.blend), .turn = limb_ik.slerpShort(one.turn, other.turn, view.blend) };
        place.* = if (turns) between.within(at) else at;
    }
    return posed;
}

/// What a client played of `figure`: the clips of the tick after it, with the
/// body lying (or rocked) as the snapshot said.
fn drawnPlan(figure: *const Figure, next: ?*const Figure) layers.Plan {
    var plan = if (next) |later| later.plan else figure.plan;
    plan.body = figure.plan.body;
    return plan;
}

fn of(figures: []const Figure, entity: Entity, model: *const gltf.Model) ?*const Figure {
    for (figures) |*figure| if (figure.entity == entity) return if (figure.fits(model)) figure else null;
    return null;
}

/// Where a ray, or a sphere of `radius`, first met a part of `figure` at the
/// moment `view` is of.
pub fn meet(scratch: Allocator, world: *const World, simulation: *physics.PhysicsWorld, library: *Library, view: *const View, figure: *const Figure, origin: math.Vec, direction: math.Vec, max_distance: f32, radius: f32) ?physics.RaycastHit {
    const ragdoll = world.getComponent(figure.entity, components.Ragdoll) orelse return null;
    const body = library.body(body_sample.meshOf(world, figure.entity) orelse return null, ragdoll.getBody()) orelse return null;
    if (!body.isNear(body_plan.Frame.of(figure.matrix), origin, direction, max_distance, radius)) return null;
    const posed = posedOf(scratch, world, library, view, figure) orelse return null;
    return simulation.castPosed(figure.entity, posed.matrix, &posed.places, origin, direction, max_distance, radius);
}

/// Whether anything of whoever `carrier` carried, and that lay, touched what is
/// asked about at the moment `view` is of. `question.touches` is asked of each
/// part, a shape in the world.
pub fn touches(scratch: Allocator, world: *const World, library: *Library, view: *const View, carrier: Entity, question: anytype) bool {
    for (under(view.older, carrier)) |*figure| {
        if (!figure.lies) continue;
        const ragdoll = world.getComponent(figure.entity, components.Ragdoll) orelse continue;
        const body = library.body(body_sample.meshOf(world, figure.entity) orelse continue, ragdoll.getBody()) orelse continue;
        const posed = posedOf(scratch, world, library, view, figure) orelse continue;
        const frame = body_plan.Frame.of(posed.matrix);
        for (body.plan.list(), posed.places[0..body.plan.count]) |*part, place| {
            if (question.touches(shapeOf(figure, part, place, frame))) return true;
        }
    }
    return false;
}

/// A part drawn at `place` in `frame`, as `lag_comp.zig` does its geometry.
fn shapeOf(figure: *const Figure, part: *const body_plan.Placed, place: Place, frame: body_plan.Frame) lag_comp.Pose {
    const centre = frame.point(place.point(part.middle));
    const scale = frame.scale;
    return .{
        .entity = figure.carrier,
        .slot = figure.slot,
        .centre = .{ centre[0], centre[1], centre[2] },
        .rotation = math.qmul(math.qmul(part.turn, place.turn), frame.turn),
        .shape = switch (part.shape) {
            .capsule => .{ .capsule = .{ .radius = part.radius * scale, .half = part.half[1] * scale } },
            .sphere => .{ .sphere = part.radius * scale },
            .box => .{ .box = .{ part.half[0] * scale, part.half[1] * scale, part.half[2] * scale } },
        },
        .trigger = false,
    };
}

test {
    _ = @import("past_figures_tests.zig");
}
