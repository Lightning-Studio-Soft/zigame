//! **What a slider, a tick box, tabs and a drop-down hold** (docs/UI.md -> "Values"),
//! and where it is kept: in the game (a variable, a component's field), with the
//! player's options, in the list's row it is drawn for, under a name all of the screen
//! knows (`screen.page`), or with the widget alone (`{Name.value}`).
//!
//! What a screen keeps itself goes when the screen goes, like what is typed in a field
//! of it. Nothing here writes into the game: that is the host's (`ops/value_ops.zig`).
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const Spot = view_mod.Spot;
const Value = data.Value;

/// The names a screen keeps for its own widgets begin so.
pub const shared_prefix = "screen.";

/// Where a value is.
pub const Place = union(enum) {
    /// With the widget, and nobody else.
    own,
    /// A name of this screen's: every widget and every line of it knows it.
    shared: []const u8,
    /// A value of the list's row the widget is drawn for.
    row: []const u8,
    /// Whatever the host knows by that name.
    outside: []const u8,

    pub fn of(bind: []const u8) Place {
        if (bind.len == 0) return .own;
        if (std.mem.startsWith(u8, bind, shared_prefix)) return .{ .shared = bind[shared_prefix.len..] };
        if (std.mem.startsWith(u8, bind, "item.")) return .{ .row = bind["item.".len..] };
        return .{ .outside = bind };
    }
};

/// A widget that holds a value.
pub const Holder = struct {
    world: *const World,
    place: Place,
    /// Who keeps it when it is the widget's own: for a radio button the panel that it
    /// and the others stand in.
    keeper: Entity,
    /// What it is until somebody changes it.
    begins: Value,

    pub fn of(world: *const World, entity: Entity) ?Holder {
        if (world.getComponent(entity, components.Slider)) |slider| return .{
            .world = world,
            .place = .of(slider.getBind()),
            .keeper = entity,
            .begins = .ofNumber(slider.value),
        };
        if (world.getComponent(entity, components.Toggle)) |toggle| {
            if (toggle.kind != .radio) return .{ .world = world, .place = .of(toggle.getBind()), .keeper = entity, .begins = .{ .boolean = toggle.on } };
            return .{
                .world = world,
                .place = .of(toggle.getBind()),
                .keeper = world.getParent(entity) orelse entity,
                .begins = firstOn(world, entity, toggle),
            };
        }
        if (world.getComponent(entity, components.Tabs)) |tabs| return .{
            .world = world,
            .place = .of(tabs.getBind()),
            .keeper = entity,
            .begins = textOf(tabs.getValue()),
        };
        if (world.getComponent(entity, components.Dropdown)) |dropdown| return .{
            .world = world,
            .place = .of(dropdown.getBind()),
            .keeper = entity,
            .begins = textOf(dropdown.getValue()),
        };
        // How far a model is turned.
        if (world.getComponent(entity, components.ModelView)) |view| return .{
            .world = world,
            .place = .of(view.getBind()),
            .keeper = entity,
            .begins = .ofNumber(view.yaw),
        };
        return null;
    }

    /// What it holds now. `row` is the identity of the list's row it is drawn for, 0
    /// for none; words a host writes for it go into `buffer`.
    pub fn read(self: *const Holder, row: u32, view: ?*const view_mod.View, scope: *const words.Scope, buffer: []u8) Value {
        switch (self.place) {
            .own => if (view) |held| if (held.values.own.get(.{ .entity = self.keeper, .row = row })) |value| return value,
            .shared => |name| {
                if (view) |held| if (held.values.shared.get(name)) |value| return value;
                const begins = beginsAs(self.world, name);
                if (begins != .none) return begins;
            },
            .row => |name| if (scope.row) |found| {
                const value = found.get(name);
                if (value != .none) return value;
            },
            .outside => |name| if (scope.exact(name, buffer)) |value| if (value != .none) return value,
        }
        return self.begins;
    }
};

fn textOf(text: []const u8) Value {
    return if (text.len == 0) .none else .{ .text = text };
}

/// What a set of radio buttons begins with: the one of them that says `on`.
fn firstOn(world: *const World, entity: Entity, toggle: *const components.Toggle) Value {
    if (toggle.on) return textOf(toggle.getValue());
    for (world.entitiesWith(components.Toggle)) |other| {
        const found = world.getComponent(other, components.Toggle) orelse continue;
        if (found.kind != .radio or !found.on) continue;
        if (!std.mem.eql(u8, found.getBind(), toggle.getBind())) continue;
        if (toggle.bind_len == 0 and world.getParent(other) != world.getParent(entity)) continue;
        return textOf(found.getValue());
    }
    return .none;
}

/// The widgets that may hold a value.
const holders = .{ components.Tabs, components.Dropdown, components.Slider, components.Toggle, components.ModelView };

/// Whether some widget of the screen is bound to `screen.<name>`.
pub fn isShared(world: *const World, name: []const u8) bool {
    inline for (holders) |Widget| {
        for (world.entitiesWith(Widget)) |entity| {
            const holder = Holder.of(world, entity) orelse continue;
            if (holder.place == .shared and std.mem.eql(u8, holder.place.shared, name)) return true;
        }
    }
    return false;
}

/// What a name of the screen's is before anybody changed it: what the first widget
/// bound to it begins with.
pub fn beginsAs(world: *const World, name: []const u8) Value {
    inline for (holders) |Widget| {
        for (world.entitiesWith(Widget)) |entity| {
            const holder = Holder.of(world, entity) orelse continue;
            if (holder.place != .shared or !std.mem.eql(u8, holder.place.shared, name)) continue;
            if (holder.begins != .none) return holder.begins;
        }
    }
    return .none;
}

/// Whether a value is what `text` says: a tab's, an option's, a radio button's. The
/// number 2 is "2" and "2.0", and yes is "true".
pub fn says(value: Value, text: []const u8) bool {
    return switch (value) {
        .none => text.len == 0,
        .text => |held| std.mem.eql(u8, held, text),
        .boolean => |held| std.mem.eql(u8, text, if (held) "true" else "false"),
        .number => |held| if (std.fmt.parseFloat(f64, text) catch null) |number| number == held else false,
    };
}

/// **What a screen keeps of its widgets' values**, all of it in its own memory.
pub const Values = struct {
    /// By the widget and, in a list, its row.
    own: std.AutoArrayHashMapUnmanaged(Spot, Value) = .empty,
    /// By the name after `screen.`.
    shared: std.StringArrayHashMapUnmanaged(Value) = .empty,
    /// Moves when one that a list's row shows changes.
    rows_revision: u32 = 0,

    pub fn deinit(self: *Values, allocator: std.mem.Allocator) void {
        for (self.own.values()) |value| release(allocator, value);
        self.own.deinit(allocator);
        for (self.shared.keys(), self.shared.values()) |name, value| {
            allocator.free(name);
            release(allocator, value);
        }
        self.shared.deinit(allocator);
        self.* = undefined;
    }

    pub fn putOwn(self: *Values, allocator: std.mem.Allocator, spot: Spot, value: Value) error{OutOfMemory}!void {
        const kept = try copyOf(allocator, value);
        errdefer release(allocator, kept);
        const place = try self.own.getOrPut(allocator, spot);
        if (place.found_existing) release(allocator, place.value_ptr.*);
        place.value_ptr.* = kept;
        if (spot.row != 0) self.rows_revision +%= 1;
    }

    pub fn putShared(self: *Values, allocator: std.mem.Allocator, name: []const u8, value: Value) error{OutOfMemory}!void {
        const kept = try copyOf(allocator, value);
        errdefer release(allocator, kept);
        if (self.shared.getPtr(name)) |held| {
            release(allocator, held.*);
            held.* = kept;
            return;
        }
        const called = try allocator.dupe(u8, name);
        errdefer allocator.free(called);
        try self.shared.put(allocator, called, kept);
    }

    /// The same values with the widgets of the same names in `to`, whose file was read
    /// again; what belongs to none of them any more goes.
    pub fn follow(self: *Values, allocator: std.mem.Allocator, from: *const World, to: *const World) void {
        var kept: std.AutoArrayHashMapUnmanaged(Spot, Value) = .empty;
        for (self.own.keys(), self.own.values()) |spot, value| {
            if (entityNamed(to, from.getName(spot.entity) orelse "")) |entity| {
                const moved = Spot{ .entity = entity, .row = spot.row };
                if (!kept.contains(moved)) if (kept.put(allocator, moved, value)) |_| continue else |_| {};
            }
            release(allocator, value);
        }
        self.own.deinit(allocator);
        self.own = kept;
        self.rows_revision +%= 1;
    }
};

fn entityNamed(world: *const World, name: []const u8) ?Entity {
    if (name.len == 0) return null;
    var found: ?Entity = null;
    inline for (holders ++ .{ components.Panel, components.Screen }) |Widget| {
        for (world.entitiesWith(Widget)) |entity| {
            if (found != null) break;
            if (std.mem.eql(u8, world.getName(entity) orelse "", name)) found = entity;
        }
    }
    return found;
}

fn copyOf(allocator: std.mem.Allocator, value: Value) error{OutOfMemory}!Value {
    return if (value == .text) .{ .text = try allocator.dupe(u8, value.text) } else value;
}

fn release(allocator: std.mem.Allocator, value: Value) void {
    if (value == .text) allocator.free(value.text);
}

/// A change somebody made on a screen of something that is kept elsewhere: the host
/// writes it (`Input.writer`).
pub const Change = struct {
    /// The widget, and the list's row it is drawn for (0 for none).
    entity: Entity,
    row: u32 = 0,
    place: Place,
    value: Value,
};

/// Whoever writes a change into the game. False is a change that did not come to be, and
/// nobody is told of one.
pub const Writer = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, screen: *const World, change: *const Change) bool,
    /// Some bindings have an extra stop outside the slider's regular steps.
    slider_step: ?*const fn (ctx: *anyopaque, slider: *const components.Slider, now: f64, direction: i8) ?f64 = null,
};

test {
    _ = @import("values_tests.zig");
}
