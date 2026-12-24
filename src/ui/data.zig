//! **The rows a list shows** (docs/UI.md -> "Lists"): named tables of a game's
//! own things -- a bag, an auction house, a chat -- that a `List` draws through
//! its template.
//!
//! A table comes from Lua (`zigame.ui.set_items`), from a JSON file of the
//! project (`data_json.zig`) or from a component's rows (`data_source.zig`), and
//! is the same thing to the list whichever it was: rows of named values, in
//! order.
//!
//! **Every row knows when it last changed.** Setting a whole table again keeps
//! the rows that are the same as before, so a script may hand over all five
//! thousand every second and the list still lays out only the one whose price
//! moved. A row also has an identity: its `id` field when it has one, else its
//! place, so a selection stays on the sword when the bag is sorted.
//!
//! None of it is world state: a list is what the player sees, not what the game
//! is, so no digest, save or packet ever carries a table from here.
const std = @import("std");
const variables = @import("../components/variables.zig");

/// The most rows one table holds: far past what a person scrolls through, and
/// the refusal a script that adds rows for ever meets.
pub const max_rows: usize = 100_000;
/// The most named values a row holds; the rest are left out.
pub const max_fields: usize = 64;
/// Longest name of a value (`stats.damage`); a longer one is left out.
pub const max_name_len: usize = 63;
/// Longest text one value holds; the rest is cut at a character.
pub const max_text_len: usize = 4096;
/// Longest name of a table.
pub const max_set_name_len: usize = 63;
/// The field that says which thing a row is, wherever it moves to.
pub const id_field = "id";

/// One value of a row.
pub const Value = union(enum) {
    none,
    boolean: bool,
    number: f64,
    text: []const u8,

    pub fn eql(self: Value, other: Value) bool {
        return switch (self) {
            .none => other == .none,
            .boolean => |value| other == .boolean and other.boolean == value,
            .number => |value| other == .number and @as(u64, @bitCast(other.number)) == @as(u64, @bitCast(value)),
            .text => |value| other == .text and std.mem.eql(u8, other.text, value),
        };
    }

    /// The value as words: a whole number without a decimal point, as a
    /// `{variable}` is written; nothing at all for no value.
    pub fn write(self: Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .none => {},
            .boolean => |value| try writer.writeAll(if (value) "true" else "false"),
            .number => |value| try variables.formatNumber(writer, value),
            .text => |value| try writer.writeAll(value),
        }
    }

    /// A number that may have come from 32 bits.
    pub fn ofNumber(value: f64) Value {
        return .{ .number = tidy(value) };
    }

    /// The value as a number: a flag is 0 or 1, words are read as a number
    /// when they are one.
    pub fn asNumber(self: Value) ?f64 {
        return switch (self) {
            .none => null,
            .boolean => |value| if (value) 1 else 0,
            .number => |value| value,
            .text => |value| numberIn(value),
        };
    }

    /// Whether it says yes: not nothing, not false, not 0, not an empty word.
    pub fn truthy(self: Value) bool {
        return switch (self) {
            .none => false,
            .boolean => |value| value,
            .number => |value| value != 0,
            .text => |value| value.len != 0,
        };
    }

    /// Which of two comes first: numbers by size, words by letter whatever
    /// their case, and a row with no value after every row that has one.
    pub fn order(self: Value, other: Value) std.math.Order {
        const left = self.rank();
        const right = other.rank();
        if (left != right) return std.math.order(left, right);
        return switch (self) {
            .none => .eq,
            .boolean, .number => {
                const first = self.asNumber() orelse 0;
                const second = other.asNumber() orelse 0;
                return if (first < second) .lt else if (first > second) .gt else .eq;
            },
            .text => |value| std.ascii.orderIgnoreCase(value, other.text),
        };
    }

    fn rank(self: Value) u8 {
        return switch (self) {
            .number, .boolean => 0,
            .text => 1,
            .none => 2,
        };
    }
};

/// The number that words say, or null. `nan` and `infinity` are words, and what somebody or
/// something may be called; one too big to count is no number either.
pub fn numberIn(text: []const u8) ?f64 {
    const number = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(number)) number else null;
}

/// The number a person means by one that was kept in 32 bits: 0.7, and not the
/// 0.699999988079071 those bits are. Any other number is as it was.
pub fn tidy(number: f64) f64 {
    if (number == @trunc(number) or !(@abs(number) < 1e30)) return number;
    const narrow: f32 = @floatCast(number);
    if (narrow != number) return number;
    var scale: f64 = 10;
    while (scale <= 1e8) : (scale *= 10) {
        const near = @round(number * scale) / scale;
        if (@as(f32, @floatCast(near)) == narrow) return near;
    }
    return number;
}

/// One named value.
pub const Field = struct {
    name: []const u8,
    value: Value,
};

/// One row, everything it holds in one allocation of its own.
pub const Row = struct {
    storage: []align(@alignOf(Field)) u8 = &.{},
    field_count: u16 = 0,
    /// Of every name and value: the same hash is the same row.
    hash: u64 = 0,
    /// Which row this is, for as long as it is in the table.
    identity: u32 = 0,
    /// Moves when the row changes, so what was laid out for (identity, revision)
    /// is never another row or another version of this one.
    revision: u32 = 0,

    pub fn fields(self: *const Row) []const Field {
        const all: [*]const Field = @ptrCast(self.storage.ptr);
        return if (self.field_count == 0) &.{} else all[0..self.field_count];
    }

    /// The value called `name`, or `.none`.
    pub fn get(self: *const Row, name: []const u8) Value {
        for (self.fields()) |*field| {
            if (std.mem.eql(u8, field.name, name)) return field.value;
        }
        return .none;
    }

    /// Whether the row's `id` reads `key`.
    pub fn isKeyed(self: *const Row, key: []const u8) bool {
        var buffer: [max_name_len + 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const value = self.get(id_field);
        switch (value) {
            .none => return false,
            .text => |text| return std.mem.eql(u8, text, key),
            else => value.write(&writer) catch return false,
        }
        return std.mem.eql(u8, writer.buffered(), key);
    }
};

/// One table.
pub const Set = struct {
    allocator: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,
    /// Moves on every change of any row, and when rows come, go or move.
    revision: u32 = 1,
    next_identity: u32 = 1,
    /// What its rows were last read from (a file, a component), as a number of
    /// the host's; 0 for rows a script gave.
    origin: u64 = 0,

    pub const Error = error{ OutOfMemory, TooManyRows, NoSuchRow };

    pub fn init(allocator: std.mem.Allocator) Set {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Set) void {
        for (self.rows.items) |*row| self.allocator.free(row.storage);
        self.rows.deinit(self.allocator);
        self.* = undefined;
    }

    /// The same rows once more, each still who it is. The caller's to `deinit`.
    pub fn copy(self: *const Set) error{OutOfMemory}!Set {
        var made = self.*;
        made.rows = .empty;
        errdefer made.deinit();
        try made.rows.ensureTotalCapacityPrecise(self.allocator, self.rows.items.len);
        for (self.rows.items) |*row| made.rows.appendAssumeCapacity(try made.make(row.fields(), row.hash, row.identity, row.revision));
        return made;
    }

    pub fn count(self: *const Set) usize {
        return self.rows.items.len;
    }

    fn touch(self: *Set) u32 {
        self.revision +%= 1;
        return self.revision;
    }

    /// Take every row away.
    pub fn clear(self: *Set) void {
        if (self.rows.items.len == 0) return;
        for (self.rows.items) |*row| self.allocator.free(row.storage);
        self.rows.clearRetainingCapacity();
        _ = self.touch();
    }

    /// **The whole table, given again.** A row equal to the one it replaces
    /// keeps its identity and its revision: a row with an `id` is matched to the
    /// old row of the same `id`, any other to the one that was in its place.
    pub fn replace(self: *Set, given: []const []const Field) Error!void {
        if (given.len > max_rows) return error.TooManyRows;
        const stamp = self.revision +% 1;
        var next: std.ArrayList(Row) = .empty;
        errdefer {
            // Only the rows made here: the others are still the old table's.
            for (next.items) |*row| if (row.revision == stamp) self.allocator.free(row.storage);
            next.deinit(self.allocator);
        }
        try next.ensureTotalCapacity(self.allocator, given.len);
        var old_by_key: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer old_by_key.deinit(self.allocator);
        const matches = try self.allocator.alloc(Match, self.rows.items.len);
        defer self.allocator.free(matches);
        for (self.rows.items, matches, 0..) |*row, *match, index| {
            match.* = .{ .key = keyHash(row.fields()) };
            const key = match.key orelse continue;
            try old_by_key.put(self.allocator, key, @intCast(index));
        }

        var changed = given.len != self.rows.items.len;
        for (given, 0..) |fields, index| {
            const kept = fields[0..@min(fields.len, max_fields)];
            const hash = hashOf(kept);
            const key = keyHash(kept);
            // The row in its place first: two rows of one `id` then stay two.
            const in_place = index < matches.len and std.meta.eql(matches[index].key, key) and !matches[index].used;
            const previous: ?usize = if (in_place) index else if (key) |own| (if (old_by_key.get(own)) |found| found else null) else null;
            const at = if (previous) |found| (if (matches[found].used) null else found) else null;
            const old: ?Row = if (at) |found| self.rows.items[found] else null;
            if (at) |found| {
                matches[found].used = true;
                if (found != index) changed = true;
                if (old.?.hash == hash) {
                    matches[found].kept = true;
                    next.appendAssumeCapacity(old.?);
                    continue;
                }
            }
            changed = true;
            const identity = if (old) |row| row.identity else self.next_identity;
            if (old == null) self.next_identity +%= 1;
            next.appendAssumeCapacity(try self.make(kept, hash, identity, stamp));
        }
        if (!changed) {
            next.deinit(self.allocator);
            return;
        }
        for (self.rows.items, matches) |*row, match| if (!match.kept) self.allocator.free(row.storage);
        self.rows.deinit(self.allocator);
        self.rows = next;
        self.revision = stamp;
    }

    /// What `replace` knows of one old row.
    const Match = struct {
        key: ?u64,
        /// A new row is this one, changed or not.
        used: bool = false,
        /// …and it is the same: its memory went over.
        kept: bool = false,
    };

    /// Put a row in at `index` (the end when it is past it).
    pub fn insert(self: *Set, index: usize, fields: []const Field) Error!void {
        if (self.rows.items.len >= max_rows) return error.TooManyRows;
        try self.rows.ensureUnusedCapacity(self.allocator, 1);
        const kept = fields[0..@min(fields.len, max_fields)];
        const row = try self.make(kept, hashOf(kept), self.next_identity, self.revision +% 1);
        self.next_identity +%= 1;
        self.rows.insertAssumeCapacity(@min(index, self.rows.items.len), row);
        _ = self.touch();
    }

    /// The row at `index`, all of it given again.
    pub fn set(self: *Set, index: usize, fields: []const Field) Error!void {
        if (index >= self.rows.items.len) return error.NoSuchRow;
        const kept = fields[0..@min(fields.len, max_fields)];
        const old = &self.rows.items[index];
        const hash = hashOf(kept);
        if (old.hash == hash) return;
        const row = try self.make(kept, hash, old.identity, self.revision +% 1);
        self.allocator.free(old.storage);
        old.* = row;
        _ = self.touch();
    }

    /// Some of a row's values: the named ones change, `.none` takes one away,
    /// and every other value stays.
    pub fn update(self: *Set, index: usize, changes: []const Field) Error!void {
        if (index >= self.rows.items.len) return error.NoSuchRow;
        var merged: [max_fields]Field = undefined;
        var length: usize = 0;
        for (self.rows.items[index].fields()) |field| {
            const replaced = for (changes) |change| {
                if (std.mem.eql(u8, change.name, field.name)) break true;
            } else false;
            if (replaced) continue;
            merged[length] = field;
            length += 1;
        }
        for (changes) |change| {
            if (change.value == .none or length == merged.len) continue;
            merged[length] = change;
            length += 1;
        }
        return self.set(index, merged[0..length]);
    }

    pub fn remove(self: *Set, index: usize) Error!void {
        if (index >= self.rows.items.len) return error.NoSuchRow;
        const row = self.rows.orderedRemove(index);
        self.allocator.free(row.storage);
        _ = self.touch();
    }

    /// The row at `from` stands at `to` afterwards, and is still the same row.
    pub fn move(self: *Set, from: usize, to: usize) Error!void {
        const last = self.rows.items.len;
        if (from >= last) return error.NoSuchRow;
        const place = @min(to, last - 1);
        if (place == from) return;
        const row = self.rows.orderedRemove(from);
        self.rows.insertAssumeCapacity(place, row);
        _ = self.touch();
    }

    /// The row whose `id` reads `key`, or null.
    pub fn find(self: *const Set, key: []const u8) ?usize {
        for (self.rows.items, 0..) |*row, index| if (row.isKeyed(key)) return index;
        return null;
    }

    /// Where the row of this identity is now, or null when it is gone.
    pub fn indexOf(self: *const Set, identity: u32) ?usize {
        for (self.rows.items, 0..) |*row, index| if (row.identity == identity) return index;
        return null;
    }

    /// A row of its own memory: the fields, then every name and word they
    /// point at. Names too long, and words past `max_text_len`, are cut.
    fn make(self: *Set, fields: []const Field, hash: u64, identity: u32, revision: u32) error{OutOfMemory}!Row {
        var bytes: usize = fields.len * @sizeOf(Field);
        for (fields) |field| {
            bytes += field.name.len;
            if (field.value == .text) bytes += field.value.text.len;
        }
        const storage = try self.allocator.alignedAlloc(u8, .of(Field), bytes);
        const placed: [*]Field = @ptrCast(storage.ptr);
        var at = fields.len * @sizeOf(Field);
        for (fields, 0..) |field, index| {
            const name = storage[at..][0..field.name.len];
            @memcpy(name, field.name);
            at += name.len;
            placed[index] = .{ .name = name, .value = field.value };
            if (field.value != .text) continue;
            const text = storage[at..][0..field.value.text.len];
            @memcpy(text, field.value.text);
            at += text.len;
            placed[index].value = .{ .text = text };
        }
        return .{ .storage = storage, .field_count = @intCast(fields.len), .hash = hash, .identity = identity, .revision = revision };
    }
};

/// Whatever order the values came in: a Lua table has none of its own.
fn hashOf(fields: []const Field) u64 {
    var sum: u64 = fields.len;
    for (fields) |field| {
        var hasher = std.hash.Wyhash.init(0);
        hashText(&hasher, field.name);
        hasher.update(&.{@backingInt(std.meta.activeTag(field.value))});
        switch (field.value) {
            .none => {},
            .boolean => |value| hasher.update(&.{@intFromBool(value)}),
            .number => |value| hasher.update(std.mem.asBytes(&value)),
            .text => |value| hashText(&hasher, value),
        }
        sum +%= hasher.final();
    }
    return sum;
}

/// Length first, so `ab`+`c` and `a`+`bc` are two rows.
fn hashText(hasher: *std.hash.Wyhash, text: []const u8) void {
    const length: u64 = text.len;
    hasher.update(std.mem.asBytes(&length));
    hasher.update(text);
}

/// What a row's `id` hashes to, or null when it has none.
fn keyHash(fields: []const Field) ?u64 {
    for (fields) |*field| {
        if (!std.mem.eql(u8, field.name, id_field)) continue;
        if (field.value == .none) return null;
        return hashOf(field[0..1]);
    }
    return null;
}

/// Every table a session has, by name.
pub const Store = struct {
    allocator: std.mem.Allocator,
    sets: std.StringArrayHashMapUnmanaged(*Set) = .empty,

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Store) void {
        self.clear();
        self.sets.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget every table (Stop, a scene load).
    pub fn clear(self: *Store) void {
        for (self.sets.keys(), self.sets.values()) |name, set| self.free(name, set);
        self.sets.clearRetainingCapacity();
    }

    fn free(self: *Store, name: []const u8, set: *Set) void {
        set.deinit();
        self.allocator.destroy(set);
        self.allocator.free(name);
    }

    pub fn find(self: *const Store, name: []const u8) ?*Set {
        return self.sets.get(name);
    }

    /// The table called `name`, made empty when there is none. Its address
    /// stays put until it is dropped.
    pub fn open(self: *Store, name: []const u8) error{ OutOfMemory, BadName }!*Set {
        if (self.sets.get(name)) |set| return set;
        if (name.len == 0 or name.len > max_set_name_len) return error.BadName;
        try self.sets.ensureUnusedCapacity(self.allocator, 1);
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        const set = try self.allocator.create(Set);
        set.* = Set.init(self.allocator);
        self.sets.putAssumeCapacity(owned, set);
        return set;
    }

    /// Every table once more, for `putBack`. The caller's to `deinit`.
    pub fn copy(self: *const Store) error{OutOfMemory}!Store {
        var made = Store.init(self.allocator);
        errdefer made.deinit();
        for (self.sets.keys(), self.sets.values()) |name, set| {
            const again = made.open(name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadName => unreachable, // It is the name of a table there is.
            };
            // (An empty table has nothing to free.)
            again.* = try set.copy();
        }
        return made;
    }

    /// **The tables are those of `before` again**, a chunk of the agent's Lua that failed
    /// has changed none (`ops/lua_take_back.zig`). `before` has the ones there were just now.
    pub fn putBack(self: *Store, before: *Store) void {
        std.mem.swap(Store, self, before);
        for (self.sets.keys(), self.sets.values()) |name, set| {
            // Never a number again that another state of the table had: what was laid out
            // for that one would be taken for this.
            const gone = before.sets.get(name);
            set.revision = if (gone) |other| @max(set.revision, other.revision) +% 1 else set.revision +% 1;
            if (gone) |other| set.next_identity = @max(set.next_identity, other.next_identity);
        }
    }

    /// Forget one table. False when there was none.
    pub fn drop(self: *Store, name: []const u8) bool {
        const removed = self.sets.fetchOrderedRemove(name) orelse return false;
        self.free(removed.key, removed.value);
        return true;
    }
};

/// **Collects a row's fields** from whatever it is read out of: names and words
/// are borrowed or put in the arena, too many or too long are left out.
pub const RowBuilder = struct {
    arena: std.mem.Allocator,
    fields: std.ArrayList(Field) = .empty,

    pub fn add(self: *RowBuilder, name: []const u8, value: Value) error{OutOfMemory}!void {
        if (name.len == 0 or name.len > max_name_len or self.fields.items.len >= max_fields) return;
        var kept = value;
        if (value == .text) kept = .{ .text = cutText(value.text, max_text_len) };
        if (value == .number and !std.math.isFinite(value.number)) kept = .{ .number = 0 };
        for (self.fields.items) |*field| {
            if (!std.mem.eql(u8, field.name, name)) continue;
            field.value = kept;
            return;
        }
        try self.fields.append(self.arena, .{ .name = name, .value = kept });
    }

    /// `prefix.name` in the arena, or null when it is too long to be a name.
    pub fn joined(self: *RowBuilder, prefix: []const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
        if (prefix.len == 0) return name;
        if (prefix.len + 1 + name.len > max_name_len) return null;
        return try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ prefix, name });
    }
};

/// `text` cut to at most `limit` bytes, never inside a character. One that a full writer
/// has cut already loses what is left of its last. Bytes that are none stay.
pub const cutText = @import("../util/letters.zig").whole;

test {
    _ = @import("data_tests.zig");
}
