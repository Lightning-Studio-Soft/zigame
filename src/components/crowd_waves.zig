//! CrowdWaves — a spawn point that sends a crowd's units in waves (docs/SCALE.md → "Waves").
//!
//! The entity is WHERE: every wave appears in a disc of `radius` metres round
//! it. The fields are WHEN and HOW MANY: the first wave comes `next_in` seconds
//! after Play, then one every `interval` seconds, the first `count` units
//! strong and every later one `growth` more, until `waves` have come (0 never
//! stops). `wave` counts the waves sent so far, which is what a HUD's
//! "Wave 3" and a win condition read; `next_in` counts down to the next one.
//!
//! The crowd's side table ticks it on the CROWD's clock (`crowd/system.zig`),
//! right before each crowd step, in entity order: the spawn is part of the
//! step, the same on every machine from the same history (a lockstep game's
//! waves need no message). A world a menu has frozen sends none. `enabled`
//! off holds the schedule where it is — a game turns its waves on when the
//! players press start, and back to wave 0 by writing `wave` and `next_in`.
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

pub const CrowdWaves = struct {
    /// The entity carrying the `Crowd` the waves join; unset is the scene's
    /// first crowd (the lowest id).
    crowd: Entity = sparse_set.null_entity,
    /// Whether the schedule runs.
    enabled: bool = true,
    /// Units in the first wave.
    count: u32 = 200,
    /// Units each later wave adds to the one before.
    growth: u32 = 0,
    /// Seconds between two waves.
    interval: f32 = 30,
    /// Seconds until the next wave: what the author sets is the first wave's
    /// delay; the crowd's clock counts it down.
    next_in: f32 = 5,
    /// Metres round the entity a wave is spread over.
    radius: f32 = 5,
    /// How many waves come; 0 never stops.
    waves: u32 = 0,
    /// Waves sent so far.
    wave: u32 = 0,

    /// Units the next wave brings: `count + growth × wave`, saturating.
    pub fn nextSize(self: *const CrowdWaves) u32 {
        const extra = @as(u64, self.growth) * self.wave;
        return @intCast(@min(@as(u64, self.count) + extra, @as(u64, max_wave)));
    }

    /// Whether every wave has come.
    pub fn finished(self: *const CrowdWaves) bool {
        return self.waves != 0 and self.wave >= self.waves;
    }
};

/// The most units one wave brings (a crowd's own capacity bounds it again).
pub const max_wave: u32 = 1_000_000;

pub const fields = [_]FieldDescriptor{
    .{ .name = "crowd", .display_name = "Crowd", .field_type = .entity, .tooltip = "The entity with the Crowd these waves join; unset is the scene's first crowd." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Whether the schedule runs; off holds it where it is (a game turns it on at start)." },
    .{ .name = "count", .display_name = "Count", .field_type = .int, .min = 0, .max = 1_000_000, .tooltip = "Units in the first wave, spread round this entity." },
    .{ .name = "growth", .display_name = "Growth", .field_type = .int, .min = 0, .max = 1_000_000, .tooltip = "Units each later wave adds to the one before." },
    .{ .name = "interval", .display_name = "Interval", .field_type = .float, .min = 0.1, .max = 3600, .speed = 0.5, .tooltip = "Seconds between two waves." },
    .{ .name = "next_in", .display_name = "Next In", .field_type = .float, .min = 0, .max = 3600, .speed = 0.5, .tooltip = "Seconds until the next wave: authored, the first wave's delay; while playing, the countdown." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0, .max = 1000, .speed = 0.1, .tooltip = "Metres round this entity a wave is spread over." },
    .{ .name = "waves", .display_name = "Waves", .field_type = .int, .min = 0, .max = 100_000, .tooltip = "How many waves come; 0 never stops." },
    .{ .name = "wave", .display_name = "Wave", .field_type = .int, .min = 0, .max = 100_000, .tooltip = "Waves sent so far: what a HUD shows and a win condition reads." },
};

pub const meta = component_meta.describe(CrowdWaves, .{
    .name = "CrowdWaves",
    .category = "Effects",
    .description = "A spawn point: sends a crowd's units in growing waves on a schedule, deterministically, on the crowd's own clock.",
}, &fields);

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("crowd_waves_tests.zig");
}
