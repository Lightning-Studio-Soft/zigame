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
//!
//! A game that speaks more languages has a file beside it for each other one
//! (`languages.zig`): the lines of the one in force stand over these (`Table.over`).
const std = @import("std");
const formats = @import("../project/formats.zig");
const newer_file = @import("../project/newer_file.zig");
const languages = @import("languages.zig");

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

/// What a line says before its values are in it: the table's line when it is a
/// key the table answers, else the line itself.
pub fn spoken(table: ?*const Table, line: []const u8) []const u8 {
    return if (table) |known| known.resolve(line) else line;
}

/// One row of the table.
pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

/// The table itself: sorted by key, so a line is found by halves and a file
/// written back is the same bytes. Owns what it holds.
pub const Table = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Another number for every other content a table ever had, whichever table
    /// it was: what a screen laid out with it is remembered by.
    stamp: u64 = 0,
    /// The same lines in the language the player reads; what it does not say is said
    /// here. Somebody else's, and so is `long`.
    over: ?*const Table = null,
    /// Every line longer than it is, to see what a screen has room for.
    long: ?*languages.Long = null,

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
        if (self.over) |over| if (over.find(key)) |line| if (line.len != 0) return line;
        return self.find(key);
    }

    /// The line of this very file.
    pub fn find(self: *const Table, key: []const u8) ?[]const u8 {
        const index = std.sort.binarySearch(Entry, self.entries.items, key, orderOf) orelse return null;
        return self.entries.items[index].value;
    }

    /// Say the lines of `over` first, and `long` ones: null is as they are written here.
    pub fn speak(self: *Table, over: ?*const Table, long: ?*languages.Long) void {
        self.over = over;
        self.long = long;
        self.stamp = nextStamp();
    }

    /// The game's own lines alone, to look at and not to free: what `check` reads.
    pub fn own(self: *const Table) Table {
        var out = self.*;
        out.over = null;
        out.long = null;
        return out;
    }

    fn orderOf(key: []const u8, entry: Entry) std.math.Order {
        return std.mem.order(u8, key, entry.key);
    }

    /// **What a widget draws**: the table's line when the text names a key the
    /// table answers, the text itself otherwise (including a key it does not
    /// answer, which is what makes the miss visible on screen as well as in
    /// `check`).
    pub fn resolve(self: *const Table, line: []const u8) []const u8 {
        const said = self.written(line);
        return if (self.long) |long| long.of(said) else said;
    }

    /// The same as it stands in the file, however long lines are made to be.
    pub fn written(self: *const Table, line: []const u8) []const u8 {
        return if (keyOf(line)) |key| self.lookup(key) orelse line else line;
    }

    /// Add or replace one row, keeping the table sorted by key.
    pub fn set(self: *Table, key: []const u8, value: []const u8) !void {
        self.stamp = nextStamp();
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            const copy = try self.allocator.dupe(u8, value);
            self.allocator.free(entry.value);
            entry.value = copy;
            return;
        }
        try self.append(key, value);
        std.mem.sort(Entry, self.entries.items, {}, lessThan);
    }

    fn append(self: *Table, key: []const u8, value: []const u8) !void {
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        try self.entries.append(self.allocator, .{ .key = owned_key, .value = owned_value });
    }

    /// Throw one away. False when there was none.
    pub fn remove(self: *Table, key: []const u8) bool {
        for (self.entries.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
            _ = self.entries.orderedRemove(index);
            self.stamp = nextStamp();
            return true;
        }
        return false;
    }
};

fn lessThan(_: void, left: Entry, right: Entry) bool {
    return std.mem.lessThan(u8, left.key, right.key);
}

/// `usize`, not `u64`: wasm32 has no 64-bit atomics, and the browser build compiles this file.
/// A number is taken when a file of words is read or a line of it is changed, so 32 bits are
/// years of both.
var stamps: std.atomic.Value(usize) = .init(0);

fn nextStamp() u64 {
    return stamps.fetchAdd(1, .monotonic) + 1;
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
        table.append(row.key_ptr.*, value) catch return error.OutOfMemory;
    }
    // Sorted once: a key is in an object only once.
    std.mem.sort(Entry, table.entries.items, {}, lessThan);
    table.stamp = nextStamp();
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
