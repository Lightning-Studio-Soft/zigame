//! **A ragdoll from primitive bodies** (docs/PHYSICS.md → "Ragdolls").
//!
//! `spawnHumanoid` writes eleven entities under one root — pelvis, chest,
//! head, two upper arms, two forearms, two thighs, two shins — each a dynamic
//! `RigidBody` with a box, sphere or capsule `Collider`, a `MeshRenderer` that
//! shows it, and a `Joint` to the part it hangs from: cones (swing-twist) at the
//! spine, neck, shoulders and hips, limited hinges at the elbows and knees. It
//! is ordinary scene data — the same components a person could have typed —
//! so it saves, loads, shows in the drawer and simulates in either engine with
//! nothing ragdoll-specific anywhere else.
//!
//! Standing pose, facing −Z, feet at the root's position; `height` scales it
//! (1.8 m by default) and `mass` is shared out in the proportions below (70 kg).
//! Built from a skeleton instead — one body per bone of a skinned glTF, driven
//! by an animation until it goes limp — is what is left (docs/PHYSICS.md).
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;

/// What the builder is asked for.
pub const Options = struct {
    /// Where its feet stand, world metres (or relative to `parent`).
    at: math.Vec = .{ 0, 0, 0, 0 },
    /// Standing height, metres.
    height: f32 = 1.8,
    /// Total mass, kilograms.
    mass: f32 = 70,
    /// The root entity's name.
    name: []const u8 = "Ragdoll",
    /// An entity to build it under, or none.
    parent: Entity = null_entity,
};

/// One body part: its name, shape and place in a 1.8 m standing figure, the
/// share of the mass it carries, and the joint to the part it hangs from.
const Part = struct {
    name: []const u8,
    shape: components.ColliderShape,
    /// Box half-extents; capsule radius in `[0]` and height in `[1]`; sphere
    /// radius in `[0]`.
    size: [3]f32,
    /// Centre, metres from the feet (x across, y up, z along).
    centre: [3]f32,
    mass_share: f32,
    /// Index of the part it hangs from (`none` for the pelvis).
    parent: usize,
    kind: components.JointKind = .cone,
    /// The joint, in this part's own space.
    anchor: [3]f32 = .{ 0, 0, 0 },
    axis: [3]f32 = .{ 0, 1, 0 },
    cone: f32 = 30,
    limit_min: f32 = -20,
    limit_max: f32 = 20,
};

const none: usize = std.math.maxInt(usize);

/// The figure at 1.8 m. Arms hang at its sides; the forearm and the shin bend
/// on hinges about +X (the figure's left-right axis): an elbow folds the hand
/// forward (−Z, a positive angle), a knee folds the foot back (+Z, negative).
const parts = [_]Part{
    .{ .name = "Pelvis", .shape = .box, .size = .{ 0.15, 0.09, 0.1 }, .centre = .{ 0, 1.02, 0 }, .mass_share = 0.155, .parent = none },
    .{ .name = "Chest", .shape = .box, .size = .{ 0.17, 0.2, 0.1 }, .centre = .{ 0, 1.33, 0 }, .mass_share = 0.265, .parent = 0, .anchor = .{ 0, -0.21, 0 }, .cone = 25, .limit_min = -20, .limit_max = 20 },
    .{ .name = "Head", .shape = .sphere, .size = .{ 0.11, 0, 0 }, .centre = .{ 0, 1.67, 0 }, .mass_share = 0.09, .parent = 1, .anchor = .{ 0, -0.13, 0 }, .cone = 30, .limit_min = -40, .limit_max = 40 },
    .{ .name = "UpperArmLeft", .shape = .capsule, .size = .{ 0.05, 0.32, 0 }, .centre = .{ -0.24, 1.36, 0 }, .mass_share = 0.033, .parent = 1, .anchor = .{ 0, 0.16, 0 }, .axis = .{ 0, -1, 0 }, .cone = 80, .limit_min = -45, .limit_max = 45 },
    .{ .name = "UpperArmRight", .shape = .capsule, .size = .{ 0.05, 0.32, 0 }, .centre = .{ 0.24, 1.36, 0 }, .mass_share = 0.033, .parent = 1, .anchor = .{ 0, 0.16, 0 }, .axis = .{ 0, -1, 0 }, .cone = 80, .limit_min = -45, .limit_max = 45 },
    .{ .name = "ForearmLeft", .shape = .capsule, .size = .{ 0.045, 0.30, 0 }, .centre = .{ -0.24, 1.03, 0 }, .mass_share = 0.022, .parent = 3, .kind = .hinge, .anchor = .{ 0, 0.15, 0 }, .axis = .{ 1, 0, 0 }, .limit_min = 0, .limit_max = 140 },
    .{ .name = "ForearmRight", .shape = .capsule, .size = .{ 0.045, 0.30, 0 }, .centre = .{ 0.24, 1.03, 0 }, .mass_share = 0.022, .parent = 4, .kind = .hinge, .anchor = .{ 0, 0.15, 0 }, .axis = .{ 1, 0, 0 }, .limit_min = 0, .limit_max = 140 },
    .{ .name = "ThighLeft", .shape = .capsule, .size = .{ 0.07, 0.46, 0 }, .centre = .{ -0.09, 0.72, 0 }, .mass_share = 0.12, .parent = 0, .anchor = .{ 0, 0.23, 0 }, .axis = .{ 0, -1, 0 }, .cone = 60, .limit_min = -20, .limit_max = 20 },
    .{ .name = "ThighRight", .shape = .capsule, .size = .{ 0.07, 0.46, 0 }, .centre = .{ 0.09, 0.72, 0 }, .mass_share = 0.12, .parent = 0, .anchor = .{ 0, 0.23, 0 }, .axis = .{ 0, -1, 0 }, .cone = 60, .limit_min = -20, .limit_max = 20 },
    .{ .name = "ShinLeft", .shape = .capsule, .size = .{ 0.055, 0.44, 0 }, .centre = .{ -0.09, 0.26, 0 }, .mass_share = 0.07, .parent = 7, .kind = .hinge, .anchor = .{ 0, 0.22, 0 }, .axis = .{ 1, 0, 0 }, .limit_min = -140, .limit_max = 0 },
    .{ .name = "ShinRight", .shape = .capsule, .size = .{ 0.055, 0.44, 0 }, .centre = .{ 0.09, 0.26, 0 }, .mass_share = 0.07, .parent = 8, .kind = .hinge, .anchor = .{ 0, 0.22, 0 }, .axis = .{ 1, 0, 0 }, .limit_min = -140, .limit_max = 0 },
};

/// How many bodies a humanoid has.
pub const part_count = parts.len;

/// The root and the eleven parts, in the order above (pelvis first).
pub const Humanoid = struct {
    root: Entity,
    parts: [part_count]Entity,
};

/// Write a humanoid ragdoll into `world` and answer its entities. On an error
/// part-way (the world is full), whatever was made is destroyed again.
pub fn spawnHumanoid(world: *World, options: Options) !Humanoid {
    const scale = if (options.height > 0.1) options.height / 1.8 else 1;
    var share_total: f32 = 0;
    for (parts) |part| share_total += part.mass_share;
    const mass = if (options.mass > 0) options.mass else 70;

    const root = try world.createNamedEntity(options.name);
    errdefer world.destroyEntity(root);
    try world.setComponent(root, Transform, .{ .position = options.at });
    if (options.parent != null_entity and world.isAlive(options.parent)) try world.setParent(root, options.parent);

    var made = Humanoid{ .root = root, .parts = @splat(null_entity) };
    errdefer for (made.parts) |entity| {
        if (entity != null_entity) world.destroyEntity(entity);
    };
    for (parts, 0..) |part, index| {
        const entity = try world.createNamedEntity(part.name);
        made.parts[index] = entity;
        try world.setParent(entity, root);
        try world.setComponent(entity, Transform, .{ .position = math.vec3(part.centre[0] * scale, part.centre[1] * scale, part.centre[2] * scale) });
        try world.setComponent(entity, components.RigidBody, .{
            .mass = mass * part.mass_share / share_total,
            .friction = 0.8,
            .restitution = 0.05,
            .angular_damping = 0.3,
        });
        try world.setComponent(entity, components.Collider, colliderOf(part, scale));
        var renderer = components.MeshRenderer{};
        renderer.setMesh(switch (part.shape) {
            .sphere => "sphere",
            .capsule => "cylinder",
            else => "cube",
        });
        renderer.setMaterial("orange");
        try world.setComponent(entity, components.MeshRenderer, renderer);
        // The drawn mesh is a unit primitive: its scale is the collider's size.
        world.getComponentMut(entity, Transform).?.scale = meshScale(part, scale);
        if (part.parent != none) {
            try world.setComponent(entity, components.Joint, .{
                .kind = part.kind,
                .target = made.parts[part.parent],
                .anchor = math.vec3(part.anchor[0] * scale, part.anchor[1] * scale, part.anchor[2] * scale),
                .axis = math.vec3(part.axis[0], part.axis[1], part.axis[2]),
                .limited = true,
                .limit_min = part.limit_min,
                .limit_max = part.limit_max,
                .cone_angle = part.cone,
                .friction = 0.5,
            });
        }
    }
    return made;
}

fn colliderOf(part: Part, scale: f32) components.Collider {
    return switch (part.shape) {
        .sphere => .{ .shape = .sphere, .radius = part.size[0] * scale },
        .capsule => .{ .shape = .capsule, .radius = part.size[0] * scale, .height = part.size[1] * scale },
        else => .{ .shape = .box, .size = math.vec3(part.size[0] * scale, part.size[1] * scale, part.size[2] * scale) },
    };
}

/// The scale that makes the engine's unit primitive (1 m cube, 0.5 m-radius
/// sphere, 1 m cylinder of radius 0.5) the part's size. Physics never reads
/// it: a `Collider` is authored at its true size (docs/PHYSICS.md).
fn meshScale(part: Part, scale: f32) math.Vec {
    return switch (part.shape) {
        .sphere => math.vec3(part.size[0] * 2 * scale, part.size[0] * 2 * scale, part.size[0] * 2 * scale),
        .capsule => math.vec3(part.size[0] * 2 * scale, part.size[1] * scale, part.size[0] * 2 * scale),
        else => math.vec3(part.size[0] * 2 * scale, part.size[1] * 2 * scale, part.size[2] * 2 * scale),
    };
}
