//! **Where the parts of a character's body are in the pose it is drawn in**
//! (docs/PHYSICS.md → "A character that falls"): its clips, layers, limbs and
//! planted feet evaluated the way the renderer evaluates them, and each part
//! of its body read off the bones. The simulation asks when a character is
//! about to fall and when a ray comes near it, never otherwise.
//!
//! **The speed a bone had** takes two poses. The one a fall starts from is
//! sampled by the physics step after it; the one before that is kept here, at
//! the start of the animation's tick, before the clips move on (`begin`).
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const body_plan = @import("../physics/body_plan.zig");
const body_cache = @import("../physics/body_cache.zig");
const body_pose = @import("body_pose.zig");
const foot_ik = @import("foot_ik.zig");
const layers_mod = @import("layers.zig");
const library_mod = @import("library.zig");
const limb_ik = @import("limb_ik.zig");
const motion = @import("motion.zig");
const pose_mod = @import("pose.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Library = library_mod.Library;
const Place = body_plan.Place;
pub const max_parts = body_plan.max_parts;

/// How a character that is about to fall stood one step ago, each part in the
/// model's frame at rest. Never saved.
pub const BodyStart = struct {
    count: u8 = 0,
    places: [max_parts]Place = @splat(.{}),
};

/// The model file `entity` draws, or null for a primitive or nothing.
pub fn meshOf(world: *const World, entity: Entity) ?[]const u8 {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    return if (asset_path.isAssetRef(renderer.getMesh())) renderer.getMesh() else null;
}

/// Which pose of a character is meant.
pub const Which = enum {
    /// The one it is drawn in.
    shown,
    /// What its clips, layers and limbs make, whatever its body does with it.
    underneath,
};

/// Where each part of `body` is in the pose of `entity` now, in the model's
/// frame at rest (its entity's world matrix takes it to the world). Null when
/// there is no memory for a pose.
pub fn placesOf(scratch: Allocator, world: *const World, entity: Entity, loaded: *const library_mod.Entry, body: *const body_cache.Entry, which: Which) ?[max_parts]Place {
    const model = &loaded.model;
    var plan = layers_mod.planOf(scratch, world, entity, model) orelse layers_mod.Plan{ .base = .{} };
    if (which == .underneath) plan.body = null;
    var pose = layers_mod.evaluate(scratch, model, &plan) catch return null;
    if (world.getComponent(entity, foot_ik.Targets)) |targets| {
        if (targets.any()) foot_ik.apply(scratch, model, &pose, targets, motion.knee_pole) catch return null;
    }
    return placesIn(scratch, loaded, body, &pose);
}

/// The same for what one played at another time (`layers.Plan`), before its
/// feet were planted.
pub fn placesOfPlan(scratch: Allocator, loaded: *const library_mod.Entry, body: *const body_cache.Entry, plan: *const layers_mod.Plan) ?[max_parts]Place {
    const pose = layers_mod.evaluate(scratch, &loaded.model, plan) catch return null;
    return placesIn(scratch, loaded, body, &pose);
}

/// The same for clip `clip` of the model alone, `time` seconds in.
pub fn clipPlaces(scratch: Allocator, loaded: *const library_mod.Entry, body: *const body_cache.Entry, clip: u32, time: f32) ?[max_parts]Place {
    if (clip >= loaded.model.animations.len) return null;
    var pose = pose_mod.Pose.initRest(scratch, &loaded.model) catch return null;
    pose.sample(&loaded.model.animations[clip], time);
    return placesIn(scratch, loaded, body, &pose);
}

/// A pose no body can be in (`Place.isInWorld`) is the model's at rest: every
/// question the simulation asks about a pose is answered here.
fn placesIn(scratch: Allocator, loaded: *const library_mod.Entry, body: *const body_cache.Entry, pose: *const pose_mod.Pose) ?[max_parts]Place {
    const matrices = limb_ik.worldOf(scratch, &loaded.model, pose) catch return null;
    for (matrices) |*matrix| matrix.* = math.mul(matrix.*, loaded.import_root);
    const places = body.plan.inPose(body.rest, matrices);
    for (places[0..body.plan.count]) |place| if (!place.isInWorld()) return body.plan.atRest();
    return places;
}

/// At the start of the animation's tick: keep how every character that has
/// been told to fall stands, before its clips move on.
pub fn begin(world: *World, library: *Library) void {
    for (world.entitiesWith(components.Ragdoll)) |entity| {
        const ragdoll = world.getComponent(entity, components.Ragdoll) orelse continue;
        if (ragdoll.state != .limp or body_pose.holdOf(world, entity) == .limp) continue;
        const mesh = meshOf(world, entity) orelse continue;
        const loaded = library.get(mesh) orelse continue;
        const body = library.body(mesh, ragdoll.getBody()) orelse continue;
        const places = placesOf(library.frameAllocator(), world, entity, loaded, body, .shown) orelse continue;
        world.setComponent(entity, BodyStart, .{ .count = body.plan.count, .places = places }) catch {};
    }
}

test {
    _ = @import("body_sample_tests.zig");
}
