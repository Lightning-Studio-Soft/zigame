//! **BoneAttachment** — attaches an entity's `Transform` to a named bone of a
//! skinned character's skeleton each tick (docs/RENDERING.md → "Animation").
//!
//! Put it on a sword, hat, shield, or muzzle-point entity: set `target` to the
//! skinned entity (or leave unset to follow the direct parent) and `bone` to the
//! glTF node name. `animation/system.zig` evaluates the bone's live world pose
//! after `Animator` advances and updates this entity's `Transform` cleanly.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

/// Longest bone name stored inline.
pub const max_bone_len: usize = 63;

pub const BoneAttachment = struct {
    /// Entity holding the skinned `MeshRenderer` + `Animator`. When unset
    /// (`null_entity`), follows this entity's direct parent.
    target: Entity = sparse_set.null_entity,
    /// Name of the glTF joint / node to follow (e.g. `"Hand.R"`, `"Head"`).
    bone: [max_bone_len + 1]u8 = @splat(0),
    bone_len: u8 = 0,
    /// Local position offset relative to the bone, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// When true (default), also aligns rotation with the bone.
    follow_rotation: bool = true,
    /// Off suspends following without removing the component.
    enabled: bool = true,

    /// Bone name as a slice.
    pub fn getBone(self: *const BoneAttachment) []const u8 {
        return self.bone[0..self.bone_len];
    }

    /// Set the bone name (truncated to 63 bytes, NUL-terminated).
    pub fn setBone(self: *BoneAttachment, name: []const u8) void {
        const copy_len = @min(name.len, max_bone_len);
        @memcpy(self.bone[0..copy_len], name[0..copy_len]);
        @memset(self.bone[copy_len..], 0);
        self.bone_len = @intCast(copy_len);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "Entity with the skinned mesh and Animator (leave empty to follow the parent)." },
    .{ .name = "bone", .display_name = "Bone", .field_type = .string, .len_field = "bone_len", .tooltip = "Name of the glTF joint/node to attach to (e.g. Hand.R, Head)." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.01, .tooltip = "Local offset from the bone's origin, in metres." },
    .{ .name = "follow_rotation", .display_name = "Follow Rotation", .field_type = .bool, .tooltip = "Rotate this entity along with the bone." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Suspend attachment without removing the component." },
};

pub const meta = component_meta.describe(BoneAttachment, .{
    .name = "BoneAttachment",
    .category = "Animation",
    .description = "Follows a named skeleton bone of a skinned character (weapons, hats, muzzle sockets).",
    .also = "hold weapon socket hand",
}, &fields);

test "BoneAttachment sets and reads bone names cleanly" {
    var attach = BoneAttachment{};
    attach.setBone("Hand.R");
    try std.testing.expectEqualStrings("Hand.R", attach.getBone());
}
