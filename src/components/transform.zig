//! Transform metadata — the struct itself lives in math/transform.zig.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const Transform = @import("../math/transform.zig").Transform;

pub const fields = [_]FieldDescriptor{
    .{ .name = "position", .display_name = "Position", .field_type = .vec3, .tooltip = "World-space position in metres." },
    .{ .name = "rotation", .display_name = "Rotation", .field_type = .vec4, .quaternion = true, .tooltip = "Stored as a quaternion (x, y, z, w); identity is [0, 0, 0, 1]. The inspector shows it as degrees about X, Y and Z." },
    .{ .name = "scale", .display_name = "Scale", .field_type = .vec3, .speed = 0.01, .tooltip = "Per-axis scale; 1 is unscaled." },
};

pub const meta = component_meta.describe(Transform, .{
    .name = "Transform",
    .category = "Transform",
    .description = "Position, rotation, and scale in world space.",
}, &fields);
