//! **A JSON file as a list's rows** (docs/UI.md -> "Lists"): `data/shop.json`
//! written by hand, by a spreadsheet or by an agent, read into the rows a
//! `List` shows.
//!
//! What a person would write is what it takes:
//!
//! | the file | the rows |
//! | --- | --- |
//! | `[{…}, {…}]` | one per object, its keys the values' names |
//! | `["a", "b"]` | one per value, called `value` |
//! | `{"sword": {…}, "bow": {…}}` | one per key, which becomes the row's `id` |
//! | `{"version": 1, "items": […]}` | the file's one list |
//!
//! `data/gear.json#weapons` is the member `weapons` of a file that holds
//! several. A value inside a value is `stats.damage`, and the second of a list
//! inside a row is `tags.2`.
//!
//! A file is a stranger's: it can be too long, too deep or no rows at all, and
//! each has its own word (`Error`) and never a crash (the fuzz target
//! `ui_data`).
const std = @import("std");
const data = @import("data.zig");

/// The largest file read; a hundred thousand rows of a few values each.
pub const max_file_bytes: usize = 32 << 20;
/// How deep a value inside a row's value is followed; past it, left out.
pub const max_depth: usize = 4;

pub const Error = error{
    OutOfMemory,
    /// Not JSON.
    NotJson,
    /// JSON, and no list or table of rows in it.
    NoRows,
    /// `#member` names nothing in the file.
    NoMember,
    /// More rows than a table holds (`data.max_rows`).
    TooManyRows,
};

/// The file and the member of it an address names: `data/gear.json#weapons`.
pub const Address = struct {
    path: []const u8,
    member: []const u8 = "",

    pub fn of(source: []const u8) Address {
        const hash = std.mem.indexOfScalar(u8, source, '#') orelse return .{ .path = source };
        return .{ .path = source[0..hash], .member = source[hash + 1 ..] };
    }
};

/// Whether a `List.items` names a file (`data/shop.json`) rather than a table a
/// script fills or a component's rows.
pub fn isFile(source: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(Address.of(source).path, ".json");
}

/// The rows of `bytes`, in the file's order. Everything is in `arena`.
pub fn read(arena: std.mem.Allocator, bytes: []const u8, member: []const u8) Error![]const []const data.Field {
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotJson,
    };
    var names = std.mem.tokenizeScalar(u8, member, '.');
    while (names.next()) |name| {
        if (value != .object) return error.NoMember;
        value = value.object.get(name) orelse return error.NoMember;
    }
    return switch (value) {
        .array => |list| try fromArray(arena, list.items),
        .object => |object| if (onlyArray(&object)) |list|
            try fromArray(arena, list)
        else
            try fromObject(arena, &object),
        else => error.NoRows,
    };
}

/// The one list in a file that also says other things (a version, a comment).
fn onlyArray(object: *const std.json.ObjectMap) ?[]const std.json.Value {
    var found: ?[]const std.json.Value = null;
    for (object.values()) |value| switch (value) {
        .array => |list| {
            if (found != null) return null;
            found = list.items;
        },
        .object => return null,
        else => {},
    };
    return found;
}

fn fromArray(arena: std.mem.Allocator, items: []const std.json.Value) Error![]const []const data.Field {
    if (items.len > data.max_rows) return error.TooManyRows;
    const rows = try arena.alloc([]const data.Field, items.len);
    for (items, rows) |item, *row| {
        var builder = data.RowBuilder{ .arena = arena };
        switch (item) {
            .object, .array => try flatten(&builder, "", item, 0),
            else => try builder.add("value", scalar(item)),
        }
        row.* = builder.fields.items;
    }
    return rows;
}

/// `{"sword": {…}}`: the key is the row's `id`, unless the row says its own.
fn fromObject(arena: std.mem.Allocator, object: *const std.json.ObjectMap) Error![]const []const data.Field {
    if (object.count() > data.max_rows) return error.TooManyRows;
    var rows: std.ArrayList([]const data.Field) = .empty;
    try rows.ensureTotalCapacity(arena, object.count());
    for (object.keys(), object.values()) |key, value| {
        if (value != .object) continue;
        var builder = data.RowBuilder{ .arena = arena };
        try builder.add(data.id_field, .{ .text = key });
        try flatten(&builder, "", value, 0);
        rows.appendAssumeCapacity(builder.fields.items);
    }
    if (rows.items.len == 0 and object.count() != 0) return error.NoRows;
    return rows.items;
}

fn flatten(builder: *data.RowBuilder, name: []const u8, value: std.json.Value, depth: usize) Error!void {
    switch (value) {
        .object => |object| {
            if (depth >= max_depth) return;
            for (object.keys(), object.values()) |key, inner| {
                const joined = try builder.joined(name, key) orelse continue;
                try flatten(builder, joined, inner, depth + 1);
            }
        },
        .array => |list| {
            if (depth >= max_depth) return;
            for (list.items[0..@min(list.items.len, data.max_fields)], 1..) |inner, number| {
                const key = try std.fmt.allocPrint(builder.arena, "{d}", .{number});
                const joined = try builder.joined(name, key) orelse continue;
                try flatten(builder, joined, inner, depth + 1);
            }
        },
        else => try builder.add(name, scalar(value)),
    }
}

fn scalar(value: std.json.Value) data.Value {
    return switch (value) {
        .bool => |flag| .{ .boolean = flag },
        .integer => |number| .{ .number = @floatFromInt(number) },
        .float => |number| .{ .number = number },
        .number_string => |digits| .{ .number = std.fmt.parseFloat(f64, digits) catch 0 },
        .string => |text| .{ .text = text },
        .null, .array, .object => .none,
    };
}

test {
    _ = @import("data_json_tests.zig");
}
