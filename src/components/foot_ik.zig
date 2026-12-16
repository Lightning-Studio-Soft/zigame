//! **FootIk** — feet that land on the ground they stand on (docs/RENDERING.md
//! → "Animation" → "Foot IK").
//!
//! Names up to two foot joints of the entity's skinned glTF. Each tick while
//! playing, a ray is cast straight down through each animated foot (from
//! `ray_up` above it to `ray_down` below) against the physics world — never a
//! character — and where it hits, the leg is bent by two-bone IK (the foot's
//! parent is the knee, the knee's parent the hip) so the foot keeps the
//! height the clip gives it above the ground it found instead of above the
//! entity's own floor: a foot on a step stands on the step. No hit, no IK.
//!
//! The knee bends toward the model's front (+Z in the file). What the tick
//! found is kept beside the entity for the renderer (a hidden side table,
//! `animation.foot_ik.Targets`), never in this component, so it is not saved.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

pub const FootIk = struct {
    /// The left foot's joint (node) name in the glTF file. Empty: no left foot.
    left_foot: [32]u8 = @splat(0),
    left_foot_len: u8 = 0,
    /// The right foot's joint name. Empty: no right foot.
    right_foot: [32]u8 = @splat(0),
    right_foot_len: u8 = 0,
    /// How far above the animated foot the ground cast starts, metres — the
    /// highest step a foot will climb onto.
    ray_up: f32 = 0.5,
    /// How far below the animated foot it reaches, metres.
    ray_down: f32 = 0.5,
    /// How much of the IK is applied, 0 (the clip as it is) to 1.
    weight: f32 = 1,
    /// Off: the clip plays untouched.
    enabled: bool = true,

    pub fn getLeftFoot(self: *const FootIk) []const u8 {
        return self.left_foot[0..self.left_foot_len];
    }

    pub fn getRightFoot(self: *const FootIk) []const u8 {
        return self.right_foot[0..self.right_foot_len];
    }

    /// Set the left foot's joint name (truncated at 31 bytes).
    pub fn setLeftFoot(self: *FootIk, name: []const u8) void {
        const copy_len = @min(name.len, self.left_foot.len - 1);
        @memcpy(self.left_foot[0..copy_len], name[0..copy_len]);
        self.left_foot[copy_len] = 0;
        self.left_foot_len = @intCast(copy_len);
    }

    /// Set the right foot's joint name (truncated at 31 bytes).
    pub fn setRightFoot(self: *FootIk, name: []const u8) void {
        const copy_len = @min(name.len, self.right_foot.len - 1);
        @memcpy(self.right_foot[0..copy_len], name[0..copy_len]);
        self.right_foot[copy_len] = 0;
        self.right_foot_len = @intCast(copy_len);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "left_foot", .display_name = "Left Foot", .field_type = .string, .len_field = "left_foot_len", .tooltip = "The left foot's joint name in the glTF file (its parent is the knee, the knee's the hip). Empty: none." },
    .{ .name = "right_foot", .display_name = "Right Foot", .field_type = .string, .len_field = "right_foot_len", .tooltip = "The right foot's joint name in the glTF file. Empty: none." },
    .{ .name = "ray_up", .display_name = "Ray Up", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "How far above the animated foot the ground cast starts, in metres: the highest step a foot climbs onto." },
    .{ .name = "ray_down", .display_name = "Ray Down", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "How far below the animated foot the ground cast reaches, in metres." },
    .{ .name = "weight", .display_name = "Weight", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How much of the IK is applied: 0 plays the clip untouched, 1 plants the feet." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off plays the clip untouched." },
};

pub const meta = component_meta.describe(FootIk, .{
    .name = "FootIk",
    .category = "Animation",
    .description = "Two-bone IK that plants a skinned character's feet on the ground under them (a raycast per foot).",
}, &fields);
