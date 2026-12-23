//! **InputContext** — what a player is doing, for the input map's contexts
//! (docs/PROJECT_FORMAT.md -> "Contexts").
//!
//! ```json
//! "InputContext": { "on": "driving", "player": 1 }
//! ```
//!
//! `project.json` says what the buttons do in each context; this says which
//! contexts are on. It lives in the world like everything else the game
//! decides, so a save, a rewind and every peer of a match have it, and it goes
//! when its entity does. Usually nobody writes one by hand: an `enter_context`
//! row and `zigame.input.enter_context` make it where it is needed (`set`).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const action_context = @import("../runtime/action_context.zig");
const player_slot = @import("player_slot.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
const World = world_mod.World;
const Entity = sparse_set.Entity;
const PlayerSlot = player_slot.PlayerSlot;

/// Longest list of names.
pub const max_list_len: usize = 95;
/// Players from 1.
pub const max_players: u8 = player_slot.max_players;

pub const InputContext = struct {
    /// The contexts it turns on, commas between them.
    on: [max_list_len + 1]u8 = @splat(0),
    on_len: u8 = 0,
    /// Those it turns off that start on (`"on": true` in the input map).
    off: [max_list_len + 1]u8 = @splat(0),
    off_len: u8 = 0,
    /// Whose: a player from 1; 0 is the player this entity or one above it
    /// belongs to (`PlayerSlot`), else player 1.
    player: u8 = 0,

    pub fn getOn(self: *const InputContext) []const u8 {
        return self.on[0..self.on_len];
    }

    pub fn getOff(self: *const InputContext) []const u8 {
        return self.off[0..self.off_len];
    }

    pub fn setOn(self: *InputContext, text: []const u8) void {
        ui_common.setString(&self.on, &self.on_len, text);
    }

    pub fn setOff(self: *InputContext, text: []const u8) void {
        ui_common.setString(&self.off, &self.off_len, text);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "on", .display_name = "On", .field_type = .string, .len_field = "on_len", .tooltip = "The contexts of the input map this turns on for the player: driving, or several with commas between them." },
    .{ .name = "off", .display_name = "Off", .field_type = .string, .len_field = "off_len", .tooltip = "Contexts it turns off that are on when play starts (\"on\": true in project.json)." },
    .{ .name = "player", .display_name = "Player", .field_type = .int, .min = 0, .max = @floatFromInt(player_slot.max_players), .tooltip = "Whose buttons, from 1. 0 is the player this entity belongs to (its PlayerSlot, or one above it), else player 1." },
};

pub const meta = component_meta.describe(InputContext, .{
    .name = "InputContext",
    .category = "Behaviour",
    .description = "What a player is doing, for the input map's contexts: while driving is on, the driving actions have the buttons. An enter_context row and zigame.input.enter_context set it.",
}, &fields);

/// Whose contexts the component on `entity` are.
pub fn playerOf(world: *const World, entity: Entity, context: *const InputContext) u8 {
    if (context.player != 0) return context.player;
    return slotOf(world, entity) orelse 1;
}

/// The player `entity` belongs to: its own `PlayerSlot`, or the nearest above.
pub fn slotOf(world: *const World, entity: Entity) ?u8 {
    var at: ?Entity = entity;
    // A hierarchy cannot loop, but a stranger's might be deep.
    for (0..64) |_| {
        const here = at orelse return null;
        if (world.getComponent(here, PlayerSlot)) |slot| return slot.slot;
        at = world.getParent(here);
    }
    return null;
}

/// **The contexts the game has on for player `player`**: those that start on,
/// and what every `InputContext` of theirs says.
pub fn asked(world: *const World, contexts: *const action_context.Contexts, player: u8) action_context.Set {
    // Gathered first, so two of them mean the same whichever is met first.
    var on = contexts.starting();
    var off: action_context.Set = 0;
    for (world.entitiesWith(InputContext)) |entity| {
        const context = world.getComponent(entity, InputContext) orelse continue;
        if (playerOf(world, entity, context) != player) continue;
        on |= contexts.named(context.getOn(), null);
        off |= contexts.named(context.getOff(), null);
    }
    return on & ~off;
}

/// **Turn `name` on or off for `player`**: on the `InputContext` that is
/// already theirs, else on a new one on their entity (`PlayerSlot`), else on
/// `home`. False when there is nowhere to put it, or no room in the list.
pub fn set(world: *World, player: u8, name: []const u8, on: bool, home: ?Entity) World.Error!bool {
    if (!action_context.nameIsValid(name)) return false;
    const entity = holder(world, player) orelse made: {
        const place = entityOf(world, player) orelse home orelse return false;
        if (!world.isAlive(place)) return false;
        const theirs = (slotOf(world, place) orelse 1) == player;
        // Somebody else's is on it already: it stays theirs.
        if (world.getComponent(place, InputContext) != null) return false;
        try world.setComponent(place, InputContext, .{ .player = if (theirs) 0 else player });
        break :made place;
    };
    const context = world.getComponentMut(entity, InputContext) orelse return false;
    var next = context.*;
    if (!edit(&next.on, &next.on_len, name, on)) return false;
    if (!edit(&next.off, &next.off_len, name, !on)) return false;
    context.* = next;
    return true;
}

/// The entity whose `InputContext` is `player`'s, the lowest of several.
fn holder(world: *const World, player: u8) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(InputContext)) |entity| {
        const context = world.getComponent(entity, InputContext) orelse continue;
        if (playerOf(world, entity, context) == player and (found == null or entity < found.?)) found = entity;
    }
    return found;
}

/// The entity `player` drives, the lowest of several.
fn entityOf(world: *const World, player: u8) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(PlayerSlot)) |entity| {
        const slot = world.getComponent(entity, PlayerSlot) orelse continue;
        if (slot.slot == player and (found == null or entity < found.?)) found = entity;
    }
    return found;
}

/// `name` in or out of the list in `buffer`, the others as they were. False
/// when it no longer fits.
fn edit(buffer: *[max_list_len + 1]u8, len: *u8, name: []const u8, wanted: bool) bool {
    var list: [max_list_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&list);
    var names = std.mem.tokenizeAny(u8, buffer[0..len.*], ", ");
    while (names.next()) |held| {
        if (std.ascii.eqlIgnoreCase(held, name)) continue;
        writer.print("{s}{s}", .{ if (writer.end == 0) "" else ", ", held }) catch return false;
    }
    if (wanted) writer.print("{s}{s}", .{ if (writer.end == 0) "" else ", ", name }) catch return false;
    ui_common.setString(buffer, len, writer.buffered());
    return true;
}

test {
    _ = @import("input_context_tests.zig");
}
