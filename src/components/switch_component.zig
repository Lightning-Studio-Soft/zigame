//! **Switch** — the thing that opens the door.
//!
//! Three ways to work it, chosen with one dropdown:
//!
//! - `enter` — something matching `filter_tag` stands in its box (a pressure
//!   plate);
//! - `interact` — something matching stands in its box **and** the `interact`
//!   action is pressed (a lever);
//! - `hit` — something shot or struck it (a target). It watches this frame's
//!   `hit` events about itself, so a `Projectile` or a `Hitbox` works with no
//!   extra wiring.
//!
//! `toggle` decides whether working it flips the state or only turns it on, and
//! `link` is the name shared with the `Door`s it opens. It emits `enter` when it
//! is worked, so a click and a light are reaction rows.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const volume = @import("volume.zig");
const door_mod = @import("door.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest tag a switch filters on.
pub const max_tag_len: usize = 31;
/// How many things one switch notices at once.
pub const max_inside: usize = 4;

/// What works the switch.
pub const Trigger = enum(u8) {
    /// Standing in its box (a pressure plate).
    enter = 0,
    /// Standing in its box and pressing the interact action (a lever).
    interact = 1,
    /// Being hit (a target).
    hit = 2,
};

pub const Switch = struct {
    /// The `Door`s this opens, by their `link` name.
    link: [door_mod.max_link_len + 1]u8 = @splat(0),
    link_len: u8 = 0,
    /// What works it.
    trigger: Trigger = .enter,
    /// Half-extents of the box, in metres (`enter` and `interact`).
    size: math.Vec = .{ 0.5, 0.5, 0.5, 0 },
    /// Where the box sits relative to the entity, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Only entities carrying this `Tag` may work it; empty lets anything.
    filter_tag: [max_tag_len + 1]u8 = component_meta.fixedString(max_tag_len + 1, "player"),
    filter_tag_len: u8 = 6,
    /// The input action `interact` mode listens for.
    action: [max_tag_len + 1]u8 = component_meta.fixedString(max_tag_len + 1, "interact"),
    action_len: u8 = 8,
    /// On flips the state each time; off only ever turns it on.
    toggle: bool = true,
    /// Whether it is on. Doors follow it.
    state: bool = false,
    /// A `enter` switch that lets go when you step off it (a pressure plate you
    /// must stand on). Off leaves it where you left it.
    momentary: bool = false,
    /// Off makes it inert.
    enabled: bool = true,
    /// What happens when it is worked.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): who is standing on it.
    inside: [max_inside]Entity = @splat(sparse_set.null_entity),
    inside_count: u8 = 0,
    /// Runtime only: the interact action was already down last frame, so
    /// holding it does not flip the lever sixty times a second.
    action_held: bool = false,

    /// The tag this filters on ("" = anything).
    pub fn getFilterTag(self: *const Switch) []const u8 {
        return self.filter_tag[0..self.filter_tag_len];
    }

    /// The name of the doors this opens.
    pub fn getLink(self: *const Switch) []const u8 {
        return self.link[0..self.link_len];
    }

    /// The action `interact` mode listens for.
    pub fn getAction(self: *const Switch) []const u8 {
        return self.action[0..self.action_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "link", .display_name = "Link", .field_type = .string, .len_field = "link_len", .tooltip = "The Doors this opens, by their link name." },
    .{ .name = "trigger", .display_name = "Trigger", .field_type = .enum_field, .tooltip = "enter is a pressure plate, interact is a lever, hit is a target." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half-extents of the box in metres (enter and interact)." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the box sits relative to the entity, in metres." },
    .{ .name = "filter_tag", .display_name = "Only tag", .field_type = .string, .len_field = "filter_tag_len", .tooltip = "Only entities carrying this Tag may work it; empty lets anything." },
    .{ .name = "action", .display_name = "Action", .field_type = .string, .len_field = "action_len", .tooltip = "The input action interact mode listens for." },
    .{ .name = "toggle", .display_name = "Toggle", .field_type = .bool, .tooltip = "On flips the state each time; off only ever turns it on." },
    .{ .name = "state", .display_name = "State", .field_type = .bool, .tooltip = "Whether it is on. The linked Doors follow it." },
    .{ .name = "momentary", .display_name = "Momentary", .field_type = .bool, .tooltip = "A pressure plate that lets go when you step off it." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off makes it inert." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Switch, .{
    .name = "Switch",
    .category = "Behaviour",
    .description = "A plate, lever or target that opens every Door sharing its link name.",
}, &fields, &rows);

/// One frame of every switch.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    for (ctx.world.entitiesWith(Switch)) |entity| {
        const settings = (ctx.world.getComponent(entity, Switch) orelse continue).*;
        if (!settings.enabled) continue;

        var found: [max_inside]Entity = @splat(sparse_set.null_entity);
        var count: usize = 0;
        if (settings.trigger != .hit) {
            if (volume.boxOf(ctx.world, entity, settings.offset, settings.size)) |box| {
                count = volume.gather(ctx.world, box, settings.getFilterTag(), entity, &found);
            }
        }

        const interact_down = blk: {
            if (count == 0) break :blk false;
            for (found[0..count]) |visitor| {
                if (ctx.actionDownFor(visitor, settings.getAction())) break :blk true;
            }
            break :blk false;
        };
        const worked = switch (settings.trigger) {
            .enter => arrived(settings, found[0..count]),
            .interact => interact_down and !settings.action_held,
            .hit => wasHit(ctx, entity),
        };
        const let_go = settings.trigger == .enter and settings.momentary and count == 0 and settings.inside_count > 0;

        const target = ctx.world.getComponentMut(entity, Switch) orelse continue;
        @memcpy(target.inside[0..count], found[0..count]);
        target.inside_count = @intCast(count);
        target.action_held = interact_down;

        if (worked) {
            target.state = if (settings.toggle) !settings.state else true;
        } else if (let_go) {
            target.state = false;
        } else continue;

        const state = target.state;
        const link = settings.getLink();
        _ = door_mod.setByLink(ctx.world, link, state);
        const other = if (count > 0) found[0] else sparse_set.null_entity;
        ctx.bus.emitAbout(.enter, entity, other, if (state) 1 else 0);
    }
}

/// Whether something new is standing on the plate.
fn arrived(settings: Switch, found: []const Entity) bool {
    const previous = settings.inside[0..@min(settings.inside_count, max_inside)];
    for (found) |candidate| {
        if (!volume.contains(previous, candidate)) return true;
    }
    return false;
}

/// Whether a `hit` about this entity is on this frame's bus. The damage systems
/// run before the switches, so the event is already there.
///
/// A `hit` switch therefore needs a `Health` — something has to be able to hurt
/// it for a hit to exist — which is exactly what a shootable target is.
fn wasHit(ctx: *reactions.Context, entity: Entity) bool {
    for (ctx.bus.events()) |event| {
        if (event.kind == .hit and event.source == entity) return true;
    }
    return false;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("switch_tests.zig");
}
