//! **Screens** — the game's list of screens, one per scene (docs/UI.md).
//!
//! Like `Variables`, it is a singleton the templates put on an entity called
//! `Game`: a row per screen (its name, the file behind it, and whether it comes
//! up when the scene starts) plus which screen the pause action toggles. A
//! screen needs no row to be shown: a name nobody lists is `ui/<name>.json`.
//!
//! ```json
//! "Screens": {
//!   "pause_screen": "pause",
//!   "screens": [
//!     { "name": "title",     "path": "ui/title.json",     "show_on_start": true  },
//!     { "name": "hud",       "path": "ui/hud.json",       "show_on_start": false },
//!     { "name": "pause",     "path": "ui/pause.json",     "show_on_start": false },
//!     { "name": "game_over", "path": "ui/game_over.json", "show_on_start": false }
//!   ]
//! }
//! ```
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const screen_mod = @import("screen.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest path a row names (`ui/game_over.json`).
pub const max_path_len: usize = 63;
/// How many screens one game lists: every menu and window of a large one. A
/// screen past it, like any the list leaves out, is still shown by its file's
/// name (`ui/<name>.json`).
pub const capacity: usize = 64;
/// The name of the row table, for the generic row machinery.
pub const table_name = "screens";

/// One screen the game knows about.
pub const Row = struct {
    /// What it is called (`title`), the name every door uses.
    name: [screen_mod.max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    /// The file behind it; empty means `ui/<name>.json`.
    path: [max_path_len + 1]u8 = @splat(0),
    path_len: u8 = 0,
    /// Shown the moment the scene starts (a title screen, a HUD).
    show_on_start: bool = false,

    pub fn getName(self: *const Row) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn getPath(self: *const Row) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn setName(self: *Row, text: []const u8) void {
        const room = @min(text.len, screen_mod.max_name_len);
        @memcpy(self.name[0..room], text[0..room]);
        self.name[room] = 0;
        self.name_len = @intCast(room);
    }

    pub fn setPath(self: *Row, text: []const u8) void {
        const room = @min(text.len, max_path_len);
        @memcpy(self.path[0..room], text[0..room]);
        self.path[room] = 0;
        self.path_len = @intCast(room);
    }

    /// The file this row names: its own `path`, or `ui/<name>.json`.
    pub fn resolvePath(self: *const Row, buffer: []u8) []const u8 {
        const authored = self.getPath();
        if (authored.len != 0) return authored;
        return std.fmt.bufPrint(buffer, "ui/{s}.json", .{self.getName()}) catch authored;
    }
};

pub const Screens = struct {
    /// Which screen the pause action toggles; empty turns that off.
    pause_screen: [screen_mod.max_name_len + 1]u8 = @splat(0),
    pause_screen_len: u8 = 0,
    /// The action that toggles it (an action, never a key — a game rebinds it
    /// in `project.json`).
    pause_action: [screen_mod.max_name_len + 1]u8 = @splat(0),
    pause_action_len: u8 = 0,
    /// The screens this game has.
    screens: [capacity]Row = @splat(.{}),
    screen_count: u8 = 0,

    pub fn getPauseScreen(self: *const Screens) []const u8 {
        return self.pause_screen[0..self.pause_screen_len];
    }

    /// The action that toggles the pause screen; `pause` when nothing is set.
    pub fn pauseAction(self: *const Screens) []const u8 {
        if (self.pause_action_len == 0) return "pause";
        return self.pause_action[0..self.pause_action_len];
    }

    pub fn rows(self: *const Screens) []const Row {
        return self.screens[0..@min(self.screen_count, capacity)];
    }

    /// The row a name points at, or null.
    pub fn find(self: *const Screens, name: []const u8) ?*const Row {
        for (self.rows()) |*row| {
            if (std.mem.eql(u8, row.getName(), name)) return row;
        }
        return null;
    }

    /// Whether a row shows `ui/<name>.json`, whatever that row is called.
    pub fn showsFile(self: *const Screens, name: []const u8) bool {
        var wanted_buffer: [max_path_len + 32]u8 = undefined;
        const wanted = std.fmt.bufPrint(&wanted_buffer, "ui/{s}.json", .{name}) catch return false;
        for (self.rows()) |*row| {
            var buffer: [max_path_len + 32]u8 = undefined;
            if (std.mem.eql(u8, row.resolvePath(&buffer), wanted)) return true;
        }
        return false;
    }
};

const row_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What the screen is called: title, hud, pause, game_over or one of your own." },
    .{ .name = "path", .display_name = "File", .field_type = .string, .len_field = "path_len", .tooltip = "The screen file; empty means ui/<name>.json." },
    .{ .name = "show_on_start", .display_name = "On start", .field_type = .bool, .tooltip = "Show it the moment the scene starts (a title screen, a HUD)." },
};

pub const rows_descriptor = RowsDescriptor{
    .name = table_name,
    .display_name = "Screens",
    .row_name = "Screen",
    .count_field = "screen_count",
    .fields = &row_fields,
    .tooltip = "Every screen this game can show, and which come up when the scene starts.",
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "pause_screen", .display_name = "Pause screen", .field_type = .string, .len_field = "pause_screen_len", .tooltip = "Which screen the pause action toggles; empty turns that off." },
    .{ .name = "pause_action", .display_name = "Pause action", .field_type = .string, .len_field = "pause_action_len", .tooltip = "The action that toggles it (an action, never a key). Empty means pause." },
};

pub const table = [_]RowsDescriptor{rows_descriptor};

pub const meta = component_meta.describeWithRows(Screens, .{
    .name = "Screens",
    .category = "UI",
    .description = "The game's list of screens: a name and a file each, which come up on start, and which one the pause action toggles. One per scene, like Variables.",
    .also = "menu pause title game over",
}, &fields, &table);

/// The scene's screen list, or null. Lowest entity id wins, so a scene with two
/// behaves the same way twice (the rule `Variables` follows).
pub fn find(world: *const World) ?*const Screens {
    var found: ?Entity = null;
    for (world.entitiesWith(Screens)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    const entity = found orelse return null;
    return world.getComponent(entity, Screens);
}
