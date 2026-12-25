//! **Reading and writing an effect file** (docs/EFFECTS.md). Every key, its
//! limits and its help come from the declarations in `definition.zig`, so a
//! field exists once: here is only how each kind of value looks in JSON.
//!
//! What a value may look like:
//! - a **range** is a number, or `[least, most]`;
//! - a **curve** is a number, values spread evenly (`[0, 1, 0]`), or keys
//!   (`[[0, 0], [0.2, 1], [1, 0]]`);
//! - a **colour** is `"#ff7a1a"`, `"#ff7a1a80"` or light as `[r, g, b]` /
//!   `[r, g, b, solid]`; a **gradient** is a colour, colours spread evenly, or
//!   `[[0, "#fff"], [0.3, "#f80"], [1, "#0000"]]`.
//!
//! A wrong file is refused with one sentence that says where and what: an
//! unknown key comes with the nearest real one. What cannot be drawn as
//! written is refused here, so everything after this file may trust a
//! `Definition` it was given.
const std = @import("std");
const definition_mod = @import("definition.zig");
const curve_mod = @import("curve.zig");
const settings_mod = @import("settings.zig");
const formats = @import("../project/formats.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Definition = definition_mod.Definition;
const Info = definition_mod.Info;
const Range = curve_mod.Range;
const Curve = curve_mod.Curve;
const Gradient = curve_mod.Gradient;
const Color = curve_mod.Color;

/// The largest file read: a hundred times a long one.
pub const max_bytes = 256 * 1024;

/// What is wrong with a file, in one sentence.
pub const Diag = struct {
    buffer: [400]u8 = undefined,
    length: usize = 0,
    /// The line and the column where the JSON itself breaks off, counted from
    /// 1. 0 when the JSON is whole and something it says is wrong: the message
    /// names that by its place (`emitters[1].rate`).
    line: u32 = 0,
    column: u32 = 0,

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }

    pub fn set(self: *Diag, comptime text: []const u8, args: anytype) void {
        var writer = std.Io.Writer.fixed(&self.buffer);
        writer.print(text, args) catch {};
        self.length = writer.end;
        self.line = 0;
        self.column = 0;
    }
};

pub const Error = error{ InvalidEffect, OutOfMemory };

/// Read `text` into a definition held by `arena` (whatever it points at too).
pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) Error!*Definition {
    if (text.len > max_bytes) {
        diag.set("the file is {d} bytes; an effect is at most {d}", .{ text.len, max_bytes });
        return error.InvalidEffect;
    }
    const root = try readJson(arena, text, diag);
    const document = formats.today(arena, .effect, root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        diag.set("{s}", .{formats.why(&words, .effect, root, err)});
        return error.InvalidEffect;
    };
    return parseValue(arena, document, diag);
}

/// Read a parsed JSON object into a definition held by `arena`.
pub fn parseValue(arena: Allocator, root: Value, diag: *Diag) Error!*Definition {
    const out = try arena.create(Definition);
    out.* = .{};
    const place: Place = .{ .name = "" };
    try readObject(Definition, arena, root, &place, diag, out);
    try settings_mod.validate(out, diag);
    return out;
}

/// The JSON of a file. What is not JSON is refused with the line and the
/// column where it breaks off, and with the mistake that stands there.
fn readJson(arena: Allocator, text: []const u8, diag: *Diag) Error!Value {
    var where: std.json.Diagnostics = .{};
    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    scanner.enableDiagnostics(&where);
    return std.json.parseFromTokenSourceLeaky(Value, arena, &scanner, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // A file is at most `max_bytes` long, so both fit.
        const line: u32 = @intCast(where.getLine());
        const column: u32 = @intCast(where.getColumn());
        if (err == error.DuplicateField) {
            diag.set("a key is written twice in the same block, the second time in line {d}", .{line});
        } else {
            const in_text = scanner.state == .string;
            diag.set("not valid JSON at line {d}, column {d}{s}", .{ line, column, mistakeAt(text, @min(scanner.cursor, text.len), in_text) });
        }
        diag.line = line;
        diag.column = column;
        return error.InvalidEffect;
    };
}

/// What a hand did wrong where the JSON breaks off: the byte at `at` is the
/// first that cannot stand there, `in_text` when it is between two quotes.
/// Nothing when it is none of the usual mistakes.
fn mistakeAt(text: []const u8, at: usize, in_text: bool) []const u8 {
    if (at == text.len) return ": it ends before everything in it is closed";
    const next = text[at];
    if (in_text) return if (next == '\n' or next == '\r') ": a text is not closed with its quote" else "";
    if (std.mem.startsWith(u8, text[at..], "//") or std.mem.startsWith(u8, text[at..], "/*")) return ": JSON has no comments";
    if (next == '\'') return ": a text goes in double quotes";
    var before = at;
    while (before > 0 and std.ascii.isWhitespace(text[before - 1])) before -= 1;
    if (before == 0) return "";
    const last = text[before - 1];
    if (next == '}' or next == ']') return switch (last) {
        ',' => ": a comma before a closing bracket",
        ':' => ": a value is missing before it",
        else => ": a value is missing before it, or it is another bracket that is open",
    };
    const begins = std.mem.findScalar(u8, "\"{[", next) != null;
    // Nothing between the two: it breaks off inside a word or a number.
    if (before == at and !begins and std.ascii.isAlphanumeric(last)) return ": that is no number, and not `true`, `false` or `null`";
    const ended = std.ascii.isAlphanumeric(last) or std.mem.findScalar(u8, "\"}]", last) != null;
    if (ended and (begins or next == '-' or std.ascii.isAlphanumeric(next))) return ": a comma or a colon is missing before it";
    if (std.ascii.isAlphabetic(next)) return ": a text goes in double quotes, and `true` and `false` are written small";
    return "";
}

/// Where in the file a value is, for messages.
const Place = struct {
    parent: ?*const Place = null,
    name: []const u8,
    index: ?usize = null,

    pub fn format(self: *const Place, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.parent) |parent| {
            try parent.format(writer);
            if (parent.name.len > 0) try writer.writeByte('.');
        }
        try writer.writeAll(self.name);
        if (self.index) |index| try writer.print("[{d}]", .{index});
    }
};

fn refuse(diag: *Diag, place: *const Place, comptime text: []const u8, args: anytype) Error {
    var writer = std.Io.Writer.fixed(&diag.buffer);
    if (place.name.len > 0) writer.print("{f}: ", .{place}) catch {};
    writer.print(text, args) catch {};
    diag.length = writer.end;
    diag.line = 0;
    diag.column = 0;
    return error.InvalidEffect;
}

/// Whether `T` is a `definition.Text`.
fn isText(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "max_len");
}

fn readObject(comptime T: type, arena: Allocator, value: Value, place: *const Place, diag: *Diag, out: *T) Error!void {
    if (value != .object) return refuse(diag, place, "expected a block in braces, `{{...}}`", .{});
    const names = @typeInfo(T).@"struct".field_names;
    var entries = value.object.iterator();
    entries: while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        inline for (names) |name| {
            if (std.mem.eql(u8, name, key)) {
                const inner: Place = .{ .parent = place, .name = name };
                try readValue(@FieldType(T, name), arena, entry.value_ptr.*, &inner, @field(T.info, name), diag, &@field(out, name));
                continue :entries;
            }
        }
        if (T == Definition and std.mem.eql(u8, key, "$schema")) continue;
        var nearest = Nearest.init(key);
        inline for (names) |name| nearest.consider(name);
        if (nearest.best) |best| return refuse(diag, place, "there is no `{s}`; did you mean `{s}`?", .{ clip(key), best });
        return refuse(diag, place, "there is no `{s}`; it has {s}", .{ clip(key), comptime nameList(names) });
    }
}

/// A key as a message may carry it: a hostile one is not echoed whole.
fn clip(text: []const u8) []const u8 {
    return text[0..@min(text.len, 40)];
}

fn nameList(comptime names: []const []const u8) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (names, 0..) |name, index| text = text ++ (if (index > 0) ", " else "") ++ name;
        return if (text.len > 240) text[0..240] ++ "..." else text;
    }
}

fn readValue(comptime T: type, arena: Allocator, value: Value, place: *const Place, comptime info: Info, diag: *Diag, out: *T) Error!void {
    switch (T) {
        f32 => out.* = try readNumber(value, place, info, diag),
        bool => out.* = switch (value) {
            .bool => |truth| truth,
            else => return refuse(diag, place, "expected true or false", .{}),
        },
        u32 => {
            const number = try readNumber(value, place, info, diag);
            if (@round(number) != number) return refuse(diag, place, "expected a whole number, not {d}", .{number});
            if (number < 0) return refuse(diag, place, "expected a whole number of 0 or more", .{});
            out.* = @intFromFloat(number);
        },
        Range => out.* = try readRange(value, place, info, diag),
        Curve => out.* = try readCurve(value, place, info, diag),
        Color => out.* = try readColor(value, place, info, diag),
        Gradient => out.* = try readGradient(value, place, info, diag),
        [3]f32 => {
            const items = if (value == .array) value.array.items else return refuse(diag, place, "expected three numbers, `[x, y, z]`", .{});
            if (items.len != 3) return refuse(diag, place, "expected three numbers, `[x, y, z]`, not {d}", .{items.len});
            for (items, out) |item, *lane| lane.* = try readNumber(item, place, info, diag);
        },
        else => switch (@typeInfo(T)) {
            .optional => |optional| {
                if (value == .null) {
                    out.* = null;
                    return;
                }
                var inner: optional.child = if (@typeInfo(optional.child) == .@"struct" and optional.child != Gradient) .{} else undefined;
                try readValue(optional.child, arena, value, place, info, diag, &inner);
                out.* = inner;
            },
            .@"enum" => |enumeration| {
                const text = if (value == .string) value.string else return refuse(diag, place, "expected one of {s}", .{comptime nameList(enumeration.field_names)});
                out.* = std.meta.stringToEnum(T, text) orelse {
                    var nearest = Nearest.init(text);
                    inline for (enumeration.field_names) |name| nearest.consider(name);
                    if (nearest.best) |best| return refuse(diag, place, "`{s}` is not one of its kinds; did you mean `{s}`?", .{ clip(text), best });
                    return refuse(diag, place, "`{s}` is not one of {s}", .{ clip(text), comptime nameList(enumeration.field_names) });
                };
            },
            .pointer => |pointer| {
                const Item = pointer.child;
                const items = if (value == .array) value.array.items else return refuse(diag, place, "expected a list, `[...]`", .{});
                const most = comptime mostItems(Item);
                if (items.len > most) return refuse(diag, place, "it has {d} entries; the most is {d}", .{ items.len, most });
                const list = try arena.alloc(Item, items.len);
                for (items, list, 0..) |item, *slot, index| {
                    slot.* = .{};
                    const inner: Place = .{ .parent = place.parent, .name = place.name, .index = index };
                    try readValue(Item, arena, item, &inner, info, diag, slot);
                }
                out.* = list;
            },
            .@"struct" => if (comptime isText(T)) {
                const text = if (value == .string) value.string else return refuse(diag, place, "expected a text in quotes", .{});
                if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return refuse(diag, place, "the text is not readable", .{});
                out.* = T.of(text) orelse return refuse(diag, place, "the text is {d} bytes long; the most is {d}", .{ text.len, T.max_len });
            } else try readObject(T, arena, value, place, diag, out),
            else => @compileError("an effect file has no " ++ @typeName(T)),
        },
    }
}

/// The most entries a list of `Item` holds.
fn mostItems(comptime Item: type) usize {
    return switch (Item) {
        definition_mod.Force => definition_mod.max_forces,
        definition_mod.Setting => definition_mod.max_settings,
        definition_mod.Path => definition_mod.max_drives,
        definition_mod.Pour => definition_mod.max_pours,
        else => definition_mod.max_parts,
    };
}

fn numberOf(value: Value) ?f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

/// A number, as the 32 bits it is kept in: 0.1 is written a hair under the
/// 0.1 a field may go down to, and is the same number.
fn readNumber(value: Value, place: *const Place, comptime info: Info, diag: *Diag) Error!f32 {
    const written = numberOf(value) orelse return refuse(diag, place, "expected a number", .{});
    if (!std.math.isFinite(written)) return refuse(diag, place, "expected a number", .{});
    const number: f32 = @floatCast(written);
    if (number < info.least or number > info.most) {
        return refuse(diag, place, "{d} is out of range: it goes from {d} to {d}", .{ written, info.least, info.most });
    }
    return number;
}

fn readRange(value: Value, place: *const Place, comptime info: Info, diag: *Diag) Error!Range {
    if (value == .array) {
        const items = value.array.items;
        if (items.len != 2) return refuse(diag, place, "expected a number or `[least, most]`, not {d} numbers", .{items.len});
        const first = try readNumber(items[0], place, info, diag);
        const second = try readNumber(items[1], place, info, diag);
        return .{ .low = @min(first, second), .high = @max(first, second) };
    }
    if (numberOf(value) == null) return refuse(diag, place, "expected a number or `[least, most]`", .{});
    return .one(try readNumber(value, place, info, diag));
}

/// How far along a key is, and that it comes after the one before.
fn readAlong(value: Value, place: *const Place, diag: *Diag, before: f32) Error!f32 {
    const written = numberOf(value) orelse return refuse(diag, place, "a key is `[along, value]`, and along is a number from 0 to 1", .{});
    const along: f32 = @floatCast(written);
    if (!(along >= 0 and along <= 1)) return refuse(diag, place, "a key is at {d}; keys go from 0 (the start) to 1 (the end)", .{written});
    if (along < before) return refuse(diag, place, "the keys go backwards at {d}", .{along});
    return along;
}

fn readCurve(value: Value, place: *const Place, comptime info: Info, diag: *Diag) Error!Curve {
    if (value != .array) {
        if (numberOf(value) == null) return refuse(diag, place, "expected a number, values from start to end `[0, 1, 0]`, or keys `[[0, 0], [0.2, 1], [1, 0]]`", .{});
        return .flat(try readNumber(value, place, info, diag));
    }
    const items = value.array.items;
    if (items.len == 0) return refuse(diag, place, "the curve is empty", .{});
    if (items.len > curve_mod.max_keys) return refuse(diag, place, "the curve has {d} keys; the most is {d}", .{ items.len, curve_mod.max_keys });
    if (items[0] == .array) {
        var out: Curve = .{ .count = @intCast(items.len) };
        var before: f32 = 0;
        for (items, out.keys[0..items.len]) |item, *key| {
            const pair = if (item == .array) item.array.items else return refuse(diag, place, "every key is `[along, value]`", .{});
            if (pair.len != 2) return refuse(diag, place, "every key is `[along, value]`", .{});
            before = try readAlong(pair[0], place, diag, before);
            key.* = .{ .at = before, .value = try readNumber(pair[1], place, info, diag) };
        }
        return out;
    }
    var values: [curve_mod.max_keys]f32 = undefined;
    for (items, values[0..items.len]) |item, *slot| slot.* = try readNumber(item, place, info, diag);
    return .even(values[0..items.len]);
}

/// Whether a list is the numbers of one colour.
fn isLight(items: []const Value) bool {
    if (items.len != 3 and items.len != 4) return false;
    for (items) |item| if (numberOf(item) == null) return false;
    return true;
}

fn readColor(value: Value, place: *const Place, comptime info: Info, diag: *Diag) Error!Color {
    switch (value) {
        .string => |text| return curve_mod.parseHex(text) orelse refuse(diag, place, "`{s}` is not a colour; write `#rrggbb`, or `#rrggbbaa` with how solid it is", .{clip(text)}),
        .array => |list| {
            if (!isLight(list.items)) return refuse(diag, place, "expected a colour: `\"#ff7a1a\"` or light, `[r, g, b]`", .{});
            var out: Color = curve_mod.white;
            for (list.items, out[0..list.items.len]) |item, *lane| lane.* = try readNumber(item, place, info, diag);
            if (out[3] > 1) return refuse(diag, place, "how solid a colour is goes from 0 to 1, not {d}", .{out[3]});
            return out;
        },
        else => return refuse(diag, place, "expected a colour: `\"#ff7a1a\"` or light, `[r, g, b]`", .{}),
    }
}

fn readGradient(value: Value, place: *const Place, comptime info: Info, diag: *Diag) Error!Gradient {
    if (value != .array or isLight(value.array.items)) return .flat(try readColor(value, place, info, diag));
    const items = value.array.items;
    if (items.len == 0) return refuse(diag, place, "it has no colour", .{});
    if (items.len > curve_mod.max_keys) return refuse(diag, place, "it has {d} colours; the most is {d}", .{ items.len, curve_mod.max_keys });
    // `[along, colour]` pairs, or colours spread evenly.
    if (items[0] == .array and !isLight(items[0].array.items)) {
        var out: Gradient = .{ .count = @intCast(items.len) };
        var before: f32 = 0;
        for (items, out.keys[0..items.len]) |item, *key| {
            const pair = if (item == .array) item.array.items else return refuse(diag, place, "every stop is `[along, colour]`", .{});
            if (pair.len != 2) return refuse(diag, place, "every stop is `[along, colour]`", .{});
            before = try readAlong(pair[0], place, diag, before);
            key.* = .{ .at = before, .color = try readColor(pair[1], place, info, diag) };
        }
        return out;
    }
    var colors: [curve_mod.max_keys]Color = undefined;
    for (items, colors[0..items.len]) |item, *slot| slot.* = try readColor(item, place, info, diag);
    return .even(colors[0..items.len]);
}

// ─── Writing ─────────────────────────────────────────────────────────────────

/// Write `definition` as the file a person reads: its fields in order, those
/// at their default left out, a short block on one line. What this writes
/// reads back as the same definition.
pub fn write(writer: *std.Io.Writer, definition: *const Definition) std.Io.Writer.Error!void {
    try writeBlock(Definition, writer, definition, 0);
    try writer.writeByte('\n');
}

/// `definition` as text. Caller frees.
pub fn stringify(allocator: Allocator, definition: *const Definition) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    write(&out.writer, definition) catch return error.OutOfMemory;
    return formats.stamp(allocator, .effect, try out.toOwnedSlice());
}

/// `definition` as text that has been read back, or in `diag` why nobody could
/// read it. Held by `arena`.
pub fn stringifyReadable(arena: Allocator, definition: *const Definition, diag: *Diag) Error![]const u8 {
    const text = try stringify(arena, definition);
    _ = try parse(arena, text, diag);
    return text;
}

fn indent(writer: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
    try writer.writeByte('\n');
    for (0..depth) |_| try writer.writeAll("  ");
}

/// Whether a block is written on one line: the small ones inside a part.
fn isSmall(comptime T: type) bool {
    return switch (T) {
        definition_mod.Shape, definition_mod.ParentEvent, definition_mod.Plays, definition_mod.Sheet, definition_mod.ParticleLight, definition_mod.Force => true,
        else => false,
    };
}

fn writeBlock(comptime T: type, writer: *std.Io.Writer, block: *const T, depth: usize) std.Io.Writer.Error!void {
    const small = comptime isSmall(T);
    const plain: T = .{};
    var written: usize = 0;
    try writer.writeByte('{');
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const value = &@field(block, name);
        if (!equal(@FieldType(T, name), value, &@field(plain, name))) {
            if (written > 0) try writer.writeByte(',');
            if (small) try writer.writeByte(' ') else try indent(writer, depth + 1);
            try writer.writeAll("\"" ++ name ++ "\": ");
            try writeValue(@FieldType(T, name), writer, value, depth + 1);
            written += 1;
        }
    }
    if (written > 0) {
        if (small) try writer.writeByte(' ') else try indent(writer, depth);
    }
    try writer.writeByte('}');
}

/// One value as the file writes it.
pub fn writeAny(comptime T: type, writer: *std.Io.Writer, value: *const T) std.Io.Writer.Error!void {
    return writeValue(T, writer, value, 0);
}

fn writeValue(comptime T: type, writer: *std.Io.Writer, value: *const T, depth: usize) std.Io.Writer.Error!void {
    switch (T) {
        f32 => try writer.print("{d}", .{value.*}),
        u32 => try writer.print("{d}", .{value.*}),
        bool => try writer.writeAll(if (value.*) "true" else "false"),
        [3]f32 => try writer.print("[{d}, {d}, {d}]", .{ value[0], value[1], value[2] }),
        Range => if (value.low == value.high) try writer.print("{d}", .{value.low}) else try writer.print("[{d}, {d}]", .{ value.low, value.high }),
        Color => try writeColor(writer, value.*),
        Curve => {
            const keys = value.slice();
            if (keys.len == 1) return writer.print("{d}", .{keys[0].value});
            const spread = isEven(keys);
            try writer.writeByte('[');
            for (keys, 0..) |key, index| {
                if (index > 0) try writer.writeAll(", ");
                if (spread) try writer.print("{d}", .{key.value}) else try writer.print("[{d}, {d}]", .{ key.at, key.value });
            }
            try writer.writeByte(']');
        },
        Gradient => {
            const keys = value.slice();
            if (keys.len == 1) return writeColor(writer, keys[0].color);
            const spread = isEven(keys);
            try writer.writeByte('[');
            for (keys, 0..) |key, index| {
                if (index > 0) try writer.writeAll(", ");
                if (!spread) try writer.print("[{d}, ", .{key.at});
                try writeColor(writer, key.color);
                if (!spread) try writer.writeByte(']');
            }
            try writer.writeByte(']');
        },
        else => switch (@typeInfo(T)) {
            .optional => |optional| if (value.*) |*inner| try writeValue(optional.child, writer, inner, depth) else try writer.writeAll("null"),
            .@"enum" => try writer.print("\"{s}\"", .{@tagName(value.*)}),
            .pointer => |pointer| {
                const flat = comptime isText(pointer.child);
                try writer.writeByte('[');
                for (value.*, 0..) |*item, index| {
                    if (index > 0) try writer.writeAll(if (flat) ", " else ",");
                    if (!flat) try indent(writer, depth + 1);
                    try writeValue(pointer.child, writer, item, depth + 1);
                }
                if (!flat) try indent(writer, depth);
                try writer.writeByte(']');
            },
            .@"struct" => if (comptime isText(T)) try std.json.Stringify.encodeJsonString(value.slice(), .{}, writer) else try writeBlock(T, writer, value, depth),
            else => @compileError("an effect file has no " ++ @typeName(T)),
        },
    }
}

/// Whether the keys are where values spread evenly would be.
fn isEven(keys: anytype) bool {
    if (keys.len < 2) return true;
    for (keys, 0..) |key, index| {
        const along = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(keys.len - 1));
        if (key.at != along) return false;
    }
    return true;
}

fn writeColor(writer: *std.Io.Writer, color: Color) std.Io.Writer.Error!void {
    var buffer: [9]u8 = undefined;
    if (curve_mod.hexOf(color, &buffer)) |text| return writer.print("\"{s}\"", .{text});
    try writer.print("[{d}, {d}, {d}", .{ color[0], color[1], color[2] });
    if (color[3] != 1) try writer.print(", {d}", .{color[3]});
    try writer.writeByte(']');
}

/// Whether two values of a definition are the same, lists and all.
pub fn equal(comptime T: type, left: *const T, right: *const T) bool {
    switch (T) {
        Range => return left.eql(right.*),
        Curve => return left.eql(right),
        Gradient => return left.eql(right),
        else => switch (@typeInfo(T)) {
            .optional => |optional| {
                if (left.* == null or right.* == null) return left.* == null and right.* == null;
                return equal(optional.child, &left.*.?, &right.*.?);
            },
            .pointer => |pointer| {
                if (left.len != right.len) return false;
                for (left.*, right.*) |*one, *other| if (!equal(pointer.child, one, other)) return false;
                return true;
            },
            .array => |array| {
                for (left, right) |*one, *other| if (!equal(array.child, one, other)) return false;
                return true;
            },
            .@"struct" => |structure| {
                if (comptime isText(T)) return left.eql(right.slice());
                inline for (structure.field_names) |name| {
                    if (!equal(@FieldType(T, name), &@field(left, name), &@field(right, name))) return false;
                }
                return true;
            },
            else => return left.* == right.*,
        },
    }
}

/// A copy of `definition` with nothing shared, held by `arena`.
pub fn clone(arena: Allocator, definition: *const Definition) error{OutOfMemory}!*Definition {
    const out = try arena.create(Definition);
    out.* = try cloneValue(Definition, arena, definition);
    return out;
}

fn cloneValue(comptime T: type, arena: Allocator, value: *const T) error{OutOfMemory}!T {
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            const list = try arena.alloc(pointer.child, value.len);
            for (value.*, list) |*from, *to| to.* = try cloneValue(pointer.child, arena, from);
            return list;
        },
        .@"struct" => |structure| {
            if (comptime !holdsList(T)) return value.*;
            var out: T = undefined;
            inline for (structure.field_names) |name| @field(out, name) = try cloneValue(@FieldType(T, name), arena, &@field(value, name));
            return out;
        },
        else => return value.*,
    }
}

/// Whether a `T` has a list anywhere inside: what a plain copy would share.
fn holdsList(comptime T: type) bool {
    comptime {
        switch (@typeInfo(T)) {
            .pointer => return true,
            .@"struct" => |structure| {
                for (structure.field_types) |Field| if (holdsList(Field)) return true;
                return false;
            },
            else => return false,
        }
    }
}

test {
    _ = @import("format_tests.zig");
}
