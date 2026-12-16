//! **ClothCollider** — anatomical body collider for real-time cloth simulation.
//!
//! Supports smooth **$C^1$ tapered capsules** (`radius_a` → `radius_b`, ideal
//! for thighs, calves, hips, torsos, and arms), capsules, spheres, oriented
//! boxes, planes, and full deformed/skinned triangle **meshes**. Can optionally
//! attach to a named bone (`bone`) of a skinned character (`target` or parent)
//! so limb colliders track skeleton animations smoothly across every XPBD
//! substep.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

/// Longest bone name stored inline.
pub const max_bone_len: usize = 63;

/// Shape kind for a `ClothCollider`.
pub const Kind = enum(u8) {
    /// Smooth $C^1$ tapered capsule (`offset_a` with `radius_a` to `offset_b` with `radius_b`).
    tapered_capsule,
    /// Uniform capsule (`offset_a` to `offset_b` with `radius_a`).
    capsule,
    /// Sphere centered at `offset_a` with `radius_a`.
    sphere,
    /// Oriented box centered at `offset_a` with full dimensions `size`.
    box,
    /// Infinite half-space plane passing through `offset_a` with outward normal `offset_b`.
    plane,
    /// Direct triangle-mesh BVH over `target` (or this entity)'s `MeshRenderer` (static or skinned).
    mesh,
};

pub const ClothCollider = struct {
    /// Collider shape kind.
    kind: Kind = .tapered_capsule,
    /// Optional target entity (for `bone` lookup or `mesh` source; unset uses this entity).
    target: Entity = sparse_set.null_entity,
    /// Optional glTF bone/joint name on `target` (or parent) to follow each tick.
    bone: [max_bone_len + 1]u8 = @splat(0),
    bone_len: u8 = 0,
    /// Local endpoint A / center / plane origin (metres).
    offset_a: math.Vec = .{ 0, 0, 0, 0 },
    /// Local endpoint B (capsules) or local plane outward normal (`plane`), metres.
    offset_b: math.Vec = .{ 0, -0.4, 0, 0 },
    /// Radius at A (sphere/capsule/tapered_capsule), metres.
    radius_a: f32 = 0.09,
    /// Radius at B (`tapered_capsule`), metres.
    radius_b: f32 = 0.06,
    /// Full box extents `(width, height, depth)` for `box`, metres.
    size: math.Vec = .{ 0.3, 0.3, 0.3, 0 },
    /// Extra skin clearance added on top of cloth half-thickness, metres.
    margin: f32 = 0.0,
    /// Surface Coulomb friction coefficient (`0..1`).
    friction: f32 = 0.45,
    /// Off disables this collider without removing the component.
    enabled: bool = true,

    /// Bone name as a slice.
    pub fn getBone(self: *const ClothCollider) []const u8 {
        return self.bone[0..self.bone_len];
    }

    /// Set the bone name (truncated to 63 bytes, NUL-terminated).
    pub fn setBone(self: *ClothCollider, name: []const u8) void {
        const copy_len = @min(name.len, max_bone_len);
        @memcpy(self.bone[0..copy_len], name[0..copy_len]);
        @memset(self.bone[copy_len..], 0);
        self.bone_len = @intCast(copy_len);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "Collider shape: tapered_capsule (limbs/thighs), capsule, sphere, box, plane, or mesh (direct BVH)." },
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "Optional entity for Bone lookup or Mesh collision source; empty uses this entity (or parent for Bone)." },
    .{ .name = "bone", .display_name = "Bone", .field_type = .string, .len_field = "bone_len", .tooltip = "Optional glTF joint/node name to attach this collider to (e.g. Thigh.L, Calf.R)." },
    .{ .name = "offset_a", .display_name = "Offset A", .field_type = .vec3, .speed = 0.005, .tooltip = "Local endpoint A, center, or plane origin in metres." },
    .{ .name = "offset_b", .display_name = "Offset B", .field_type = .vec3, .speed = 0.005, .tooltip = "Local endpoint B (capsules) or plane outward normal (plane)." },
    .{ .name = "radius_a", .display_name = "Radius A", .field_type = .float, .min = 0.002, .max = 20, .speed = 0.002, .tooltip = "Radius at endpoint A (or sphere/capsule radius) in metres." },
    .{ .name = "radius_b", .display_name = "Radius B", .field_type = .float, .min = 0.002, .max = 20, .speed = 0.002, .tooltip = "Radius at endpoint B (tapered_capsule) in metres." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.01, .tooltip = "Full box dimensions (width, height, depth) in metres when Kind is box." },
    .{ .name = "margin", .display_name = "Margin", .field_type = .float, .min = 0, .max = 0.25, .speed = 0.001, .tooltip = "Extra skin clearance in metres added on top of cloth half-thickness." },
    .{ .name = "friction", .display_name = "Friction", .field_type = .float, .min = 0, .max = 1, .speed = 0.02, .tooltip = "Surface Coulomb friction coefficient (0 frictionless to 1 sticky)." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Disable this cloth collider without removing the component." },
};

pub const meta = component_meta.describe(ClothCollider, .{
    .name = "ClothCollider",
    .category = "Physics",
    .description = "Anatomical body collider for Cloth (tapered capsules for limbs, spheres, boxes, planes, or live skinned triangle-mesh BVHs).",
}, &fields);

test "ClothCollider sets and reads bone names cleanly" {
    var col = ClothCollider{};
    col.setBone("Thigh.L");
    try std.testing.expectEqualStrings("Thigh.L", col.getBone());
}
