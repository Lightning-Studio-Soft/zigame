//! **SaveTrigger** — the pillar you walk into that saves the game
//! (docs/PROJECT_FORMAT.md → "Saves").
//!
//! A box like `Checkpoint`'s. When something the filter accepts walks in, the
//! game is written to (or read from) a slot, and `saved` / `loaded` is emitted
//! about this entity so a reaction row can play a chime and light it up. Set
//! `now` from a reaction or the drawer to fire it without anyone walking in —
//! that is the "save on quit" button.
//!
//! It runs at the very end of the behaviour phase, after everything else has
//! moved and reacted, so the state it writes down is the state the player just
//! left the frame in. The write itself happens **after** the tick: the host
//! performs `ctx.requestedSave()` once the world is no longer being walked,
//! exactly like a `load_scene` reaction (`components/reactions.zig`).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const volume = @import("volume.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest tag it filters on.
pub const max_tag_len: usize = 31;
/// How many things it notices at once.
pub const max_inside: usize = 4;
/// Longest slot name (the save layer's own limit).
pub const max_slot_len: usize = reactions.max_slot_len;

/// Whether walking in writes the game or reads it back.
pub const Mode = enum(u8) {
    /// Write the game to the slot.
    save = 0,
    /// Read the slot back into the game.
    load = 1,
};

/// The events it emits, by name.
pub const saved_event = "saved";
pub const loaded_event = "loaded";

pub const SaveTrigger = struct {
    /// Which slot. Empty is `quick`.
    slot: [max_slot_len + 1]u8 = component_meta.fixedString(max_slot_len + 1, "quick"),
    slot_len: u8 = 5,
    /// Save the game, or load it back.
    mode: Mode = .save,
    /// Half-extents of the box, in metres.
    size: math.Vec = .{ 0.5, 1, 0.5, 0 },
    /// Where the box sits relative to the entity, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Only entities carrying this `Tag` set it off. Empty is anything.
    filter_tag: [max_tag_len + 1]u8 = component_meta.fixedString(max_tag_len + 1, "player"),
    filter_tag_len: u8 = 6,
    /// Seconds before the same entity can set it off again, so standing in a
    /// save point does not write sixty files a second.
    cooldown: f32 = 2.0,
    /// Fire once right now, whoever is or is not standing in it — the "save
    /// and quit" button, from the drawer or a reaction row's `set_field`.
    now: bool = false,
    /// Off makes it an ornament.
    enabled: bool = true,
    /// What happens on `saved` / `loaded`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): who is standing in it.
    inside: [max_inside]Entity = @splat(sparse_set.null_entity),
    inside_count: u8 = 0,
    /// Runtime only: seconds left before it will fire again.
    cooling: f32 = 0,

    /// The slot ("" means `quick`).
    pub fn getSlot(self: *const SaveTrigger) []const u8 {
        return self.slot[0..self.slot_len];
    }

    /// The tag it filters on ("" = anything).
    pub fn getFilterTag(self: *const SaveTrigger) []const u8 {
        return self.filter_tag[0..self.filter_tag_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "slot", .display_name = "Slot", .field_type = .string, .len_field = "slot_len", .tooltip = "Which save slot to write or read. Empty is quick. Letters, digits, . - and _ only." },
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "save writes the game to the slot; load reads it back." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half-extents of the box in metres." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the box sits relative to the entity, in metres." },
    .{ .name = "filter_tag", .display_name = "Only tag", .field_type = .string, .len_field = "filter_tag_len", .tooltip = "Only entities carrying this Tag set it off. Empty is anything." },
    .{ .name = "cooldown", .display_name = "Cooldown", .field_type = .float, .min = 0.0, .max = 600.0, .speed = 0.1, .tooltip = "Seconds before it fires again, so standing in a save point writes one file and not sixty." },
    .{ .name = "now", .display_name = "Now", .field_type = .bool, .tooltip = "Fire once right now, whoever is standing in it: the save-and-quit button." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off makes it an ornament." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(SaveTrigger, .{
    .name = "SaveTrigger",
    .category = "Behaviour",
    .description = "Saves the game (or loads it) when something walks into its box, and emits saved or loaded.",
}, &fields, &rows);

/// Notice arrivals and ask the host for the save. Nothing here touches a file:
/// the request is performed once the tick is over.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    for (ctx.world.entitiesWith(SaveTrigger)) |entity| {
        const settings = (ctx.world.getComponent(entity, SaveTrigger) orelse continue).*;
        if (ctx.showsOnly(entity, meta.name)) continue;
        var found: [max_inside]Entity = @splat(sparse_set.null_entity);
        var count: usize = 0;
        var fire = settings.now;
        var cooling = @max(settings.cooling - dt, 0);

        if (settings.enabled and cooling <= 0) {
            if (volume.boxOf(ctx.world, entity, settings.offset, settings.size)) |box| {
                count = volume.gather(ctx.world, box, settings.getFilterTag(), entity, &found);
                const previous = @min(settings.inside_count, max_inside);
                for (found[0..count]) |candidate| {
                    if (volume.contains(settings.inside[0..previous], candidate)) continue;
                    fire = true;
                }
            }
        } else if (settings.enabled) {
            // Still cooling: keep track of who is inside so leaving and coming
            // back is a new arrival rather than a silent one.
            if (volume.boxOf(ctx.world, entity, settings.offset, settings.size)) |box| {
                count = volume.gather(ctx.world, box, settings.getFilterTag(), entity, &found);
            }
        }

        if (fire and settings.enabled) {
            ctx.requestSave(settings.getSlot(), settings.mode == .load);
            var event = reactions.Event{ .kind = .custom, .source = entity, .other = sparse_set.null_entity };
            event.setName(if (settings.mode == .load) loaded_event else saved_event);
            ctx.bus.emit(event);
            cooling = settings.cooldown;
        }

        const trigger = ctx.world.getComponentMut(entity, SaveTrigger) orelse continue;
        @memcpy(trigger.inside[0..count], found[0..count]);
        trigger.inside_count = @intCast(count);
        trigger.cooling = cooling;
        if (fire) trigger.now = false;
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("save_trigger_tests.zig");
}
