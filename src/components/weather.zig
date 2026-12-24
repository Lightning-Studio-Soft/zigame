//! **Weather** — what the sky does to the game (docs/RENDERING.md → "Weather"):
//! a kind, how strong it is, and how long it takes to come over the land.
//!
//! It is state of the game and not a picture: `environment/weather.zig` moves it
//! in the tick, from the seed and nothing of the computer, so it is the same on
//! every machine, in a replay and after a load. Everything the next tick needs
//! is a field with a descriptor for that reason: a save, a rollback and a player
//! who joins late carry on from the middle of a change. A script changes the
//! weather by writing `kind`, and reads `wetness` to make a road slippery.
//!
//! The lowest entity id wins, as with `Environment`.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// What the weather is, or is on its way to.
pub const Kind = enum(u8) {
    clear = 0,
    cloudy = 1,
    overcast = 2,
    rain = 3,
    storm = 4,
    snow = 5,
    fog = 6,
    sandstorm = 7,
};

/// What it may turn into by itself (`changes_minutes`), and whether snow melts.
pub const Climate = enum(u8) {
    /// Rain and storms; snow that lies melts when it stops.
    mild = 0,
    /// Snow in the place of rain, and it stays.
    cold = 1,
    /// Sandstorms in the place of rain.
    dry = 2,
};

pub const Weather = struct {
    kind: Kind = .clear,
    /// How strong it is: 0 is clear weather, 1 all of the kind.
    intensity: f32 = 1,
    /// Seconds a change takes.
    blend_seconds: f32 = 20,
    /// Metres a second; 0 is the kind's own.
    wind: f32 = 0,
    /// The way the wind blows, over the ground (its length means nothing).
    wind_direction: math.Vec = .{ 1, 0, 0, 0 },
    /// Minutes between changes it makes by itself; 0 changes only when told.
    changes_minutes: f32 = 0,
    climate: Climate = .mild,
    seed: i32 = 1,
    /// Whether it is heard.
    sound: bool = true,

    /// How far the change is: 0 just begun, 1 all there.
    change: f32 = 1,
    /// How wet the ground is: 0 dry, 1 soaked.
    wetness: f32 = 0,
    /// Metres of snow that lie.
    snow_depth: f32 = 0,

    // What it is at this moment, between two kinds (`environment/weather.zig`).
    /// Whether the fields below hold anything yet: a scene begins with its
    /// weather there, not on the way to it.
    begun: bool = false,
    /// The kind the change under way goes to.
    heading: Kind = .clear,
    /// Cover, height of the clouds, darkness, fog per metre.
    now_sky: math.Vec = .{ 0, 0, 0, 0 },
    /// Rain, snow, sand, lightning.
    now_fall: math.Vec = .{ 0, 0, 0, 0 },
    /// Metres a second along X and Z, and how far it has carried the gusts.
    now_wind: math.Vec = .{ 0, 0, 0, 0 },
    /// Ticks since it began: when lightning strikes.
    age: u32 = 0,
    /// Changes it has made by itself.
    turn: u32 = 0,
    /// Seconds until the next.
    until_change: f32 = 0,
};

const now_section = "Right now";

pub const fields = [_]FieldDescriptor{
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "clear, cloudy, overcast, rain, storm, snow, fog or sandstorm. Write it while playing and the weather changes over Blend Seconds." },
    .{ .name = "intensity", .display_name = "Intensity", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How strong it is: 0.2 is a drizzle, 1 is pouring." },
    .{ .name = "blend_seconds", .display_name = "Blend Seconds", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 0.5, .tooltip = "Seconds a change takes. 0 changes at once." },
    .{ .name = "wind", .display_name = "Wind", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.1, .tooltip = "Metres a second. 0 is the kind's own: 2 when clear, 14 in a storm." },
    .{ .name = "wind_direction", .display_name = "Wind Direction", .field_type = .vec3, .min = -1.0, .max = 1.0, .speed = 0.01, .tooltip = "The way it blows, along X and Z. Its length means nothing." },
    .{ .name = "changes_minutes", .display_name = "Changes Minutes", .field_type = .float, .min = 0.0, .max = 1440.0, .speed = 0.1, .tooltip = "Minutes, about, between changes it makes by itself, always the same ones for one Seed. 0 changes only when told." },
    .{ .name = "climate", .display_name = "Climate", .field_type = .enum_field, .tooltip = "What it may turn into by itself: mild rains, cold snows and the snow stays, dry has sandstorms." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .tooltip = "Another seed, other changes, gusts and lightning." },
    .{ .name = "sound", .display_name = "Sound", .field_type = .bool, .presentation = true, .tooltip = "Rain, wind, sand and thunder are heard, on the bus named ambient, else on sfx." },
    .{ .name = "change", .display_name = "Change", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .section = now_section, .tooltip = "How far the change is: 0 just begun, 1 all there. The engine moves it." },
    .{ .name = "wetness", .display_name = "Wetness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .section = now_section, .tooltip = "How wet the ground is: 0 dry, 1 soaked. Rain wets it in under a minute; it dries in minutes." },
    .{ .name = "snow_depth", .display_name = "Snow Depth", .field_type = .float, .min = 0.0, .max = 0.5, .speed = 0.005, .omit_default = true, .section = now_section, .tooltip = "Metres of snow that lie. A new number is a snowed-on scene from the start." },
    .{ .name = "begun", .display_name = "Begun", .field_type = .bool, .omit_default = true, .section = now_section, .tooltip = "The engine's own: whether the fields below hold anything yet." },
    .{ .name = "heading", .display_name = "Heading", .field_type = .enum_field, .omit_default = true, .section = now_section, .tooltip = "The engine's own: the kind the change goes to." },
    .{ .name = "now_sky", .display_name = "Sky Now", .field_type = .vec4, .omit_default = true, .section = now_section, .tooltip = "The engine's own: how much is covered, how high the clouds are, how dark, fog per metre." },
    .{ .name = "now_fall", .display_name = "Falling Now", .field_type = .vec4, .omit_default = true, .section = now_section, .tooltip = "The engine's own: rain, snow, sand and lightning, each 0 to 1." },
    .{ .name = "now_wind", .display_name = "Wind Now", .field_type = .vec4, .omit_default = true, .section = now_section, .tooltip = "The engine's own: metres a second along X and Z, and how far the gusts have come." },
    .{ .name = "age", .display_name = "Age", .field_type = .int, .omit_default = true, .section = now_section, .tooltip = "The engine's own: ticks since it began." },
    .{ .name = "turn", .display_name = "Turn", .field_type = .int, .omit_default = true, .section = now_section, .tooltip = "The engine's own: changes made by itself." },
    .{ .name = "until_change", .display_name = "Until Change", .field_type = .float, .omit_default = true, .section = now_section, .tooltip = "The engine's own: seconds until the next change it makes by itself." },
};

pub const meta = component_meta.describe(Weather, .{
    .name = "Weather",
    .category = "Rendering",
    .description = "The scene's weather: clear, cloudy, overcast, rain, storm, snow, fog or sandstorm, with wind. Game state: a script writes kind and reads wetness and snow_depth.",
    .also = "climate raining snowing foggy thunder lightning wet",
}, &fields);

/// The entity carrying the scene's `Weather`: the lowest id, or null.
pub fn owner(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(Weather)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// How many the world holds (one is drawn).
pub fn count(world: *const World) usize {
    return world.entitiesWith(Weather).len;
}

/// The scene's weather, read-only, or null when it has none.
pub fn active(world: *const World) ?*const Weather {
    return world.getComponent(owner(world) orelse return null, Weather);
}
