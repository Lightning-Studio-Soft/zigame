//! **NightLight** — a lamp that comes on when the sun is low, and goes off in
//! the morning (docs/RENDERING.md → "Lamps at dusk"): it dims the `Light` and
//! the glow of the mesh beside it on its entity.
//!
//! It says when, and holds nothing: how bright the lamp is follows from where
//! the sun stands (`environment/daylight.zig`), so the editor shows it before
//! the game is played, and what the `Light` and the `Material` say is never
//! written over. Every field is for the eye alone. A game that has to know hears
//! `dawn` and `dusk`.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const NightLight = struct {
    /// Degrees of the sun over the horizon under which the lamp comes on.
    sun_below: f32 = 3,
    /// Degrees the sun sinks on while the lamp comes up; 0 switches it.
    fade: f32 = 0.5,
    /// Up to this many degrees later, another number for each lamp: a street
    /// comes on lamp by lamp.
    spread: f32 = 2,
    /// Under a storm's clouds it comes on by day too.
    in_storms: bool = true,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "sun_below", .display_name = "Sun Below", .field_type = .float, .min = -90.0, .max = 90.0, .speed = 0.1, .presentation = true, .tooltip = "Degrees over the horizon: with the sun lower than this the lamp comes on." },
    .{ .name = "fade", .display_name = "Fade", .field_type = .float, .min = 0.0, .max = 90.0, .speed = 0.05, .presentation = true, .tooltip = "Degrees the sun sinks on while the lamp comes up. 0 switches it." },
    .{ .name = "spread", .display_name = "Spread", .field_type = .float, .min = 0.0, .max = 90.0, .speed = 0.1, .presentation = true, .tooltip = "Each lamp up to this many degrees later than Sun Below, so that a street comes on lamp by lamp." },
    .{ .name = "in_storms", .display_name = "In Storms", .field_type = .bool, .presentation = true, .tooltip = "It comes on by day too when the Weather is a storm." },
};

pub const meta = component_meta.describe(NightLight, .{
    .name = "NightLight",
    .category = "Rendering",
    .description = "A lamp that comes on at dusk and goes off at dawn: it dims the Light and the glow of the mesh on its entity by where the sun stands.",
    .also = "street lamp lantern evening dark automatic",
}, &fields);
