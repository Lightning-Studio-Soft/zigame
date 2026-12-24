//! **Screens the engine brings along** (docs/UI.md → "Screens"): the join
//! screen, `controls`, `accessibility` and `lost_controller`. Each is a file
//! inside the engine, a screen like a game's own: in a world of its own, its
//! colours theme roles, so the game's `theme` styles it and nothing in the game
//! has to change.
//!
//! They answer to a name, and a game that lists a screen of its own by that
//! name has its own instead. This file holds the steps they share; what is on
//! one is filled in by whoever owns it (`join_ops.zig`,
//! `settings_page_ops.zig`, `lost_pad_ops.zig`).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const screen_ops = @import("screen_ops.zig");
const serialization = @import("../scene/serialization.zig");
const ui = @import("../ui/mod.zig");
const World = @import("../ecs/world.zig").World;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

/// One of them.
pub const Screen = struct {
    /// What a game shows it by, and what it is called while it is up.
    name: []const u8,
    /// The path a log and `get_screens` say it came from.
    path: []const u8,
    /// The file itself.
    json: []const u8,
};

/// Whether the game lists no screen of its own by that name.
pub fn isOurs(self: *Session, name: []const u8) bool {
    const listed = components.screens_mod.find(&self.world) orelse return true;
    return listed.find(name) == null;
}

/// **Put one up**, under the screens already there (`raise` ends it once it is
/// filled in). The caller takes it down again if that fails.
pub fn put(self: *Session, screen: Screen) api.Error!*ui.Instance {
    const instance = self.screens.push(screen.name, screen.path) catch |err| switch (err) {
        error.TooManyScreens => {
            log.err("show_screen: too many screens are up at once for \"{s}\"", .{screen.name});
            return error.InvalidField;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer _ = self.screens.remove(screen.name);
    try load(self, &instance.world, screen);
    instance.adopt();
    instance.setName(screen.name);
    return instance;
}

/// It is filled in: in its place among the others, and everybody told.
pub fn raise(self: *Session, instance: *ui.Instance) void {
    self.screens.sort();
    ui.stack.announce(instance, components.screen_mod.shown_event);
    screen_ops.resolveScreenBindings(self);
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"screen_shown\",\"screen\":\"{s}\"}}", .{instance.name()});
    if (self.scripts) |scripts| scripts.queueScreenEvent(components.screen_mod.shown_event, instance.name());
}

/// **One in a world of its own, for measuring** (`zigame screen <p> layout
/// join`); the caller closes it as any scratch screen.
pub fn scratch(self: *Session, screen: Screen) api.Error!*ui.Instance {
    const instance = try self.allocator.create(ui.Instance);
    errdefer self.allocator.destroy(instance);
    instance.* = .{
        .allocator = self.allocator,
        .world = World.init(self.allocator),
        .bus = components.EventBus.init(self.allocator),
    };
    errdefer {
        instance.bus.deinit();
        instance.world.deinit();
    }
    instance.setPath(screen.path);
    try load(self, &instance.world, screen);
    instance.adopt();
    instance.setName(screen.name);
    return instance;
}

// ─── What is written on one ────────────────────────────────────────────────

/// The widget kinds a name on such a screen may be.
const widget_kinds = .{ components.Panel, components.Text, components.Button, components.Image, components.Bar };

/// The widget called `name`, if the screen has one.
pub fn find(world: *const World, name: []const u8) ?api.Entity {
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const found = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

/// Show or hide `entity` (and everything under it), whatever widget it is.
pub fn setShown(world: *World, entity: api.Entity, shown: bool) void {
    inline for (widget_kinds) |Kind| {
        if (world.getComponentMut(entity, Kind)) |widget| widget.visible = shown;
    }
}

/// `line` as `entity`'s words: a `Text`'s text or a `Button`'s label.
pub fn setWords(world: *World, entity: api.Entity, line: []const u8) void {
    if (world.getComponentMut(entity, components.Text)) |text| {
        if (!std.mem.eql(u8, text.getText(), line)) text.setText(line);
    }
    if (world.getComponentMut(entity, components.Button)) |button| {
        if (!std.mem.eql(u8, button.getLabel(), line)) button.setLabel(line);
    }
}

fn load(self: *Session, world: *World, screen: Screen) api.Error!void {
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(self.allocator, world, &self.registry, screen.json, &diag) catch |err| {
        log.err("the engine's screen \"{s}\": {s}", .{ screen.name, if (diag.message().len > 0) diag.message() else @errorName(err) });
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    };
}
