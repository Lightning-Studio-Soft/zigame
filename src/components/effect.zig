//! **Effect** — an effect this entity plays: a fire on a torch, a portal, the
//! trail of a blade (docs/EFFECTS.md).
//!
//! The effect itself — its emitters, lights, sounds — is a file,
//! `effects/<name>.effect.json`, that any number of entities share, or one of
//! the engine's ready set. This component says which, whether it plays, and
//! what this copy changes: its size, its colour, its settings.
//!
//! `playing`, `age` and `starts` are the whole of its state, so a save, a
//! rollback and a player who joins late find a fire burning and an explosion
//! half over. The particles are not state: nobody saves, hashes or sends one
//! (`effects/system.zig` makes them from the seed).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Entity = sparse_set.Entity;

/// Bytes of the effect's name, the NUL included.
pub const name_capacity: usize = 96;
/// Bytes of a setting's name, the NUL included.
pub const setting_capacity: usize = 32;
/// Settings one entity changes: as many as an effect file may declare.
pub const max_settings: usize = 8;

/// What the host of an online game last said of an effect, on the machine of
/// a player it tells (`effects/placed.zig`).
pub const Told = extern struct {
    by_host: bool = false,
    /// Its `age` is the host's, too.
    with_age: bool = false,
    playing: bool = false,
    starts: u8 = 0,
    /// The last of its starts that was shown here.
    shown: u8 = 0,
};

/// One setting of the effect's file, as this entity has it.
pub const Setting = struct {
    name: [setting_capacity]u8 = @splat(0),
    name_len: u8 = 0,
    /// Its number, for a setting that is one.
    value: f32 = 1,
    /// Its colour, for a setting that is one.
    color: math.Vec = .{ 1, 1, 1, 1 },

    pub fn getName(self: *const Setting) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *Setting, text: []const u8) void {
        self.name_len = store(&self.name, text);
    }
};

pub const Effect = struct {
    /// Which effect: `fire` is `effects/fire.effect.json`, or the ready one of
    /// that name when the project has no such file.
    effect: [name_capacity]u8 = @splat(0),
    effect_len: u8 = 0,
    /// Whether it plays. One that ends by itself turns this off at its end;
    /// turning it on again plays it again.
    playing: bool = true,
    /// How large it is: 2 is twice as large in every way.
    size: f32 = 1,
    /// How fast its time runs.
    speed: f32 = 1,
    /// How strong it is, for a file with a `strength` setting.
    strength: f32 = 1,
    /// Its main colour, for a file with a `color` setting. Alpha 0 is the
    /// file's own colour.
    color: math.Vec = .{ 1, 1, 1, 0 },
    /// Where it is, in this entity's own directions, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// What a beam ends at and a pull draws towards; empty is the place the
    /// file names.
    target: Entity = sparse_set.null_entity,
    /// How much of the wind of the scene's `Weather` it is in; 0 is indoors.
    weather_wind: f32 = 1,
    /// Its dice; 0 rolls them from the entity and the start.
    seed: i32 = 0,
    /// Seconds an effect that ends by itself has played.
    age: f32 = 0,
    /// Which of its starts this is, and after 255 from 0 again: how another
    /// machine sees that it started anew while the last one could still be
    /// seen.
    starts: u8 = 0,
    /// The file's other settings, by name.
    settings: [max_settings]Setting = @splat(.{}),
    setting_count: u8 = 0,
    /// Runtime only (never serialised): its `age` when the last tick was over,
    /// below 0 while it was off, and what it played then.
    was: f32 = -1,
    was_stamp: u64 = 0,
    /// Runtime only, too: the last of its starts that this machine's own game
    /// began; and what the host says.
    begun: u8 = 0,
    told: Told = .{},

    pub fn getEffect(self: *const Effect) []const u8 {
        return self.effect[0..self.effect_len];
    }

    pub fn setEffect(self: *Effect, name: []const u8) void {
        self.effect_len = store(&self.effect, name);
    }

    /// The settings this entity changes, as written.
    pub fn settingList(self: *const Effect) []const Setting {
        return self.settings[0..@min(self.setting_count, max_settings)];
    }

    /// The row of setting `name`, made when there is none; null when every
    /// row is taken.
    pub fn settingRow(self: *Effect, name: []const u8) ?*Setting {
        for (self.settings[0..@min(self.setting_count, max_settings)]) |*row| {
            if (std.mem.eql(u8, row.getName(), name)) return row;
        }
        if (self.setting_count >= max_settings) return null;
        const row = &self.settings[self.setting_count];
        row.* = .{};
        row.setName(name);
        self.setting_count += 1;
        return row;
    }

    /// Play it from its start, whether it plays now or not.
    pub fn restart(self: *Effect) void {
        self.playing = true;
        self.age = 0;
    }
};

fn store(buffer: []u8, text: []const u8) u8 {
    const kept = @min(text.len, buffer.len - 1);
    @memset(buffer, 0);
    @memcpy(buffer[0..kept], text[0..kept]);
    return @intCast(kept);
}

const setting_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "A setting the effect's file declares (`zigame effect <project> show <name>` lists them)." },
    .{ .name = "value", .display_name = "Value", .field_type = .float, .min = -1.0e6, .max = 1.0e6, .speed = 0.05, .tooltip = "Its number, for a setting that is a number." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .omit_default = true, .tooltip = "What it is, for a setting that is a colour." },
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "effect", .display_name = "Effect", .field_type = .string, .len_field = "effect_len", .tooltip = "Which effect: `fire` is effects/fire.effect.json of the project, or the engine's ready one of that name." },
    .{ .name = "playing", .display_name = "Playing", .field_type = .bool, .tooltip = "Whether it plays. One that ends by itself turns this off; turning it on plays it again." },
    .{ .name = "size", .display_name = "Size", .field_type = .float, .min = 0.001, .max = 1000.0, .speed = 0.02, .tooltip = "How large it is: 2 is twice as large in every way." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.0, .max = 32.0, .speed = 0.02, .tooltip = "How fast its time runs: 0.5 is slow motion, 0 holds it still." },
    .{ .name = "strength", .display_name = "Strength", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.02, .tooltip = "How strong it is, when its file has a `strength` setting: 2 is twice as much." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "Its main colour, when its file has a `color` setting. Alpha 0 keeps the file's own." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where it is on this entity, in metres, turned with it." },
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "What a beam ends at and a pull draws towards. Empty is the place its file names." },
    .{ .name = "weather_wind", .display_name = "Weather Wind", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "How much of the scene's Weather wind carries its smoke and leans its flames. 0 is indoors." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .min = 0, .max = 2147483647, .speed = 1.0, .tooltip = "Its dice: two with the same seed look the same. 0 gives each entity its own, new ones every time." },
    .{ .name = "age", .display_name = "Age", .field_type = .float, .min = 0.0, .max = 1.0e6, .speed = 0.05, .omit_default = true, .tooltip = "Seconds an effect that ends by itself has played. Set by the engine; write 0 to start it again." },
    .{ .name = "starts", .display_name = "Starts", .field_type = .int, .min = 0, .max = 255, .speed = 1.0, .omit_default = true, .sent_with = "playing", .tooltip = "Which of its starts this is, and after 255 from 0 again. Set by the engine, and sent with Playing: so every player sees a hit that comes while the last one is still fading." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "settings",
        .display_name = "Settings",
        .tooltip = "What this copy changes of the effect's file, by the names the file declares.",
        .row_name = "Setting",
        .fields = &setting_fields,
        .count_field = "setting_count",
        .omit_default = true,
    },
};

pub const meta = component_meta.describeWithRows(Effect, .{
    .name = "Effect",
    .category = "Effects",
    .description = "Plays an effect: fire, smoke, magic, a portal, a weapon's trail. The effect is a file, effects/<name>.effect.json, or one of the engine's ready set (docs/EFFECTS.md).",
    .also = "fire smoke sparks explosion blast flames campfire torch spell vfx particles",
}, &fields, &rows);

test {
    _ = @import("effect_tests.zig");
}
