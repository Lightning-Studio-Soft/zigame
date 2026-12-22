//! **The strings table** — one file a game is translated by (docs/UI.md).
//!
//! `strings.json` at the project's root is a flat object of key → line:
//!
//! ```json
//! { "play": "Play", "quit": "Quit", "paused": "Paused" }
//! ```
//!
//! A `Text`, a `Label` or a `Button` whose line starts with `@` names a key:
//! `"@play"` draws `Play`. Everything else is drawn as written, so a project
//! with no `strings.json` behaves exactly as it did before the table existed —
//! it is optional, and the editor stays English either way.
//!
//! **A key the table does not answer is a `zigame check` error**, not a blank:
//! a menu that quietly shows nothing is how a missing translation survives a
//! playtest (the same rule `{variable}` follows — docs/HUD.md).
//!
//! The file is written back sorted by key with two-space indentation, so a
//! table edited by the CLI, by the agent and by hand is the same bytes.
const std = @import("std");
const formats = @import("../project/formats.zig");
const newer_file = @import("../project/newer_file.zig");

/// The file, relative to the project root.
pub const file_name = "strings.json";

/// The byte that makes a line a key.
pub const marker: u8 = '@';

/// Longest key: enough for `menu.settings.audio.master`.
pub const max_key_len: usize = 63;

/// Whether a line names a key rather than being one (`@play`).
pub fn isKey(line: []const u8) bool {
    return line.len > 1 and line[0] == marker;
}

/// The key a line names (`@play` → `play`), or null when it names none.
pub fn keyOf(line: []const u8) ?[]const u8 {
    if (!isKey(line)) return null;
    const key = line[1..];
    if (key.len > max_key_len) return null;
    return key;
}

/// One row of the table.
pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

/// The table itself. Owns its bytes; `lookup` is a linear scan over a table
/// that is a menu's worth of lines, which is cheaper than a hash for the sizes
/// that exist and keeps the order deterministic.
pub const Table = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Table) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn rows(self: *const Table) []const Entry {
        return self.entries.items;
    }

    /// The line a key names, or null.
    pub fn lookup(self: *const Table, key: []const u8) ?[]const u8 {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }

    /// **What a widget draws**: the table's line when the text names a key the
    /// table answers, the text itself otherwise (including a key it does not
    /// answer, which is what makes the miss visible on screen as well as in
    /// `check`).
    pub fn resolve(self: *const Table, line: []const u8) []const u8 {
        const key = keyOf(line) orelse return line;
        return self.lookup(key) orelse line;
    }

    /// Add or replace one row, keeping the table sorted by key.
    pub fn set(self: *Table, key: []const u8, value: []const u8) !void {
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            const copy = try self.allocator.dupe(u8, value);
            self.allocator.free(entry.value);
            entry.value = copy;
            return;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        try self.entries.append(self.allocator, .{ .key = owned_key, .value = owned_value });
        std.mem.sort(Entry, self.entries.items, {}, lessThan);
    }

    /// Throw one away. False when there was none.
    pub fn remove(self: *Table, key: []const u8) bool {
        for (self.entries.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
            _ = self.entries.orderedRemove(index);
            return true;
        }
        return false;
    }
};

fn lessThan(_: void, left: Entry, right: Entry) bool {
    return std.mem.lessThan(u8, left.key, right.key);
}

pub const ParseError = error{ NotJson, NewerFile, OutOfMemory };

/// What is wrong with the `bytes` of a file `fromJson` refused, in words.
pub fn whyNot(refused: ParseError, allocator: std.mem.Allocator, bytes: []const u8, buffer: *[newer_file.max_words]u8) []const u8 {
    return switch (refused) {
        error.NotJson => "a flat JSON object of key → line is expected",
        error.NewerFile => newer_file.inText(allocator, .strings, bytes, buffer) orelse "a newer zigame wrote it",
        error.OutOfMemory => "out of memory",
    };
}

/// An empty table (a project with no `strings.json`).
pub fn empty(allocator: std.mem.Allocator) Table {
    return .{ .allocator = allocator };
}

/// Read `strings.json`'s bytes. A value that is not a string is skipped rather
/// than failing the load: one bad row must not cost a game its whole table.
pub fn fromJson(allocator: std.mem.Allocator, bytes: []const u8) ParseError!Table {
    var table = empty(allocator);
    errdefer table.deinit();
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    defer parsed.deinit();
    const document = formats.today(parsed.arena.allocator(), .strings, parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NewerFile => return error.NewerFile,
        error.NoNumber => parsed.value,
    };
    const object = switch (document) {
        .object => |map| map,
        else => return error.NotJson,
    };
    var iter = object.iterator();
    while (iter.next()) |row| {
        const value = switch (row.value_ptr.*) {
            .string => |text| text,
            else => continue,
        };
        if (row.key_ptr.*.len > max_key_len) continue;
        table.set(row.key_ptr.*, value) catch return error.OutOfMemory;
    }
    return table;
}

/// The table as the file holds it: sorted by key, two-space indented, one
/// trailing newline — so two writes of the same table are the same bytes.
pub fn writeJson(table: *const Table, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const number = formats.said(.strings);
    if (table.rows().len == 0 and number == null) {
        try writer.writeAll("{}\n");
        return;
    }
    try writer.writeAll("{\n");
    if (number) |now| try writer.print("  \"{s}\": {d}{s}", .{ formats.formatOf(.strings).member, now, if (table.rows().len == 0) "\n" else ",\n" });
    for (table.rows(), 0..) |entry, index| {
        try writer.print("  {f}: {f}", .{ std.json.fmt(entry.key, .{}), std.json.fmt(entry.value, .{}) });
        try writer.writeAll(if (index + 1 == table.rows().len) "\n" else ",\n");
    }
    try writer.writeAll("}\n");
}

test {
    _ = @import("strings_tests.zig");
}
