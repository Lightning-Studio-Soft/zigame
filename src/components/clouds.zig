//! **Clouds** — the clouds of the scene's sky, in an artist's words
//! (docs/RENDERING.md → "Clouds"): how much of the sky they cover, what kind
//! they are, and between which heights they stand.
//!
//! For the eye alone: every field is presentation and nothing of the game reads
//! one. With a `Weather` beside it these are the clouds of its clear end: rain
//! closes the sky over them, and they are back when it has passed
//! (`environment/clouds.zig`). The lowest entity id wins, as with `Environment`.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const Clouds = struct {
    /// How much of the sky is behind them: 0 none, 1 closed.
    coverage: f32 = 0.45,
    /// 0 a flat sheet, 0.5 heaps, 1 towers.
    kind: f32 = 0.5,
    /// Metres over the ground where they begin, and where the tallest end.
    bottom: f32 = 1200,
    top: f32 = 3200,
    /// How thick they are to the light: 1 as clouds are.
    density: f32 = 1,
    color: math.Vec = .{ 1, 1, 1, 1 },
    /// How frayed their edges are: 0 smooth.
    detail: f32 = 0.5,
    /// Metres a second they drift along X and Z. A `Weather`'s wind takes its
    /// place.
    wind: math.Vec = .{ 6, 0, 0, 0 },
    seed: i32 = 1,
    /// Thin ice clouds far over them: 0 none.
    high_clouds: f32 = 0.25,
    /// How dark their shadow is on the land: 0 casts none.
    shadow: f32 = 1,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "coverage", .display_name = "Coverage", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = "How much of the sky they cover: 0 none, 1 closed." },
    .{ .name = "kind", .display_name = "Kind", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = "0 is a flat sheet, 0.5 heaps, 1 towers." },
    .{ .name = "bottom", .display_name = "Bottom", .field_type = .float, .min = 0.0, .max = 20000.0, .speed = 10.0, .presentation = true, .tooltip = "Metres over the ground where they begin; over a Planet's ground when there is one." },
    .{ .name = "top", .display_name = "Top", .field_type = .float, .min = 0.0, .max = 30000.0, .speed = 10.0, .presentation = true, .tooltip = "Metres over the ground where the tallest end: more than Bottom." },
    .{ .name = "density", .display_name = "Density", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .presentation = true, .tooltip = "How thick they are to the light: 1 as clouds are, less for mist." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .presentation = true, .tooltip = "What they send back of the light that falls on them; white as clouds are." },
    .{ .name = "detail", .display_name = "Detail", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = "How frayed their edges are: 0 smooth." },
    .{ .name = "wind", .display_name = "Wind", .field_type = .vec3, .min = -200.0, .max = 200.0, .speed = 0.1, .presentation = true, .tooltip = "Metres a second they drift along X and Z. The wind of a Weather takes its place." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .presentation = true, .tooltip = "Another number, another sky." },
    .{ .name = "high_clouds", .display_name = "High Clouds", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = "Thin ice clouds far over them: 0 none." },
    .{ .name = "shadow", .display_name = "Shadow", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = "How dark their shadow is on the land: 0 casts none." },
};

pub const meta = component_meta.describe(Clouds, .{
    .name = "Clouds",
    .category = "Rendering",
    .description = "The clouds of the scene's sky: coverage, kind (a sheet, heaps, towers), heights, colour, drift and shadow. One per scene; a Weather brings its own over them.",
    .also = "cloudy overcast",
}, &fields);

/// The entity whose clouds count, or null when no entity has any.
pub fn owner(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(Clouds)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// The scene's clouds, read-only, or null when it has none.
pub fn active(world: *const World) ?*const Clouds {
    return world.getComponent(owner(world) orelse return null, Clouds);
}
