//! AudioListener — the ears.
//!
//! Exactly one entity is heard from: the first with an `active` listener, whose
//! `Transform` gives the position and the facing every spatial `AudioSource` is
//! mixed against. Put it on the camera, or on the player when the camera is
//! free. Without one, spatial sources are still audible — from the origin,
//! facing -Z — and a warning says so once. See `docs/AUDIO.md`.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const AudioListener = struct {
    /// Whether these are the ears. Turn it off to hand over to another
    /// listener without deleting this one.
    active: bool = true,
    /// Final gain over everything, after the per-bus volumes: the game's master
    /// slider. 0 is silence, 1 is unchanged.
    master_volume: f32 = 1.0,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "active", .display_name = "Active", .field_type = .bool, .tooltip = "Whether the world is heard from this entity. The first active listener wins." },
    .{ .name = "master_volume", .display_name = "Master Volume", .field_type = .float, .min = 0.0, .max = 2.0, .speed = 0.01, .tooltip = "Gain over every bus: the master slider. 0 is silence." },
};

pub const meta = component_meta.describe(AudioListener, .{
    .name = "AudioListener",
    .category = "Audio",
    .description = "The ears: spatial sounds are mixed relative to this entity's Transform.",
}, &fields);
