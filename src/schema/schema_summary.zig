//! **A component's fields, one short line each** — the lean answer `get_schema`
//! gives by default (run 6, 2026-11-13: the agent read `.zigame/schema/` with
//! `python3 -c` more than ten times, printing each field's default, enum and
//! description for four to eight components at once, because the tool
//! answered one component's whole JSON Schema per call).
//!
//! Read from the component's own JSON Schema (`schema.zig`, the document the
//! `schema` op answers), so it can never say anything the loader does not
//! accept. Each field is `"<kind>; default <value>. <description>"`:
//!
//! ```
//! "damping": "number 0..20; default 5. How quickly it catches up, per second."
//! "preset":  "third_person|top_down|side_scroller|free; default third_person. …"
//! "target":  "entity id or null; default null. The entity the camera watches."
//! "reactions[].do": "destroy|set_field|…; default destroy. What happens: …"
//! ```
//!
//! A row table (`reactions`, `points`) is one line, then one line per row
//! field under `<table>[].<field>`. Pure std: no registry, no session.
const std = @import("std");

const Value = std.json.Value;
const Stringify = std.json.Stringify;
const Allocator = std.mem.Allocator;

/// The largest integer bound worth printing: a field whose bound is only its
/// type's (`0..4294967295`) says nothing a reader needs.
const loud_bound: f64 = 2_147_483_647;

/// Which of a component's fields to answer. Empty: all of them. A row table's
/// name keeps the table and every field of its rows; `table[].field` keeps one.
pub const Filter = struct {
    names: []const []const u8 = &.{},

    fn keeps(self: Filter, name: []const u8) bool {
        if (self.names.len == 0) return true;
        for (self.names) |wanted| {
            if (std.mem.eql(u8, wanted, name)) return true;
            // `reactions` keeps `reactions[].on`.
            if (std.mem.startsWith(u8, name, wanted) and std.mem.startsWith(u8, name[wanted.len..], "[].")) return true;
        }
        return false;
    }

    /// Whether `name` (a field or a `table[].field`) is one the filter asked for.
    fn asked(self: Filter, name: []const u8) bool {
        for (self.names) |wanted| {
            if (std.mem.eql(u8, wanted, name)) return true;
        }
        return false;
    }
};

/// Write `{"about": "...", "fields": {...}}` for one component's JSON Schema
/// (`schema`, already parsed). Answers how many lines it wrote, so a caller
/// can say which asked-for names matched nothing (`missing`).
pub fn writeComponent(arena: Allocator, jws: *Stringify, schema: Value, filter: Filter, missing: *std.ArrayList([]const u8)) !usize {
    try jws.beginObject();
    if (stringAt(schema, "description")) |about| {
        if (filter.names.len == 0) {
            try jws.objectField("about");
            try jws.write(about);
        }
    }
    try jws.objectField("fields");
    try jws.beginObject();
    var written: usize = 0;
    var found = std.StringHashMap(void).init(arena);
    if (objectAt(schema, "properties")) |properties| {
        var it = properties.iterator();
        while (it.next()) |entry| {
            written += try writeField(arena, jws, entry.key_ptr.*, entry.value_ptr.*, filter, &found);
        }
    }
    try jws.endObject();
    try jws.endObject();
    for (filter.names) |wanted| {
        if (!found.contains(wanted)) try missing.append(arena, wanted);
    }
    return written;
}

/// One field's line, or a row table's line and its rows' lines.
fn writeField(arena: Allocator, jws: *Stringify, name: []const u8, field: Value, filter: Filter, found: *std.StringHashMap(void)) !usize {
    var written: usize = 0;
    if (filter.keeps(name)) {
        if (filter.asked(name)) try found.put(name, {});
        try jws.objectField(name);
        try jws.write(try fieldLine(arena, field));
        written += 1;
    }
    if (rowFields(field)) |rows| {
        var it = rows.iterator();
        while (it.next()) |entry| {
            const path = try std.fmt.allocPrint(arena, "{s}[].{s}", .{ name, entry.key_ptr.* });
            if (!filter.keeps(path)) continue;
            if (filter.asked(path)) try found.put(path, {});
            try jws.objectField(path);
            try jws.write(try fieldLine(arena, entry.value_ptr.*));
            written += 1;
        }
    }
    return written;
}

/// A row table's row properties: an array whose items are objects.
fn rowFields(field: Value) ?std.json.ObjectMap {
    if (!typeIs(field, "array")) return null;
    const items = field.object.get("items") orelse return null;
    if (!typeIs(items, "object")) return null;
    return objectAt(items, "properties");
}

/// `"<kind>; default <value>. <description>"`, the parts that exist.
pub fn fieldLine(arena: Allocator, field: Value) ![]const u8 {
    var line: std.Io.Writer.Allocating = .init(arena);
    const w = &line.writer;
    try writeKind(w, field);
    if (field == .object) {
        if (field.object.get("default")) |default| {
            try w.writeAll("; default ");
            try writeDefault(w, default);
        }
        if (stringAt(field, "description")) |description| {
            try w.writeAll(". ");
            try w.writeAll(description);
        }
    }
    return line.written();
}

/// Whole descriptions, for `compactLines`.
pub const whole_clause = std.math.maxInt(usize);

/// **The compact form** (`get_schema`'s default and `how_to`'s, 2026-12-13):
/// `damping number 0..60 = 6: How quickly it catches up, per second`, a line a
/// field, in the order of `filter.names` when it has any. What a field does is
/// its description's first clause, left out past `clause_max` characters (0:
/// never shown). A row table is one line naming its columns, or with the filter
/// naming it, its columns' lines too. Names that match nothing are left out.
pub fn compactLines(arena: Allocator, schema: Value, filter: Filter, clause_max: usize) error{OutOfMemory}![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const properties = objectAt(schema, "properties") orelse return &.{};
    if (filter.names.len == 0) {
        for (properties.keys(), properties.values()) |name, field| try lines.append(arena, try compactLine(arena, name, field, clause_max));
        return lines.items;
    }
    for (filter.names) |wanted| {
        const bracket = std.mem.indexOf(u8, wanted, "[].");
        const name = if (bracket) |at| wanted[0..at] else wanted;
        const field = properties.get(name) orelse continue;
        const rows = rowFields(field);
        if (bracket) |at| {
            const column = wanted[at + 3 ..];
            const inner = (rows orelse continue).get(column) orelse continue;
            try lines.append(arena, try compactLine(arena, wanted, inner, clause_max));
            continue;
        }
        try lines.append(arena, try compactLine(arena, name, field, clause_max));
        if (rows) |columns| for (columns.keys(), columns.values()) |column, inner| {
            try lines.append(arena, try compactLine(arena, try std.fmt.allocPrint(arena, "{s}[].{s}", .{ name, column }), inner, clause_max));
        };
    }
    return lines.items;
}

fn compactLine(arena: Allocator, name: []const u8, field: Value, clause_max: usize) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeCompact(&out.writer, name, field, clause_max) catch return error.OutOfMemory;
    return out.written();
}

/// Whether `schema` has `field` (`size`, `reactions`, `reactions[].on`).
pub fn hasField(schema: Value, field: []const u8) bool {
    const properties = objectAt(schema, "properties") orelse return false;
    const bracket = std.mem.indexOf(u8, field, "[].") orelse return properties.contains(field);
    const rows = rowFields(properties.get(field[0..bracket]) orelse return false) orelse return false;
    return rows.contains(field[bracket + 3 ..]);
}

/// What a component is, in at most about `most` characters: its description's
/// first sentence, or its first clause when that is longer.
pub fn aboutLine(schema: Value, most: usize) []const u8 {
    const text = stringAt(schema, "description") orelse return "";
    const end = if (std.mem.indexOf(u8, text, ". ")) |at| at else std.mem.trimEnd(u8, text, ".").len;
    return if (end <= most) text[0..end] else firstClause(text, most);
}

fn writeCompact(w: *std.Io.Writer, name: []const u8, field: Value, clause_max: usize) !void {
    try w.print("{s} ", .{name});
    try writeKind(w, field);
    if (rowFields(field)) |columns| {
        try w.writeAll(" {");
        for (columns.keys(), 0..) |column, index| try w.print("{s}{s}", .{ if (index == 0) "" else ", ", column });
        try w.writeAll("}");
    } else if (field == .object) {
        if (field.object.get("default")) |default| {
            try w.writeAll(" = ");
            try writeDefault(w, default);
        }
    }
    const description = stringAt(field, "description") orelse "";
    const clause = if (clause_max == whole_clause) description else firstClause(description, clause_max);
    if (clause.len != 0) try w.print(": {s}", .{clause});
}

/// The first clause of a description, or "" past `most` characters: up to its
/// first full stop, semicolon, colon, dash or bracket.
fn firstClause(text: []const u8, most: usize) []const u8 {
    var end = text.len;
    for ([_][]const u8{ ". ", "; ", ": ", " (", " — ", " -- " }) |mark| {
        if (std.mem.indexOf(u8, text, mark)) |at| {
            if (at > 12) end = @min(end, at);
        }
    }
    const clause = std.mem.trimEnd(u8, text[0..end], " .,");
    if (clause.len <= most) return clause;
    // A long first clause still says most of it up to a comma.
    const comma = std.mem.lastIndexOfScalar(u8, clause[0..most], ',') orelse return "";
    return if (comma > 12) clause[0..comma] else "";
}

fn writeKind(w: *std.Io.Writer, field: Value) !void {
    if (field != .object) return w.writeAll("any");
    if (field.object.get("enum")) |variants| {
        if (variants == .array) {
            for (variants.array.items, 0..) |variant, index| {
                if (index > 0) try w.writeByte('|');
                try writeDefault(w, variant);
            }
            return;
        }
    }
    const kind = field.object.get("type") orelse return w.writeAll("any");
    if (kind == .array) {
        // `["integer", "null"]` is an entity field (`schema.zig`).
        if (kind.array.items.len == 2 and isString(kind.array.items[0], "integer") and isString(kind.array.items[1], "null"))
            return w.writeAll("entity id or null");
        for (kind.array.items, 0..) |item, index| {
            if (index > 0) try w.writeAll(" or ");
            if (item == .string) try w.writeAll(item.string);
        }
        return;
    }
    if (kind != .string) return w.writeAll("any");
    const name = kind.string;
    if (std.mem.eql(u8, name, "number") or std.mem.eql(u8, name, "integer")) {
        try w.writeAll(name);
        try writeRange(w, field);
    } else if (std.mem.eql(u8, name, "boolean")) {
        try w.writeAll("true|false");
    } else if (std.mem.eql(u8, name, "string")) {
        try w.writeAll("text");
        if (numberAt(field, "maxLength")) |most| try w.print(" up to {d} chars", .{@as(u64, @intFromFloat(most))});
    } else if (std.mem.eql(u8, name, "array")) {
        try writeArrayKind(w, field);
    } else {
        try w.writeAll(name);
    }
}

fn writeRange(w: *std.Io.Writer, field: Value) !void {
    const least = numberAt(field, "minimum");
    var most = numberAt(field, "maximum");
    if (most) |value| {
        if (value >= loud_bound) most = null;
    }
    if (least != null and most != null) {
        try w.writeByte(' ');
        try writeNumber(w, field.object.get("minimum").?);
        try w.writeAll("..");
        try writeNumber(w, field.object.get("maximum").?);
    } else if (least != null) {
        try w.writeAll(" >= ");
        try writeNumber(w, field.object.get("minimum").?);
    } else if (most != null) {
        try w.writeAll(" <= ");
        try writeNumber(w, field.object.get("maximum").?);
    }
}

fn writeArrayKind(w: *std.Io.Writer, field: Value) !void {
    const items = field.object.get("items");
    if (items != null and typeIs(items.?, "object")) {
        try w.writeAll("rows");
        if (numberAt(field, "maxItems")) |most| try w.print(", at most {d}", .{@as(u64, @intFromFloat(most))});
        return;
    }
    const least = numberAt(field, "minItems");
    const most = numberAt(field, "maxItems");
    const element: []const u8 = if (items) |item| (stringAt(item, "type") orelse "value") else "value";
    if (least != null and most != null and least.? == most.?) {
        try w.print("[{d} {s}s]", .{ @as(u64, @intFromFloat(most.?)), element });
    } else if (least != null and most != null) {
        try w.print("[{d}-{d} {s}s]", .{ @as(u64, @intFromFloat(least.?)), @as(u64, @intFromFloat(most.?)), element });
    } else if (most != null) {
        try w.print("[up to {d} {s}s]", .{ @as(u64, @intFromFloat(most.?)), element });
    } else {
        try w.print("[{s}s]", .{element});
    }
}

/// A default as the agent would write it: a word bare, an empty string `""`,
/// numbers in their written form, anything else as compact JSON.
fn writeDefault(w: *std.Io.Writer, value: Value) !void {
    switch (value) {
        .string => |text| if (text.len == 0) try w.writeAll("\"\"") else try w.writeAll(text),
        .number_string => |text| try w.writeAll(text),
        else => try Stringify.value(value, .{}, w),
    }
}

fn writeNumber(w: *std.Io.Writer, value: Value) !void {
    switch (value) {
        .number_string => |text| try w.writeAll(text),
        .integer => |integer| try w.print("{d}", .{integer}),
        .float => |float| try w.print("{d}", .{float}),
        else => try Stringify.value(value, .{}, w),
    }
}

fn numberAt(value: Value, key: []const u8) ?f64 {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return switch (found) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn stringAt(value: Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .string) found.string else null;
}

fn objectAt(value: Value, key: []const u8) ?std.json.ObjectMap {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .object) found.object else null;
}

fn typeIs(value: Value, name: []const u8) bool {
    const kind = stringAt(value, "type") orelse return false;
    return std.mem.eql(u8, kind, name);
}

fn isString(value: Value, text: []const u8) bool {
    return value == .string and std.mem.eql(u8, value.string, text);
}

test {
    _ = @import("schema_summary_tests.zig");
}
