//! Collider — the shape a `RigidBody` collides with.
//!
//! Dimensions are in metres. By default they are **not** scaled by
//! `Transform.scale`: the collider is authored at its true size so a visual
//! tweak can never silently change physics. `scaled` opts one collider into
//! following the scale, for the case where the two are meant to move together
//! (a crate you made twice as big really is twice as big). See `docs/PHYSICS.md`.
//!
//! `layer` is a **name**, matched against the layers the project declares in
//! `project.json` → `collision`. A pair of layers listed under `ignore` never
//! collide, which is how "bullets pass through each other" and "the ghost walks
//! through walls" are said once, in one place, instead of per entity.
//! `zigame check` names a layer no project declares.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const mesh_renderer = @import("mesh_renderer.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Longest collision-layer name.
pub const max_layer_len: usize = 23;
/// Longest mesh path for a `mesh` or `convex` collider.
pub const max_mesh_len: usize = 127;

/// Which shape the collider uses. The fields each shape reads are listed with
/// `ColliderShape.usesSize` and friends; the rest are ignored.
pub const ColliderShape = enum(u8) {
    /// A box of half-extents `size`.
    box = 0,
    /// A ball of `radius`.
    sphere = 1,
    /// A pill of `radius` and total `height` standing on the Y axis.
    capsule = 2,
    /// An effectively infinite ground whose top face is at the entity's Y
    /// (plus `offset`). `size`, `radius` and `height` are ignored — this is the
    /// shape for a floor, and it always pairs with `motion = static`.
    plane = 3,
    /// Every triangle of a glTF file, exactly as modelled. Terrain and
    /// architecture, on a static or kinematic body. A dynamic one rests on
    /// every other shape and falls through another mesh (triangles have no
    /// inside to push apart): use `convex` for what physics moves.
    mesh = 4,
    /// The convex hull around a glTF file's points: a shrink-wrapped version
    /// that a dynamic body can be. Rocks, crates, anything roughly lumpy.
    convex = 5,

    /// Whether the shape is built from a mesh file rather than from numbers.
    pub fn fromMesh(self: ColliderShape) bool {
        return self == .mesh or self == .convex;
    }
};

pub const Collider = struct {
    /// Box, sphere, capsule, plane, mesh or convex.
    shape: ColliderShape = .box,
    /// Box only: half-extents in metres, so the default is a 1 m cube.
    size: math.Vec = .{ 0.5, 0.5, 0.5, 0.0 },
    /// Sphere and capsule: radius in metres.
    radius: f32 = 0.5,
    /// Capsule only: total height in metres, tip to tip.
    height: f32 = 2.0,
    /// Shape centre relative to the entity's position, in metres.
    offset: math.Vec = .{ 0.0, 0.0, 0.0, 0.0 },
    /// `mesh` and `convex`: the glTF file to take the shape from
    /// (`assets/rock.glb`, or `assets/level.glb#Floor`). Empty falls back to
    /// this entity's `MeshRenderer.mesh`.
    mesh: [max_mesh_len + 1]u8 = @splat(0),
    mesh_len: u8 = 0,
    /// Which collision layer this belongs to, by name. Empty is `default`.
    layer: [max_layer_len + 1]u8 = @splat(0),
    layer_len: u8 = 0,
    /// Off takes the body out of the simulation entirely — an open door, a
    /// platform that is not there yet.
    enabled: bool = true,
    /// Multiply the shape by `Transform.scale`. Off (the default) keeps physics
    /// independent of how big the model looks.
    scaled: bool = false,
    /// Solid from one side only: things pass up through it and land on top.
    /// A one-way platform.
    one_way: bool = false,
    /// Which way `one_way` is solid from — the side you land on.
    one_way_normal: math.Vec = .{ 0.0, 1.0, 0.0, 0.0 },

    /// The mesh file this takes its shape from ("" = the MeshRenderer's).
    pub fn getMesh(self: *const Collider) []const u8 {
        return self.mesh[0..self.mesh_len];
    }

    /// The layer name ("" means `default`).
    pub fn getLayer(self: *const Collider) []const u8 {
        return self.layer[0..self.layer_len];
    }

    /// **This collider as physics builds it**: a `mesh` or `convex` one that
    /// names no file takes the model its entity draws (`renderer`, the
    /// entity's `MeshRenderer`). Run 6's islands fell through until each
    /// collider named its own glb, because the backends read `mesh` alone and
    /// an empty one was a silent 1 m box. A primitive (`cube`) or no renderer
    /// leaves it empty: `needsModel` says so, and the body is the box its
    /// `size` describes.
    pub fn withOwnModel(self: Collider, renderer: ?*const mesh_renderer.MeshRenderer) Collider {
        if (!self.shape.fromMesh() or self.mesh_len != 0) return self;
        const drawn = (renderer orelse return self).getMesh();
        if (drawn.len == 0 or mesh_renderer.isPrimitiveMesh(drawn)) return self;
        var copy = self;
        const length = @min(drawn.len, max_mesh_len);
        @memcpy(copy.mesh[0..length], drawn[0..length]);
        copy.mesh[length] = 0;
        copy.mesh_len = @intCast(length);
        return copy;
    }

    /// A `mesh` or `convex` collider with no file to build from, even after
    /// `withOwnModel`: physics makes it a box of `size` and says so.
    pub fn needsModel(self: *const Collider) bool {
        return self.shape.fromMesh() and self.mesh_len == 0;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "shape", .display_name = "Shape", .field_type = .enum_field, .tooltip = "box, sphere, capsule, plane (an infinite ground), mesh (every triangle, for what physics does not move) or convex (a shrink-wrapped hull, for what it does)." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.01, .tooltip = "Box only: half-extents in metres. [0.5, 0.5, 0.5] is a 1 m cube." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.001, .max = 1000.0, .speed = 0.01, .tooltip = "Sphere and capsule: radius in metres." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = 0.001, .max = 1000.0, .speed = 0.01, .tooltip = "Capsule only: total height in metres, tip to tip." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.01, .tooltip = "Shape centre relative to the entity's position." },
    .{ .name = "mesh", .display_name = "Mesh", .field_type = .string, .len_field = "mesh_len", .tooltip = "mesh and convex: the glTF file to take the shape from. Empty uses this entity's MeshRenderer mesh." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .string, .len_field = "layer_len", .tooltip = "Which collision layer this belongs to, by name. Empty is default. Declared in project.json under collision." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off takes the body out of the simulation entirely." },
    .{ .name = "scaled", .display_name = "Scaled", .field_type = .bool, .tooltip = "Multiply the shape by Transform.scale. Off keeps physics independent of how big the model looks." },
    .{ .name = "one_way", .display_name = "One Way", .field_type = .bool, .tooltip = "Solid from one side only: things pass up through it and land on top." },
    .{ .name = "one_way_normal", .display_name = "One Way Normal", .field_type = .vec3, .speed = 0.05, .tooltip = "Which way a one-way collider is solid from — the side you land on." },
};

pub const meta = component_meta.describe(Collider, .{
    .name = "Collider",
    .category = "Physics",
    .description = "The shape a RigidBody collides with, and the layer it collides on. Metres.",
    .also = "collision hit box wall solid touch",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
