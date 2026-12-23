//! Occluder — marks a wall or a floor as something that hides what is
//! behind it, so the renderer can leave those things out of its draw lists
//! altogether (docs/RENDERING.md → "Occlusion culling").
//!
//! Only a `MeshRenderer` drawing the `cube` or `plane` primitive can be an
//! occluder: their boxes ARE their meshes, so what the occlusion buffer
//! marks is exactly what the GPU draws. On anything else — a sphere, a
//! glTF model, a see-through or cut-out material — the marker is ignored
//! (and `zigame check` says so). Occlusion never changes the picture: a
//! thing is dropped only where the depth test would have hidden all of it.
//!
//! Most scenes need none: whatever stands before a mesh hides it, with nothing
//! marked (docs/RENDERING.md → "What hides what"). A marker is for what the CPU
//! still does for the sprites, particles, decals and characters behind a wall.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const Occluder = struct {
    /// Off: this entity hides nothing from the draw lists (it still draws).
    enabled: bool = true,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off: hides nothing from the draw lists (it still draws)." },
};

pub const meta = component_meta.describe(Occluder, .{
    .name = "Occluder",
    .category = "Rendering",
    .description = "Marks an opaque cube or plane (a wall, a floor) as hiding what is behind it from the draw lists.",
}, &fields);
