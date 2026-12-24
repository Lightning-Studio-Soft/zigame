//! **Where a player's windows are** (docs/UI.md -> "Windows a player arranges"), between the
//! screens and the player's own file: a screen that comes up has its windows where they
//! were left, and one that is put somewhere is written down.
//!
//! It is this player's alone. A match never hears of it, a rollback runs a frame again
//! without it, and a recording carries the places it began with (`Replay.Header`).
const std = @import("std");
const components = @import("../components/mod.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const harness = @import("../harness/harness.zig");
const language_ops = @import("language_ops.zig");
const screen_ops = @import("screen_ops.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const ui = @import("../ui/mod.zig");
const ui_bindings = @import("../scripting/ui_bindings.zig");
const Session = @import("ops.zig").Session;
const log = @import("../util/log.zig").scoped(.ops);

const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const Window = components.Window;
const WindowPlaces = ui.window_places.WindowPlaces;

/// Where the player's windows are remembered.
fn placesOf(self: *Session) *WindowPlaces {
    if (self.screen_state.recorded_windows) |*places| return places;
    return &gameflow_ops.progressOf(self).windows;
}

fn write(self: *Session) void {
    if (self.screen_state.recorded_windows == null) gameflow_ops.writeProgress(self);
}

/// A recording begins: where the windows are now, and what of the player's own is not to be
/// used, is a part of how it is pressed.
pub fn record(self: *Session, recording: *harness.Replay) void {
    recording.header.windows = placesOf(self).*;
    recording.header.edges = self.screen_state.edges;
    language_ops.record(self, recording);
}

/// It is played again: the windows are where they were, and the player's own stay theirs.
pub fn playAgain(self: *Session, recording: *const harness.Replay) void {
    self.screen_state.recorded_windows = recording.header.windows;
    self.screen_state.edges = recording.header.edges;
    language_ops.playAgain(self, recording);
}

/// The recording is over, and what is the player's own is in force again.
pub fn endAgain(self: *Session) void {
    self.screen_state.recorded_windows = null;
    _ = language_ops.hold(self, null);
}

/// A screen came up: its windows go where the player left them.
pub fn restore(self: *Session, instance: *ui.Instance) void {
    const world = &instance.world;
    const windows = world.entitiesWith(Window);
    if (windows.len == 0) return;
    const kept = placesOf(self);
    if (kept.isEmpty()) return;
    for (windows) |entity| {
        const window = world.getComponent(entity, Window) orelse continue;
        if (!window.keeps) continue;
        var place = kept.get(instance.name(), world.getName(entity) orelse continue) orelse continue;
        // The game's next version may let less be done to it: nothing stays that the
        // player could not undo.
        if (!window.moves and !window.resizes) place.offset = .{ 0, 0 };
        if (!window.resizes) place.size = .{ 0, 0 };
        if (!window.locks) place.is_locked = false;
        put(instance, entity, place);
    }
}

fn put(instance: *ui.Instance, entity: Entity, place: ui.windows.Place) void {
    instance.view.windows.put(instance.view.allocator, entity, place) catch |err| {
        log.warn("a window of \"{s}\" is where its file has it: {s}", .{ instance.name(), @errorName(err) });
        return;
    };
    instance.view.touch();
}

/// Back puts a window that somebody has hold of where it was, and does nothing else then.
pub fn putBack(self: *Session) bool {
    if (self.resimulating) return false;
    for (self.screens.shown()) |instance| {
        const held = instance.view.windows.held orelse continue;
        if (!screen_ops.isBackOn(self, instance)) return false;
        instance.view.windows.letGo(instance.view.allocator, false);
        if (!held.by_keys) instance.view.hold = .{};
        instance.view.touch();
        return true;
    }
    return false;
}

/// Where the windows of the other screens are while one is dragged: it comes to stand at
/// their edges. They go into `buffer`.
pub fn edgesFor(self: *Session, instance: *const ui.Instance, buffer: []ui.windows.Box) []const ui.windows.Box {
    if (instance.view.hold.kind != .window) return &.{};
    var count: usize = 0;
    // As far as they are for the one that is dragged.
    const scale = screen_ops.scaleOf(self, instance);
    for (self.screens.shown()) |other| {
        if (other == instance or other.world.entitiesWith(Window).len == 0) continue;
        const nodes = screen_ops.screenNodes(self, other, self.ui_width, self.ui_height) catch continue;
        for (nodes) |*node| {
            if (count == buffer.len) return buffer;
            if (node.kind != .panel or !other.world.hasComponent(node.entity, Window)) continue;
            buffer[count] = ui.window_input.boxOf(node, scale);
            count += 1;
        }
    }
    return buffer[0..count];
}

/// **After the screens have had their hands**: what was put somewhere is written down for
/// the player, and a window whose cross was pressed takes its screen down.
pub fn settle(self: *Session) void {
    if (self.resimulating) return;
    var is_new = false;
    for (self.screens.shown()) |instance| {
        const windows = &instance.view.windows;
        if (windows.changed == null_entity) continue;
        is_new = remember(self, instance, windows.changed) or is_new;
        windows.changed = null_entity;
    }
    if (is_new) write(self);
    while (closing(self)) |instance| {
        instance.view.windows.closes = false;
        if (!screen_ops.hideOwn(self, instance.name())) return;
    }
}

fn closing(self: *Session) ?*ui.Instance {
    for (self.screens.shown()) |instance| if (instance.view.windows.closes) return instance;
    return null;
}

/// True when the player's file is another one for it.
fn remember(self: *Session, instance: *ui.Instance, entity: Entity) bool {
    const window = instance.world.getComponent(entity, Window) orelse return false;
    const name = instance.world.getName(entity) orelse return false;
    if (!window.keeps) return false;
    return placesOf(self).put(instance.name(), name, instance.view.windows.placeOf(entity));
}

/// The player's file was forgotten: every window is where its own file has it.
pub fn forget(self: *Session) void {
    for (self.screens.shown()) |instance| {
        const windows = &instance.view.windows;
        if (windows.places.count() == 0) continue;
        windows.places.clearRetainingCapacity();
        windows.held = null;
        instance.view.touch();
    }
}

// ─── Scripts ─────────────────────────────────────────────────────────────────

/// `zigame.ui.window(screen, name)`: where a window is now, in pixels at 1080p.
pub fn forScript(ctx: *anyopaque, screen: []const u8, name: []const u8) ?ui_bindings.WindowBox {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const instance, const entity = find(self, screen, name) orelse return null;
    const nodes = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch return null;
    const scale = screen_ops.scaleOf(self, instance);
    for (nodes) |*node| {
        if (node.kind != .panel or node.entity != entity) continue;
        const box = ui.window_input.boxOf(node, scale);
        return .{ .at = box.at, .size = box.size, .is_locked = instance.view.windows.placeOf(entity).is_locked };
    }
    return null;
}

/// `zigame.ui.set_window(screen, name, place)`: put it somewhere, or back where its file has
/// it. It is remembered as if the player had done it. False when there is no such window.
pub fn fromScript(ctx: *anyopaque, screen: []const u8, name: []const u8, wanted: ?ui_bindings.WindowPlace) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const instance, const entity = find(self, screen, name) orelse return forgetNamed(self, screen, name, wanted == null);
    var place = ui.windows.Place{};
    if (wanted) |asked| {
        // Where its file has it is known when it has been laid out.
        _ = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch return false;
        const own = instance.view.windows.own.get(entity) orelse return false;
        place = instance.view.windows.placeOf(entity);
        for (0..2) |axis| {
            if (asked.at[axis]) |number| place.offset[axis] = number - own.at[axis];
            if (asked.size[axis]) |number| place.size[axis] = number;
        }
        if (asked.is_locked) |is_locked| place.is_locked = is_locked;
    }
    put(instance, entity, place.rounded());
    if (remember(self, instance, entity)) write(self);
    return true;
}

/// A window of a screen that is not up can be put back all the same.
fn forgetNamed(self: *Session, screen: []const u8, name: []const u8, goes_back: bool) bool {
    if (!goes_back or !placesOf(self).put(screen, name, .{})) return false;
    write(self);
    return true;
}

fn find(self: *Session, screen: []const u8, name: []const u8) ?struct { *ui.Instance, Entity } {
    const instance = self.screens.find(screen) orelse return null;
    const entity = ui.bindings.findByName(&instance.world, name) orelse return null;
    if (!instance.world.hasComponent(entity, Window)) return null;
    return .{ instance, entity };
}

test {
    _ = @import("window_ops_tests.zig");
}
