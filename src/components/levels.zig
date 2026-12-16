//! **Levels** — a game's levels, in the order a player plays them
//! (docs/PROJECT_FORMAT.md -> "Levels and progression", docs/UI.md -> "The
//! level select").
//!
//! One component on the start scene's `Game` entity, beside `Screens` and
//! `Variables` — the persistent scene of D19 — listing each level by name and
//! scene file:
//!
//! ```json
//! "Levels": {
//!   "levels": [
//!     { "name": "Meadow", "scene": "scenes/level1.json" },
//!     { "name": "Canyon", "scene": "scenes/level2.json" }
//!   ],
//!   "unlock": "in_order", "score_variable": "coins",
//!   "menu_screen": "title", "hud_screen": "hud",
//!   "complete_screen": "level_complete", "finished_screen": "the_end"
//! }
//! ```
//!
//! A level is an ordinary scene loaded UNDER the start scene (additively):
//! `start_level` unloads the level being played and loads the one asked for,
//! `complete_level` records it in the player's progress (`save/progress.zig`:
//! completed, best time, best score) and unlocks the next, `leave_level`
//! unloads it and goes back to the menu. The progress lives in the save folder,
//! never in a scene, so quitting keeps it and Stop never undoes it.
//!
//! **The screens follow on their own.** A level start takes every menu down
//! (every shown screen that captures input) and puts `hud_screen` up; a
//! completion puts `complete_screen` up (`finished_screen` for the last
//! level); leaving puts `menu_screen` up. A name the scene's `Screens` list
//! does not have is skipped, and an empty one turns that step off — so the
//! Play button is ONE row (`start_level`) and the pause menu's Quit to menu is
//! one row (`leave_level`).
//!
//! It emits three custom events about its own entity — `level_started`,
//! `level_completed` (the level's number as the event's number) and
//! `game_completed` (after the last level) — into its own `reactions`, so
//! "a level starts with 3 lives and no coins" is two `set_variable` rows.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const screen_mod = @import("screen.zig");
const variables = @import("variables.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest level name (`Meadow`, `The Long Climb`).
pub const max_name_len: usize = 31;
/// Longest scene path a row names — the room a `SubScenes` row has.
pub const max_path_len: usize = 63;
/// How many levels one game lists. A small game has three to twelve; a game
/// with more wants worlds of levels, not a longer row table.
pub const capacity: usize = 16;
/// Longest screen name the four screen fields hold.
pub const max_screen_len: usize = screen_mod.max_name_len;
/// Longest variable name `score_variable` holds.
pub const max_variable_len: usize = variables.max_name_len;
/// The name of the level row table, for the generic row machinery.
pub const table_name = "levels";

/// The custom event a level start emits (its number as the event's number).
pub const started_event = "level_started";
/// The custom event a completion emits (its number as the event's number).
pub const completed_event = "level_completed";
/// The custom event completing the LAST level emits, after `level_completed`.
pub const game_completed_event = "game_completed";

/// Which levels a player may start.
pub const Unlock = enum(u8) {
    /// The first always; each next one once the one before it is completed.
    in_order = 0,
    /// Every level from the start (a game whose levels are a menu, not a path).
    all = 1,
};

/// One level.
pub const Row = struct {
    /// What a level select and `{level.name}` show.
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    /// The scene file, project-relative (`scenes/level1.json`).
    scene: [max_path_len + 1]u8 = @splat(0),
    scene_len: u8 = 0,

    pub fn getName(self: *const Row) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn getScene(self: *const Row) []const u8 {
        return self.scene[0..self.scene_len];
    }

    pub fn setName(self: *Row, text: []const u8) void {
        setText(&self.name, &self.name_len, text);
    }

    pub fn setScene(self: *Row, text: []const u8) void {
        setText(&self.scene, &self.scene_len, text);
    }
};

pub const Levels = struct {
    /// The levels, in the order they are played.
    levels: [capacity]Row = @splat(.{}),
    level_count: u8 = 0,
    /// Which levels a player may start.
    unlock: Unlock = .in_order,
    /// The game variable a completed level records as its score (higher is
    /// better, the best is kept). Empty records none.
    score_variable: [max_variable_len + 1]u8 = @splat(0),
    score_variable_len: u8 = 0,
    /// Shown when the player leaves a level (`leave_level`), after every other
    /// screen comes down.
    menu_screen: [max_screen_len + 1]u8 = fixed("title"),
    menu_screen_len: u8 = "title".len,
    /// Shown when a level starts, after every menu comes down.
    hud_screen: [max_screen_len + 1]u8 = fixed("hud"),
    hud_screen_len: u8 = "hud".len,
    /// Shown when a level is completed.
    complete_screen: [max_screen_len + 1]u8 = fixed("level_complete"),
    complete_screen_len: u8 = "level_complete".len,
    /// Shown instead of `complete_screen` when the LAST level is completed;
    /// empty uses `complete_screen` there too.
    finished_screen: [max_screen_len + 1]u8 = @splat(0),
    finished_screen_len: u8 = 0,
    /// What happens on `level_started`, `level_completed` and `game_completed`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    pub fn rows(self: *const Levels) []const Row {
        return self.levels[0..@min(self.level_count, capacity)];
    }

    pub fn getScoreVariable(self: *const Levels) []const u8 {
        return self.score_variable[0..self.score_variable_len];
    }

    pub fn getMenuScreen(self: *const Levels) []const u8 {
        return self.menu_screen[0..self.menu_screen_len];
    }

    pub fn getHudScreen(self: *const Levels) []const u8 {
        return self.hud_screen[0..self.hud_screen_len];
    }

    pub fn getCompleteScreen(self: *const Levels) []const u8 {
        return self.complete_screen[0..self.complete_screen_len];
    }

    pub fn getFinishedScreen(self: *const Levels) []const u8 {
        return self.finished_screen[0..self.finished_screen_len];
    }

    /// The screen a completion of level `index` puts up: the finished screen
    /// for the last level when there is one, the complete screen otherwise.
    pub fn screenAfter(self: *const Levels, index: usize) []const u8 {
        const last = self.rows().len != 0 and index + 1 == self.rows().len;
        if (last and self.finished_screen_len != 0) return self.getFinishedScreen();
        return self.getCompleteScreen();
    }

    /// The level a row names by its scene, or null.
    pub fn indexOfScene(self: *const Levels, scene: []const u8) ?usize {
        for (self.rows(), 0..) |*row, index| {
            if (std.mem.eql(u8, row.getScene(), scene)) return index;
        }
        return null;
    }

    /// **The level a target names**: a level's name, its number counted from
    /// 1, or its scene file. Null when nothing answers. (`next`, `current` and
    /// the empty target are the Session's: they depend on what is playing.)
    pub fn find(self: *const Levels, target: []const u8) ?usize {
        if (target.len == 0) return null;
        for (self.rows(), 0..) |*row, index| {
            if (std.mem.eql(u8, row.getName(), target)) return index;
        }
        if (std.fmt.parseInt(usize, target, 10)) |number| {
            if (number >= 1 and number <= self.rows().len) return number - 1;
        } else |_| {}
        return self.indexOfScene(target);
    }

    pub fn setScoreVariable(self: *Levels, text: []const u8) void {
        setText(&self.score_variable, &self.score_variable_len, text);
    }

    pub fn setMenuScreen(self: *Levels, text: []const u8) void {
        setText(&self.menu_screen, &self.menu_screen_len, text);
    }

    pub fn setHudScreen(self: *Levels, text: []const u8) void {
        setText(&self.hud_screen, &self.hud_screen_len, text);
    }

    pub fn setCompleteScreen(self: *Levels, text: []const u8) void {
        setText(&self.complete_screen, &self.complete_screen_len, text);
    }

    pub fn setFinishedScreen(self: *Levels, text: []const u8) void {
        setText(&self.finished_screen, &self.finished_screen_len, text);
    }

    /// Append a level (tests and fixtures). False when the table is full.
    pub fn add(self: *Levels, name: []const u8, scene: []const u8) bool {
        if (self.level_count >= capacity) return false;
        var row = Row{};
        row.setName(name);
        row.setScene(scene);
        self.levels[self.level_count] = row;
        self.level_count += 1;
        return true;
    }
};

/// The words a level target may also be, beside a name, a number or a scene:
/// what a `start_level` row's `target` and the `start_level` tool's `level`
/// accept. Empty is "continue": the first level not yet completed.
pub const target_words = [_][]const u8{ "next", "current", "restart" };

/// Whether `target` is one of `target_words` (or empty).
pub fn isTargetWord(target: []const u8) bool {
    if (target.len == 0) return true;
    for (target_words) |word| {
        if (std.mem.eql(u8, word, target)) return true;
    }
    return false;
}

fn fixed(comptime text: []const u8) [max_screen_len + 1]u8 {
    return component_meta.fixedString(max_screen_len + 1, text);
}

fn setText(buffer: []u8, len: *u8, text: []const u8) void {
    const room = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..room], text[0..room]);
    buffer[room] = 0;
    len.* = @intCast(room);
}

const row_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What the level select and {level.name} show: Meadow, The Long Climb." },
    .{ .name = "scene", .display_name = "Scene", .field_type = .string, .len_field = "scene_len", .tooltip = "The level's scene file, loaded under this one when it starts: scenes/level1.json." },
};

pub const rows_descriptor = RowsDescriptor{
    .name = table_name,
    .display_name = "Levels",
    .row_name = "Level",
    .count_field = "level_count",
    .fields = &row_fields,
    .tooltip = "The levels in the order a player plays them; each is a scene loaded under this one.",
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "unlock", .display_name = "Unlock", .field_type = .enum_field, .tooltip = "in_order opens each level once the one before it is completed; all opens every level from the start." },
    .{ .name = "score_variable", .display_name = "Score variable", .field_type = .string, .len_field = "score_variable_len", .tooltip = "The game variable a completed level records as its score (higher is better, the best is kept). Empty records none." },
    .{ .name = "menu_screen", .display_name = "Menu screen", .field_type = .string, .len_field = "menu_screen_len", .tooltip = "Shown when the player leaves a level, after every other screen comes down. Empty shows nothing." },
    .{ .name = "hud_screen", .display_name = "HUD screen", .field_type = .string, .len_field = "hud_screen_len", .tooltip = "Shown when a level starts, after every menu comes down. Empty shows nothing." },
    .{ .name = "complete_screen", .display_name = "Complete screen", .field_type = .string, .len_field = "complete_screen_len", .tooltip = "Shown when a level is completed. Empty shows nothing." },
    .{ .name = "finished_screen", .display_name = "Finished screen", .field_type = .string, .len_field = "finished_screen_len", .tooltip = "Shown instead of the complete screen when the LAST level is completed. Empty uses the complete screen." },
};

pub const table = [_]RowsDescriptor{ rows_descriptor, reactions.rows_descriptor };

pub const meta = component_meta.describeWithRows(Levels, .{
    .name = "Levels",
    .category = "Game",
    .description = "The game's levels in play order, each a scene loaded under this one; start_level, complete_level and leave_level move between them, and the player's progress (unlocked, best time, best score) is kept in the save folder. One per game, on the start scene, like Screens.",
}, &fields, &table);

/// The game's level list, or null. Lowest entity id wins — in a world holding
/// several scenes that is the base's, the start scene's.
pub fn find(world: *const World) ?*const Levels {
    const entity = owner(world) orelse return null;
    return world.getComponent(entity, Levels);
}

/// The entity carrying the game's `Levels` (the lowest id), or null.
pub fn owner(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(Levels)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("levels_tests.zig");
}
