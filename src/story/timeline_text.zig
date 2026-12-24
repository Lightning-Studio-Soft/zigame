//! **A time line, written back to its file** (docs/STORY.md → "Changing one by
//! hand and by tool"): what every door that changes one writes, a new one and an
//! old one alike.
//!
//! ```json
//! {
//!   "length": 12,
//!   "shots": [
//!     { "at": 0, "name": "yard", "position": [0, 6, 14], "look_at": "Gate" },
//!     { "at": 4, "frame": ["Guard"], "size": "close" }
//!   ]
//! }
//! ```
//!
//! One row is one line, so moving a key changes one line of the file: a person
//! reads the change in a diff and two people's changes merge. Keys come in the
//! order the format lists them, a row's own in the order somebody wrote them.
const std = @import("std");
const file_mod = @import("timeline_file.zig");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Writer = std.Io.Writer;

/// Write a whole file. Every key of `file` is one the format has: what this is
/// given has been read by `timeline_file.parseValue`.
pub fn write(writer: *Writer, file: *const ObjectMap) Writer.Error!void {
    try writer.writeAll("{");
    var count: usize = 0;
    inline for (@typeInfo(file_mod.File).@"struct".field_names) |name| {
        if (file.get(name)) |value| {
            try writer.writeAll(if (count > 0) ",\n  " else "\n  ");
            count += 1;
            try writer.print("\"{s}\": ", .{name});
            if (value == .array and value.array.items.len > 0) try writeRows(writer, value.array.items) else try writeInline(writer, value);
        }
    }
    try writer.writeAll(if (count > 0) "\n}\n" else "}\n");
}

fn writeRows(writer: *Writer, rows: []const Value) Writer.Error!void {
    try writer.writeAll("[\n");
    for (rows, 0..) |row, index| {
        try writer.writeAll("    ");
        try writeInline(writer, row);
        try writer.writeAll(if (index + 1 < rows.len) ",\n" else "\n");
    }
    try writer.writeAll("  ]");
}

/// One value on one line: a row, as every answer shows it too.
pub fn writeInline(writer: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |flag| try writer.print("{}", .{flag}),
        .integer => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{d}", .{number}),
        .number_string => |text| try writer.writeAll(text),
        .string => |text| try std.json.Stringify.encodeJsonString(text, .{}, writer),
        .array => |list| {
            try writer.writeAll("[");
            for (list.items, 0..) |item, index| {
                if (index > 0) try writer.writeAll(", ");
                try writeInline(writer, item);
            }
            try writer.writeAll("]");
        },
        .object => |object| {
            if (object.count() == 0) return writer.writeAll("{}");
            try writer.writeAll("{ ");
            var entries = object.iterator();
            var index: usize = 0;
            while (entries.next()) |entry| : (index += 1) {
                if (index > 0) try writer.writeAll(", ");
                try std.json.Stringify.encodeJsonString(entry.key_ptr.*, .{}, writer);
                try writer.writeAll(": ");
                try writeInline(writer, entry.value_ptr.*);
            }
            try writer.writeAll(" }");
        },
    }
}

/// A row of the engine's own as the JSON a person would have written: what it
/// says beside the defaults, `at` always first, and what a row can't leave out (a
/// lamp that goes out has the value 0). On `arena`.
pub fn valueOf(arena: std.mem.Allocator, comptime Row: type, row: *const Row) error{OutOfMemory}!Value {
    var object: ObjectMap = .empty;
    const usual: Row = .{};
    inline for (@typeInfo(Row).@"struct".field_names) |name| {
        const said = @field(row, name);
        if (comptime std.mem.eql(u8, name, "at") or isNeeded(Row, name)) {
            try object.put(arena, name, try valueFrom(arena, said));
        } else if (!isSame(@TypeOf(said), said, @field(usual, name))) {
            try object.put(arena, name, try valueFrom(arena, said));
        }
    }
    return .{ .object = object };
}

fn isNeeded(comptime Row: type, comptime name: []const u8) bool {
    if (!@hasDecl(Row, "required")) return false;
    for (Row.required) |needed| if (std.mem.eql(u8, needed, name)) return true;
    return false;
}

fn isSame(comptime T: type, left: T, right: T) bool {
    switch (@typeInfo(T)) {
        .pointer => {
            if (left.len != right.len) return false;
            for (left, right) |one, other| if (!isSame(@TypeOf(one), one, other)) return false;
            return true;
        },
        .optional => {
            if (left == null or right == null) return left == null and right == null;
            return isSame(@TypeOf(left.?), left.?, right.?);
        },
        else => return std.meta.eql(left, right),
    }
}

fn valueFrom(arena: std.mem.Allocator, said: anytype) error{OutOfMemory}!Value {
    const T = @TypeOf(said);
    if (T == []const u8) return .{ .string = said };
    return switch (@typeInfo(T)) {
        .bool => .{ .bool = said },
        .int => .{ .integer = @intCast(said) },
        .float => numberValue(said),
        .@"enum" => .{ .string = @tagName(said) },
        .optional => if (said) |inner| valueFrom(arena, inner) else .null,
        .array, .pointer => {
            var list: std.json.Array = .init(arena);
            for (said) |item| try list.append(try valueFrom(arena, item));
            return .{ .array = list };
        },
        .@"union" => keyValue(arena, said),
        else => comptime unreachable,
    };
}

/// What a key sets its field to, as a file has it.
pub fn keyValue(arena: std.mem.Allocator, said: file_mod.KeyValue) error{OutOfMemory}!Value {
    switch (said) {
        .number => |number| return closeValue(number),
        .flag => |flag| return .{ .bool = flag },
        .text => |text| return .{ .string = text },
        .lanes => |lanes| {
            var list: std.json.Array = .init(arena);
            for (lanes.values[0..lanes.count]) |lane| try list.append(closeValue(lane));
            return .{ .array = list };
        },
    }
}

/// What a field has, near enough to be the same: to the thousandth, or to six digits
/// where that is nearer (a fog is 0.0014 thick).
fn closeValue(number: f64) Value {
    if (number == 0 or !(@abs(number) < 100)) return numberValue(number);
    const scale = std.math.pow(f64, 10, 5 - @floor(@log10(@abs(number))));
    if (!std.math.isFinite(scale)) return .{ .integer = 0 };
    const near = @round(number * scale) / scale;
    return if (@round(near) == near) .{ .integer = @intFromFloat(near) } else .{ .float = near };
}

/// A number the way somebody writes it: to the thousandth, and 4 for 4.0.
pub fn numberValue(number: f64) Value {
    const near = @round(number * 1000) / 1000;
    if (@round(near) == near and @abs(near) < 1e15) return .{ .integer = @intFromFloat(near) };
    return .{ .float = near };
}

test {
    _ = @import("timeline_text_tests.zig");
}
