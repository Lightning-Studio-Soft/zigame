//! **The level select** — a `LevelSelect` widget turned into buttons, and the
//! buttons' presses turned into level starts (docs/UI.md -> "The level
//! select").
//!
//! Pure, like the slot picker beside it (`save_slots.zig`): the Session hands
//! in the levels — the start scene's `Levels` list with what the player earned
//! in each — and a revision number; this file makes one ordinary `Button` per
//! level under every `LevelSelect` of a shown screen. The layout stacks them
//! from the widget's top (a `LevelSelect` places its rows like a `SaveSlots`),
//! the focus walk reaches them by position, the painter and the lint treat
//! them like any button. A locked level is a disabled button: drawn, skipped
//! by the focus walk, unpressable.
//!
//! Row ids go up in list order — the rule `save_slots.zig` learned: ids are
//! taken first, sorted, then handed out, so a rebuilt list is never drawn
//! upside down by a recycled id.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const level_select_mod = @import("../components/level_select.zig");
const ui_common = @import("../components/ui_common.zig");
const reactions = @import("../components/reactions.zig");
const event_bus = @import("../components/event_bus.zig");
const strings_mod = @import("strings.zig");
const progress_mod = @import("../save/progress.zig");
const variables = @import("../components/variables.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;
pub const LevelSelect = level_select_mod.LevelSelect;

/// How many `LevelSelect`s one screen may hold before the rest are ignored.
const max_widgets: usize = 8;

/// One level as a row shows it. Strings are borrowed for one `refresh`.
pub const Level = struct {
    name: []const u8,
    scene: []const u8 = "",
    locked: bool = false,
    completed: bool = false,
    best_time: ?f64 = null,
    best_score: ?f64 = null,
};

/// What `refresh` builds from.
pub const Source = struct {
    /// The `Levels` list, in play order.
    levels: []const Level,
    /// The progress revision: a widget built from another one is stale.
    revision: u32,
    /// For a template that is `@key`.
    strings: ?*const strings_mod.Table = null,
};

// ─── The words on a row ────────────────────────────────────────────────────

/// Fill `{number}`, `{name}`, `{best_time}`, `{best_score}` and `{scene}` in
/// `template` from one level (`number` counts from 1). Any other `{name}` is
/// left as written for the game's variables; a best the player has not
/// earned reads `-`.
pub fn format(template: []const u8, level: Level, number: usize, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var index: usize = 0;
    while (index < template.len) {
        const byte = template[index];
        if (byte == '{') {
            const rest = template[index + 1 ..];
            if (std.mem.indexOfAny(u8, rest, "{}")) |offset| {
                if (rest[offset] == '}' and writePlaceholder(&writer, rest[0..offset], level, number)) {
                    index += offset + 2;
                    continue;
                }
            }
        }
        writer.writeByte(byte) catch break;
        index += 1;
    }
    return writer.buffered();
}

fn writePlaceholder(writer: *std.Io.Writer, name: []const u8, level: Level, number: usize) bool {
    if (std.mem.eql(u8, name, "number")) {
        writer.print("{d}", .{number}) catch {};
    } else if (std.mem.eql(u8, name, "name")) {
        writer.writeAll(level.name) catch {};
    } else if (std.mem.eql(u8, name, "scene")) {
        writer.writeAll(level.scene) catch {};
    } else if (std.mem.eql(u8, name, "best_time")) {
        if (level.best_time) |seconds| {
            var buffer: [32]u8 = undefined;
            writer.writeAll(progress_mod.formatTime(&buffer, seconds)) catch {};
        } else writer.writeAll("-") catch {};
    } else if (std.mem.eql(u8, name, "best_score")) {
        if (level.best_score) |score| variables.formatNumber(writer, score) catch {} else writer.writeAll("-") catch {};
    } else return false;
    return true;
}

fn lineOf(text: []const u8, strings: ?*const strings_mod.Table) []const u8 {
    const key = strings_mod.keyOf(text) orelse return text;
    const table = strings orelse return text;
    return table.lookup(key) orelse text;
}

// ─── Making the rows ───────────────────────────────────────────────────────

/// Whether any `LevelSelect` in `world` was built from another revision (or
/// not at all). One walk over one component store.
pub fn needsRefresh(world: *const World, revision: u32) bool {
    for (world.entitiesWith(LevelSelect)) |entity| {
        const widget = world.getComponent(entity, LevelSelect) orelse continue;
        if (!widget.expanded or widget.revision != revision) return true;
    }
    return false;
}

/// **Rebuild every stale `LevelSelect` in `world`** from `source`. Answers
/// where the focus should be: on the same level's row when it was on one,
/// else `focus` unchanged.
pub fn refresh(world: *World, source: Source, focus: Entity) !Entity {
    var widgets: [max_widgets]Entity = undefined;
    const count = gather(world, &widgets);
    var result = focus;
    for (widgets[0..count]) |entity| {
        const widget = world.getComponent(entity, LevelSelect) orelse continue;
        if (widget.expanded and widget.revision == source.revision) continue;
        const kept: ?u8 = if (widget.rowOf(focus)) |row| row.index else null;
        clear(world, entity);
        try build(world, entity, source);
        if (kept) |index| {
            const rebuilt = world.getComponent(entity, LevelSelect).?;
            for (rebuilt.shownRows()) |row| {
                if (row.index == index) result = row.button;
            }
        }
    }
    return result;
}

fn gather(world: *const World, out: []Entity) usize {
    var count: usize = 0;
    for (world.entitiesWith(LevelSelect)) |entity| {
        if (count >= out.len) break;
        out[count] = entity;
        count += 1;
    }
    std.mem.sort(Entity, out[0..count], {}, ascending);
    return count;
}

fn ascending(_: void, left: Entity, right: Entity) bool {
    return left < right;
}

/// Destroy everything under a widget: it owns its children.
fn clear(world: *World, entity: Entity) void {
    destroyDescendants(world, entity);
    const widget = world.getComponentMut(entity, LevelSelect) orelse return;
    widget.shown = @splat(.{});
    widget.shown_count = 0;
    widget.expanded = false;
}

fn destroyDescendants(world: *World, entity: Entity) void {
    var children: [world_mod.Children.max_children]Entity = undefined;
    const list = world.getChildren(entity) orelse return;
    const count = list.len;
    @memcpy(children[0..count], list);
    for (children[0..count]) |child| {
        destroyDescendants(world, child);
        world.destroyEntity(child);
    }
}

fn build(world: *World, entity: Entity, source: Source) !void {
    const widget = world.getComponent(entity, LevelSelect).?.*;
    const count = @min(source.levels.len, @as(usize, @max(widget.max_rows, 1)), level_select_mod.max_rows_limit);
    var ids: [level_select_mod.max_rows_limit]Entity = undefined;
    for (ids[0..count]) |*id| id.* = try world.createEntity();
    std.mem.sort(Entity, ids[0..count], {}, ascending);

    var shown: [level_select_mod.max_rows_limit]level_select_mod.Shown = @splat(.{});
    for (source.levels[0..count], 0..) |level, index| {
        const template = if (level.locked)
            widget.getLockedText()
        else if (level.completed) widget.getDoneText() else widget.getRowText();
        var line_buffer: [ui_common.max_text_len + 1]u8 = undefined;
        const line = format(lineOf(template, source.strings), level, index + 1, &line_buffer);
        var button = components.Button{
            .size = .{ 100, 100, 0, 0 },
            .width_mode = .percent,
            .height_mode = .percent,
            .enabled = !level.locked,
        };
        button.setLabel(line);
        if (level.locked) ui_common.setString(&button.text_color, &button.text_color_len, "muted");
        const id = ids[index];
        var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;
        const row_name = std.fmt.bufPrint(&name_buffer, "Level {d}", .{index + 1}) catch "Level";
        try world.setName(id, row_name);
        try world.setParent(id, entity);
        try world.setComponent(id, components.Button, button);
        shown[index] = .{ .index = @intCast(index), .button = id, .locked = level.locked };
    }
    const updated = world.getComponentMut(entity, LevelSelect).?;
    updated.shown = shown;
    updated.shown_count = @intCast(count);
    updated.expanded = true;
    updated.revision = source.revision;
}

// ─── Pressing ──────────────────────────────────────────────────────────────

/// **One UI frame of the level select**, after the screen's own rows ran over
/// `events`: a click on an open level's row asks for its start (through the
/// reaction context, so the host performs it like a `start_level` row's) and
/// runs the widget's own `click` rows.
pub fn react(ctx: *reactions.Context, events: []const event_bus.Event) void {
    const world = ctx.world;
    var widgets: [max_widgets]Entity = undefined;
    const count = gather(world, &widgets);
    if (count == 0) return;
    for (events) |event| {
        if (event.kind != .click) continue;
        for (widgets[0..count]) |entity| {
            const widget = world.getComponent(entity, LevelSelect) orelse continue;
            const row = widget.rowOf(event.source) orelse continue;
            if (row.locked) break;
            var number_buffer: [8]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buffer, "{d}", .{@as(usize, row.index) + 1}) catch break;
            ctx.requestLevel(reactions.LevelRequest.init(.start, number));
            const pick = event_bus.Event{ .kind = .click, .source = entity };
            reactions.runFor(ctx, &pick);
            break;
        }
    }
}

test {
    _ = @import("level_select_tests.zig");
}
