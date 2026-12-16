//! **ImpactSound** — what a body sounds like when it hits something
//! (docs/PHYSICS.md → "Impact audio", docs/AUDIO.md).
//!
//! Put it on an entity with a body and name a `material` and a `clip`. A
//! contact whose impulse reaches `threshold` plays the clip once, at the
//! contact point, on `bus`, with the volume rising and the pitch falling as
//! the impulse grows toward `max_impulse`. `pairs` is the table per material
//! pair: a row naming the OTHER body's material picks the clip, volume and
//! pitch for that meeting (wood on stone, wood on metal), and either body's
//! table may hold the row. A body with no clip of its own is silent unless a
//! pair row or the other body says otherwise.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Rows one table holds.
pub const max_pairs: usize = 6;
pub const max_material_len: usize = 15;
pub const max_clip_len: usize = 127;
pub const max_bus_len: usize = 15;

/// One material pairing: what plays when this body meets `other`.
pub const Pair = struct {
    /// The other body's material.
    other: [16]u8 = @splat(0),
    other_len: u8 = 0,
    /// The clip for that meeting.
    clip: [128]u8 = @splat(0),
    clip_len: u8 = 0,
    /// A multiplier on the volume.
    volume: f32 = 1,
    /// A multiplier on the pitch.
    pitch: f32 = 1,

    pub fn setOther(self: *Pair, name: []const u8) void {
        writeText(&self.other, &self.other_len, name, max_material_len);
    }

    pub fn getOther(self: *const Pair) []const u8 {
        return self.other[0..self.other_len];
    }

    pub fn setClip(self: *Pair, path: []const u8) void {
        writeText(&self.clip, &self.clip_len, path, max_clip_len);
    }

    pub fn getClip(self: *const Pair) []const u8 {
        return self.clip[0..self.clip_len];
    }
};

const pair_fields = [_]FieldDescriptor{
    .{ .name = "other", .display_name = "Other", .field_type = .string, .len_field = "other_len", .tooltip = "The other body's material this row is for." },
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "The sound under assets/ for that meeting." },
    .{ .name = "volume", .display_name = "Volume", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .tooltip = "A multiplier on the volume for that meeting." },
    .{ .name = "pitch", .display_name = "Pitch", .field_type = .float, .min = 0.1, .max = 4.0, .speed = 0.01, .tooltip = "A multiplier on the pitch for that meeting." },
};

pub const ImpactSound = struct {
    /// What the body is made of, for the pair table (wood, stone, metal…).
    material: [16]u8 = @splat(0),
    material_len: u8 = 0,
    /// The sound under assets/ when nothing more specific applies.
    clip: [128]u8 = @splat(0),
    clip_len: u8 = 0,
    /// The impulse, newton-seconds, below which a touch is silent.
    threshold: f32 = 0.5,
    /// The impulse at which the sound is at full volume and lowest pitch.
    max_impulse: f32 = 20,
    /// The volume at `max_impulse`.
    volume: f32 = 1,
    /// The pitch at the hardest hit.
    pitch_low: f32 = 0.85,
    /// The pitch at the softest hit that still plays.
    pitch_high: f32 = 1.15,
    /// Seconds before this body may sound again.
    cooldown: f32 = 0.15,
    /// The mix bus it plays on; empty is sfx.
    bus: [16]u8 = @splat(0),
    bus_len: u8 = 0,
    /// The table per material pair.
    pairs: [max_pairs]Pair = @splat(.{}),
    pair_count: u8 = 0,

    /// Runtime only (never serialised): when it last sounded, on the kit's
    /// clock; negative for never.
    last_played: f32 = -1,

    pub fn setMaterial(self: *ImpactSound, name: []const u8) void {
        writeText(&self.material, &self.material_len, name, max_material_len);
    }

    /// The material, or `default` when none is named.
    pub fn getMaterial(self: *const ImpactSound) []const u8 {
        return if (self.material_len == 0) "default" else self.material[0..self.material_len];
    }

    pub fn setClip(self: *ImpactSound, path: []const u8) void {
        writeText(&self.clip, &self.clip_len, path, max_clip_len);
    }

    pub fn getClip(self: *const ImpactSound) []const u8 {
        return self.clip[0..self.clip_len];
    }

    pub fn setBus(self: *ImpactSound, name: []const u8) void {
        writeText(&self.bus, &self.bus_len, name, max_bus_len);
    }

    /// The bus, or `sfx` when none is named.
    pub fn getBus(self: *const ImpactSound) []const u8 {
        return if (self.bus_len == 0) "sfx" else self.bus[0..self.bus_len];
    }

    /// The rows in use.
    pub fn pairSlice(self: *const ImpactSound) []const Pair {
        return self.pairs[0..@min(self.pair_count, max_pairs)];
    }

    /// The row for meeting `other`, if the table has one.
    pub fn pairFor(self: *const ImpactSound, other: []const u8) ?*const Pair {
        for (self.pairSlice()) |*pair| {
            if (std.ascii.eqlIgnoreCase(pair.getOther(), other)) return pair;
        }
        return null;
    }
};

fn writeText(buffer: []u8, length: *u8, text: []const u8, capacity: usize) void {
    const count = @min(text.len, capacity);
    @memcpy(buffer[0..count], text[0..count]);
    buffer[count] = 0;
    length.* = @intCast(count);
}

pub const fields = [_]FieldDescriptor{
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "What the body is made of, for the pair table (wood, stone, metal); empty is default." },
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "The sound under assets/ when no pair row applies; empty plays nothing of its own." },
    .{ .name = "threshold", .display_name = "Threshold", .field_type = .float, .min = 0.0, .max = 1.0e6, .speed = 0.05, .tooltip = "The impulse in newton-seconds below which a touch is silent." },
    .{ .name = "max_impulse", .display_name = "Max Impulse", .field_type = .float, .min = 0.001, .max = 1.0e6, .speed = 0.5, .tooltip = "The impulse at which the sound is at full volume and its lowest pitch." },
    .{ .name = "volume", .display_name = "Volume", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .tooltip = "The volume at the hardest hit." },
    .{ .name = "pitch_low", .display_name = "Pitch Low", .field_type = .float, .min = 0.1, .max = 4.0, .speed = 0.01, .tooltip = "The pitch at the hardest hit (lower sounds heavier)." },
    .{ .name = "pitch_high", .display_name = "Pitch High", .field_type = .float, .min = 0.1, .max = 4.0, .speed = 0.01, .tooltip = "The pitch at the softest hit that still plays." },
    .{ .name = "cooldown", .display_name = "Cooldown", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds before this body may sound again, so a bounce is not two hits." },
    .{ .name = "bus", .display_name = "Bus", .field_type = .string, .len_field = "bus_len", .tooltip = "The mix bus it plays on; empty is sfx." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "pairs",
        .display_name = "Pairs",
        .row_name = "Pair",
        .count_field = "pair_count",
        .fields = &pair_fields,
        .tooltip = "The table per material pair: what plays when this body meets one of the named materials (either body's table may hold the row).",
    },
};

pub const meta = component_meta.describeWithRows(ImpactSound, .{
    .name = "ImpactSound",
    .category = "Audio",
    .description = "Plays a clip per hit past a threshold, by material pair, louder and lower the harder the hit.",
}, &fields, &rows);

test {
    std.testing.refAllDecls(@This());
}
