//! **A story file's JSON, read into plain structs** (docs/STORY.md): the one
//! reader behind `timelines/*.timeline.json`, `talks/*.talk.json` and
//! `quests/*.quest.json`.
//!
//! A row type is an ordinary struct whose fields have defaults; the JSON keys
//! are the field names, so the struct is the file format. What a type may add:
//!
//!   - `pub const required = [_][]const u8{"entity"}`: keys a row can't leave out;
//!   - `pub const ranges = .{ .fov = .{ 1, 170 } }`: the smallest and largest
//!     number a field takes (each lane of a list of numbers too);
//!   - `pub const longest = .{ .say = 191 }`: the most bytes a text takes, for
//!     one that is shown on a screen;
//!   - `pub const most = .{ .points = 64 }`: the most a list holds;
//!   - `pub const about = .{ .fov = "..." }`: one line a field, for `describe`;
//!   - `pub fn readJson(reader: *Reader, value: Value) Error!Self`: its own reading.
//!
//! Everything read is kept on the arena the caller gives. A message names the
//! place the way a person would look for it (`shots[2].fov must be a number
//! from 1 to 170`), and an unknown key says what it was probably meant to be.
//! Nothing here opens a file or knows a project. A stranger's file is refused
//! by size and by depth before it is parsed, and every number is finite.
const std = @import("std");
const json_depth = @import("../util/json_depth.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;

pub const Error = error{
    /// Not JSON, too large or nested too deep.
    InvalidJson,
    /// A key or a value the format does not have; `Diag` says which.
    InvalidField,
    OutOfMemory,
};

/// Longest name, path or line of text, in bytes.
pub const max_text: usize = 1000;

/// What went wrong, in one sentence.
pub const Diag = struct {
    buffer: [360]u8 = undefined,
    length: usize = 0,

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }

    pub fn set(self: *Diag, comptime format: []const u8, args: anytype) void {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        // A message longer than the buffer is simply cut.
        writer.print(format, args) catch {};
        self.length = writer.buffered().len;
    }
};

/// The JSON value of `text`, on `arena`. A mistake in the JSON itself is
/// placed by line and column.
pub fn parseText(arena: Allocator, text: []const u8, max_bytes: usize, diag: *Diag) Error!Value {
    diag.length = 0;
    if (text.len > max_bytes) {
        diag.set("the file is {d} bytes; at most {d} are read", .{ text.len, max_bytes });
        return error.InvalidJson;
    }
    if (json_depth.exceeds(text, json_depth.max_depth)) {
        diag.set("lists and objects are nested deeper than {d} levels", .{json_depth.max_depth});
        return error.InvalidJson;
    }
    var where: std.json.Diagnostics = .{};
    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    scanner.enableDiagnostics(&where);
    return std.json.parseFromTokenSourceLeaky(Value, arena, &scanner, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            diag.set("line {d}, column {d}: not valid JSON ({s})", .{ @max(where.getLine(), 1), @max(where.getColumn(), 1), @errorName(err) });
            return error.InvalidJson;
        },
    };
}

/// A number as JSON holds it, or null for one that is not a finite number.
pub fn numberOf(value: Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

pub const Reader = struct {
    /// Everything read is allocated here and never freed on its own.
    arena: Allocator,
    diag: *Diag,
    /// Where the reader is in the file (`shots[2].fov`), for messages.
    path: [120]u8 = undefined,
    path_len: usize = 0,

    /// Read `value` as a `T`, the top of a file.
    pub fn read(self: *Reader, comptime T: type, value: Value) Error!T {
        return self.readValue(T, value, null);
    }

    /// Refuse the value the reader is at: `where` in the file, then the reason.
    pub fn refuse(self: *Reader, comptime format: []const u8, args: anytype) Error {
        const where = self.path[0..self.path_len];
        self.diag.set("{s}{s}" ++ format, .{ where, if (where.len > 0) " " else "" } ++ args);
        return error.InvalidField;
    }

    /// Step into a key or a row; hand the result to `leave` afterwards.
    pub fn enter(self: *Reader, comptime format: []const u8, args: anytype) usize {
        const mark = self.path_len;
        // A path past the buffer is cut: the message still names the start of it.
        const written = std.fmt.bufPrint(self.path[mark..], format, args) catch return mark;
        self.path_len = mark + written.len;
        return mark;
    }

    pub fn leave(self: *Reader, mark: usize) void {
        self.path_len = mark;
    }

    fn enterKey(self: *Reader, name: []const u8) usize {
        return self.enter("{s}{s}", .{ if (self.path_len > 0) "." else "", name });
    }

    const Range = [2]f64;

    pub fn readValue(self: *Reader, comptime T: type, value: Value, range: ?Range) Error!T {
        if (T == []const u8) return self.readText(value);
        switch (@typeInfo(T)) {
            .bool => return if (value == .bool) value.bool else self.refuse("must be true or false", .{}),
            .float => return @floatCast(try self.readNumber(value, range)),
            .int => return self.readWhole(T, value, range),
            .@"enum" => return self.readChoice(T, value),
            .optional => |optional| return if (value == .null) null else try self.readValue(optional.child, value, range),
            .array => |array| return self.readLanes(T, array.child, array.len, value, range),
            .pointer => |pointer| {
                comptime std.debug.assert(pointer.size == .slice);
                return self.readList(pointer.child, value, range);
            },
            .@"struct", .@"union" => {
                if (comptime std.meta.hasFn(T, "readJson")) return T.readJson(self, value);
                return self.readObject(T, value);
            },
            else => comptime unreachable,
        }
    }

    fn readText(self: *Reader, value: Value) Error![]const u8 {
        if (value != .string) return self.refuse("must be text in quotes", .{});
        if (value.string.len > max_text) return self.refuse("is {d} bytes long; at most {d} are kept", .{ value.string.len, max_text });
        if (std.mem.findScalar(u8, value.string, 0) != null) return self.refuse("holds a zero byte", .{});
        return self.arena.dupe(u8, value.string);
    }

    fn readNumber(self: *Reader, value: Value, range: ?Range) Error!f64 {
        const number = numberOf(value) orelse {
            if (range) |limits| return self.refuse("must be a number from {d} to {d}", .{ limits[0], limits[1] });
            return self.refuse("must be a number", .{});
        };
        const limits: Range = range orelse .{ -1e9, 1e9 };
        if (number < limits[0] or number > limits[1]) return self.refuse("is {d}; it goes from {d} to {d}", .{ number, limits[0], limits[1] });
        return number;
    }

    fn readWhole(self: *Reader, comptime T: type, value: Value, range: ?Range) Error!T {
        const lowest: f64 = @floatFromInt(std.math.minInt(T));
        const highest: f64 = @floatFromInt(@min(std.math.maxInt(T), std.math.maxInt(i32)));
        const number = try self.readNumber(value, range orelse .{ lowest, highest });
        if (@floor(number) != number) return self.refuse("must be a whole number", .{});
        return @intFromFloat(number);
    }

    fn readChoice(self: *Reader, comptime T: type, value: Value) Error!T {
        if (value == .string) {
            if (std.meta.stringToEnum(T, value.string)) |choice| return choice;
        }
        var list: [200]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&list);
        for (@typeInfo(T).@"enum".field_names, 0..) |name, index| {
            writer.print("{s}{s}", .{ if (index > 0) ", " else "", name }) catch break;
        }
        return self.refuse("must be one of {s}", .{writer.buffered()});
    }

    fn readLanes(self: *Reader, comptime T: type, comptime Lane: type, comptime count: usize, value: Value, range: ?Range) Error!T {
        if (value != .array or value.array.items.len != count) return self.refuse("must be a list of {d} numbers", .{count});
        var lanes: T = undefined;
        for (value.array.items, 0..) |item, index| {
            const mark = self.enter("[{d}]", .{index});
            lanes[index] = try self.readValue(Lane, item, range);
            self.leave(mark);
        }
        return lanes;
    }

    fn readList(self: *Reader, comptime Row: type, value: Value, range: ?Range) Error![]const Row {
        if (value != .array) return self.refuse("must be a list", .{});
        const rows = try self.arena.alloc(Row, value.array.items.len);
        for (value.array.items, rows, 0..) |item, *row, index| {
            const mark = self.enter("[{d}]", .{index});
            row.* = try self.readValue(Row, item, range);
            self.leave(mark);
        }
        return rows;
    }

    fn readObject(self: *Reader, comptime T: type, value: Value) Error!T {
        @setEvalBranchQuota(20_000);
        if (value != .object) return self.refuse("must be an object with keys ({s}, ...)", .{@typeInfo(T).@"struct".field_names[0]});
        var out: T = .{};
        var entries = value.object.iterator();
        next_key: while (entries.next()) |entry| {
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                if (std.mem.eql(u8, name, entry.key_ptr.*)) {
                    const mark = self.enterKey(name);
                    @field(out, name) = try self.readValue(@FieldType(T, name), entry.value_ptr.*, comptime rangeOf(T, name));
                    if (comptime limitOf(T, "longest", name)) |limit| {
                        const length = @field(out, name).len;
                        if (length > limit) return self.refuse("is {d} bytes long; {d} is the most a screen shows at once", .{ length, limit });
                    }
                    if (comptime limitOf(T, "most", name)) |limit| {
                        const length = @field(out, name).len;
                        if (length > limit) return self.refuse("is a list of {d}; {d} is the most", .{ length, limit });
                    }
                    self.leave(mark);
                    continue :next_key;
                }
            }
            return self.unknownKey(T, entry.key_ptr.*);
        }
        if (@hasDecl(T, "required")) {
            for (T.required) |name| {
                if (!value.object.contains(name)) return self.refuse("needs \"{s}\"", .{name});
            }
        }
        return out;
    }

    fn unknownKey(self: *Reader, comptime T: type, key: []const u8) Error {
        const shown = key[0..@min(key.len, 40)];
        var nearest: Nearest = .init(key);
        for (@typeInfo(T).@"struct".field_names) |name| nearest.consider(name);
        if (nearest.best) |best| return self.refuse("has no \"{s}\" (did you mean \"{s}\"?)", .{ shown, best });
        var list: [240]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&list);
        for (@typeInfo(T).@"struct".field_names, 0..) |name, index| {
            writer.print("{s}{s}", .{ if (index > 0) ", " else "", name }) catch break;
        }
        return self.refuse("has no \"{s}\"; it takes {s}", .{ shown, writer.buffered() });
    }

    fn rangeOf(comptime T: type, comptime name: []const u8) ?Range {
        if (!@hasDecl(T, "ranges")) return null;
        if (!@hasField(@TypeOf(T.ranges), name)) return null;
        const limits = @field(T.ranges, name);
        return .{ limits[0], limits[1] };
    }

    fn limitOf(comptime T: type, comptime table: []const u8, comptime name: []const u8) ?usize {
        if (!@hasDecl(T, table)) return null;
        const limits = @field(T, table);
        return if (@hasField(@TypeOf(limits), name)) @field(limits, name) else null;
    }
};

/// One line a key of `T`: its name, what it takes and what it is for. The
/// format said by the code that reads it, for `zigame timeline <p> fields`.
pub fn describe(writer: *std.Io.Writer, comptime T: type, indent: []const u8) std.Io.Writer.Error!void {
    @setEvalBranchQuota(20_000);
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        try writer.print("{s}{s} ({s})", .{ indent, name, comptime kindOf(@FieldType(T, name)) });
        if (comptime Reader.rangeOf(T, name)) |limits| try writer.print(" {d} to {d}", .{ limits[0], limits[1] });
        if (comptime Reader.limitOf(T, "longest", name)) |limit| try writer.print(" up to {d} bytes", .{limit});
        if (comptime Reader.limitOf(T, "most", name)) |limit| try writer.print(" up to {d}", .{limit});
        if (comptime @hasDecl(T, "about") and @hasField(@TypeOf(T.about), name)) try writer.print(": {s}", .{@field(T.about, name)});
        try writer.writeByte('\n');
    }
}

fn kindOf(comptime T: type) []const u8 {
    if (T == []const u8) return "text";
    return switch (@typeInfo(T)) {
        .bool => "true or false",
        .float => "number",
        .int => "whole number",
        .optional => |optional| kindOf(optional.child),
        .array => |array| std.fmt.comptimePrint("{d} numbers", .{array.len}),
        .pointer => |pointer| if (pointer.child == []const u8) "list of names" else if (@typeInfo(pointer.child) == .array) "list of points" else "list",
        .@"enum" => |info| words: {
            var text: []const u8 = "";
            for (info.field_names, 0..) |name, index| text = text ++ (if (index > 0) " | " else "") ++ name;
            break :words text;
        },
        .@"struct", .@"union" => if (@hasDecl(T, "kind_words")) T.kind_words else "object",
        else => "value",
    };
}

test {
    _ = @import("story_json_tests.zig");
}
