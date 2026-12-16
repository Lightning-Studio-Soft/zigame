//! **A `Credits` widget as lines of text** (docs/UI.md -> "Credits").
//!
//! Pure: the Session reads `credits.json` (`assets/credits.zig`) and hands in
//! its records; this file makes one `Text` per record under every `Credits`
//! of a shown screen, stacked from the widget's top by the layout (a `Credits`
//! places its lines like a `SaveSlots` places its rows). Made once per shown
//! screen: credits change when an asset is imported, not while a menu is up.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const credits_mod = @import("../components/credits_list.zig");
const ui_common = @import("../components/ui_common.zig");
const strings_mod = @import("strings.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const Credits = credits_mod.Credits;

/// One record of `credits.json`, borrowed for one `build`.
pub const Record = struct {
    title: []const u8,
    author: []const u8 = "",
    /// The licence's name ("Creative Commons Attribution 4.0"), or its id.
    license: []const u8 = "",
    source: []const u8 = "",
    attribution: []const u8 = "",
};

/// Fill `{credit}`, `{title}`, `{author}`, `{license}` and `{source}`.
pub fn format(template: []const u8, record: Record, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var index: usize = 0;
    while (index < template.len) {
        const byte = template[index];
        if (byte == '{') {
            const rest = template[index + 1 ..];
            if (std.mem.indexOfAny(u8, rest, "{}")) |offset| {
                if (rest[offset] == '}' and writePlaceholder(&writer, rest[0..offset], record)) {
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

fn writePlaceholder(writer: *std.Io.Writer, name: []const u8, record: Record) bool {
    if (std.mem.eql(u8, name, "credit")) {
        writeCredit(writer, record) catch {};
    } else if (std.mem.eql(u8, name, "title")) {
        writer.writeAll(record.title) catch {};
    } else if (std.mem.eql(u8, name, "author")) {
        writer.writeAll(record.author) catch {};
    } else if (std.mem.eql(u8, name, "license")) {
        writer.writeAll(record.license) catch {};
    } else if (std.mem.eql(u8, name, "source")) {
        writer.writeAll(record.source) catch {};
    } else return false;
    return true;
}

/// The record's own attribution when it has one; otherwise "Title by Author
/// (Licence)", leaving out what it does not say.
fn writeCredit(writer: *std.Io.Writer, record: Record) !void {
    if (record.attribution.len != 0) return writer.writeAll(record.attribution);
    try writer.writeAll(record.title);
    if (record.author.len != 0) try writer.print(" by {s}", .{record.author});
    if (record.license.len != 0) try writer.print(" ({s})", .{record.license});
}

/// Whether any `Credits` in `world` still has to be made into lines.
pub fn needsBuild(world: *const World) bool {
    for (world.entitiesWith(Credits)) |entity| {
        const widget = world.getComponent(entity, Credits) orelse continue;
        if (!widget.expanded) return true;
    }
    return false;
}

/// **Make every unmade `Credits` into its lines**, from `records` in the
/// file's order.
pub fn build(world: *World, records: []const Record, strings: ?*const strings_mod.Table) !void {
    var widgets: [8]Entity = undefined;
    var count: usize = 0;
    for (world.entitiesWith(Credits)) |entity| {
        if (count == widgets.len) break;
        const widget = world.getComponent(entity, Credits) orelse continue;
        if (widget.expanded) continue;
        widgets[count] = entity;
        count += 1;
    }
    std.mem.sort(Entity, widgets[0..count], {}, ascending);
    for (widgets[0..count]) |entity| try buildOne(world, entity, records, strings);
}

fn ascending(_: void, left: Entity, right: Entity) bool {
    return left < right;
}

fn buildOne(world: *World, entity: Entity, records: []const Record, strings: ?*const strings_mod.Table) !void {
    const widget = world.getComponent(entity, Credits).?.*;
    const template = lineOf(widget.getRowText(), strings);
    const wanted = @min(records.len, @as(usize, @max(widget.max_rows, 1)), credits_mod.max_rows_limit);
    const empty = widget.getEmptyText();
    const lines = if (wanted == 0 and empty.len != 0) 1 else wanted;
    var ids: [credits_mod.max_rows_limit]Entity = undefined;
    for (ids[0..lines]) |*id| id.* = try world.createEntity();
    std.mem.sort(Entity, ids[0..lines], {}, ascending);
    for (ids[0..lines], 0..) |id, index| {
        var buffer: [ui_common.max_text_len + 1]u8 = undefined;
        const line = if (wanted == 0) lineOf(empty, strings) else format(template, records[index], &buffer);
        var text = components.Text{
            .size = .{ 100, 100, 0, 0 },
            .width_mode = .percent,
            .height_mode = .percent,
            .text_align = .center,
            .wrap = false,
            .text_size = widget.text_size,
        };
        text.setText(line);
        if (wanted == 0) ui_common.setString(&text.color, &text.color_len, "muted");
        var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;
        try world.setName(id, std.fmt.bufPrint(&name_buffer, "Credit {d}", .{index + 1}) catch "Credit");
        try world.setParent(id, entity);
        try world.setComponent(id, components.Text, text);
    }
    const updated = world.getComponentMut(entity, Credits).?;
    updated.expanded = true;
    updated.shown_count = @intCast(lines);
}

fn lineOf(text: []const u8, strings: ?*const strings_mod.Table) []const u8 {
    const key = strings_mod.keyOf(text) orelse return text;
    const table = strings orelse return text;
    return table.lookup(key) orelse text;
}

test {
    _ = @import("credits_rows_tests.zig");
}
