//! ReflectionProbe — a local reflection: what a camera at the entity sees
//! in every direction, captured once and reflected by every surface whose
//! entity stands inside the probe's box, instead of the sky
//! (docs/RENDERING.md → "Reflection probes").
//!
//! A metal crate indoors mirrors the sky without one; inside a probe it
//! mirrors the room. The capture is six renders of the scene from the
//! entity's position (one per cube face), filtered into a roughness chain the
//! way the sky's image-based lighting is, and it is taken again only when the
//! probe moves or one of its fields changes — or every frame with `realtime`
//! (six renders a frame: for a probe that must follow moving things). A
//! scene without a `ReflectionProbe` renders exactly as before.
//!
//! Which probe a surface uses is decided per ENTITY by its position: the
//! smallest box holding it. There is no blending between two probes or at a
//! box's edge — an object crossing the boundary switches.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const ReflectionProbe = struct {
    /// The box of influence in metres before `Transform.scale`, centred on
    /// the entity: an entity whose position lies inside reflects this probe.
    size: math.Vec = .{ 10, 10, 10, 0 },
    /// Multiplies the reflection (and, without an `Environment`, the
    /// ambient light the probe gives).
    intensity: f32 = 1,
    /// Pixels a side of each captured cube face (16..512).
    resolution: u32 = 128,
    /// Capture every frame, not only when the probe changes: six extra
    /// renders a frame.
    realtime: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .min = 0.01, .max = 100000.0, .speed = 0.1, .tooltip = "The box of influence in metres, centred on the entity: entities inside it reflect this probe." },
    .{ .name = "intensity", .display_name = "Intensity", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.01, .tooltip = "Multiplies the reflection." },
    .{ .name = "resolution", .display_name = "Resolution", .field_type = .int, .min = 16.0, .max = 512.0, .tooltip = "Pixels a side of each captured cube face (16..512)." },
    .{ .name = "realtime", .display_name = "Realtime", .field_type = .bool, .tooltip = "Capture every frame (six extra renders a frame), not only when the probe changes." },
};

pub const meta = component_meta.describe(ReflectionProbe, .{
    .name = "ReflectionProbe",
    .category = "Rendering",
    .description = "A local reflection captured at the entity, reflected instead of the sky by what stands in its box.",
}, &fields);
