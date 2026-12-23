//! **The deterministic mutator** behind the fuzz harness's corpus mode
//! (docs/TESTING.md -> "Fuzzing"). Given a seed file it makes a variant: a few
//! stacked byte-level edits (bit flips, the integers that break length fields,
//! inserted and deleted runs, a splice with another seed, a truncation) or, for
//! a JSON format, an edit of the parsed DOCUMENT — a value swapped for a number
//! no field can hold, a key renamed, an element duplicated — re-serialised, so
//! the variant is still valid JSON and reaches the loader's semantic checks
//! instead of dying in the tokenizer.
//!
//! Everything comes from one `std.Random` the caller seeds, so the same seed
//! and iteration produce the same bytes on every machine: a failure in CI is a
//! (target, seed, iteration) triple anyone can re-run.
const std = @import("std");
const json_depth = @import("../util/json_depth.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Numbers that break fields: the edges of every integer width a parser might
/// cast to, the float extremes, negative zero, and a few that std.json itself
/// cannot hold (they come back as a `number_string`).
pub const interesting_numbers = [_][]const u8{
    "0",                    "-0",                   "1",                              "-1",
    "2",                    "7",                    "127",                            "128",
    "255",                  "256",                  "-129",                           "32767",
    "32768",                "65535",                "65536",                          "-32769",
    "2147483647",           "2147483648",           "-2147483648",                    "-2147483649",
    "4294967295",           "4294967296",           "4294967294",                     "1099511627776",
    "9223372036854775807",  "-9223372036854775808", "9223372036854775808",            "18446744073709551615",
    "18446744073709551616", "1e308",                "-1e308",                         "1e309",
    "1e-320",               "0.5",                  "-0.5",                           "1.5",
    "3.4028236e38",         "-3.4028236e38",        "1e39",                           "16777217",
    "100000",               "1048576",              "123456789012345678901234567890",
};

/// The 32-bit values that break a binary length or count field.
const interesting_u32 = [_]u32{
    0,          1,          2,          0x7f,       0x80,       0xff,
    0x100,      0x7fff,     0x8000,     0xffff,     0x10000,    0x7fffffff,
    0x80000000, 0xfffffffe, 0xffffffff, 0x01000000, 0x00ffffff, 4096,
};

/// Single bytes worth writing on purpose: the JSON structure characters, the
/// digits that start numbers, the edges of a byte.
const interesting_bytes = [_]u8{
    0x00, 0x01, 0x7f, 0x80, 0xff, '"', '{', '}', '[',  ']',  ',', ':',
    '-',  '0',  '9',  '\n', '\\', 'e', '.', ' ', 0xc3, 0xe2,
};

/// Tokens every JSON format gets on top of its own dictionary.
const json_tokens = [_][]const u8{
    "null", "true",  "false", "[]",       "{}",     "\"\"", "\"\\u0000\"", "\"\\ud800\"",
    "-1",   "1e309", ",",     ":",        "[[[[",   "]]]]", "{\"\":",      "\"id\":",
    "0",    "{",     "}",     "\"name\"", "\"\\\"", "  ",
};

/// How a target's bytes are shaped, which decides what the mutator can do
/// beyond plain bytes.
pub const Format = enum {
    /// Opaque bytes (PNG, GLB, HDR, tar): byte-level edits only, plus the
    /// target's own repair and structure hooks.
    binary,
    /// Line-oriented text (a tilemap): byte edits and the dictionary.
    text,
    /// One JSON document: half the time an edit of the parsed document.
    json,
    /// JSON Lines (`.replay`): a structural edit of ONE line, or byte edits.
    json_lines,
};

/// Makes variants of seed inputs, deterministically.
pub const Mutator = struct {
    random: std.Random,
    /// Every seed of the target, for splicing one into another.
    seeds: []const []const u8,
    /// The target's own tokens (component names, field names, keys), inserted
    /// and used as renamed keys.
    dictionary: []const []const u8 = &.{},

    /// A variant of `input`, at most `max_len` bytes, owned by `allocator`.
    pub fn mutate(self: *Mutator, allocator: Allocator, input: []const u8, format: Format, max_len: usize) error{OutOfMemory}![]u8 {
        switch (format) {
            .json => if (self.random.boolean()) {
                if (try self.mutateJson(allocator, input)) |document| {
                    if (document.len <= max_len) return document;
                    allocator.free(document);
                }
            },
            .json_lines => if (self.random.boolean()) {
                if (try self.mutateJsonLine(allocator, input)) |document| {
                    if (document.len <= max_len) return document;
                    allocator.free(document);
                }
            },
            .binary, .text => {},
        }
        return self.mutateBytes(allocator, input, format, max_len);
    }

    /// One to eight stacked byte-level edits.
    pub fn mutateBytes(self: *Mutator, allocator: Allocator, input: []const u8, format: Format, max_len: usize) error{OutOfMemory}![]u8 {
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(allocator);
        try bytes.appendSlice(allocator, input);
        const edits = @as(usize, 1) << self.random.uintLessThan(u3, 4);
        for (0..edits) |_| try self.editBytes(allocator, &bytes, format);
        if (bytes.items.len > max_len) bytes.shrinkRetainingCapacity(max_len);
        return bytes.toOwnedSlice(allocator);
    }

    const Edit = enum {
        flip_bit,
        random_byte,
        interesting_byte,
        interesting_u16,
        interesting_u32,
        insert_random,
        delete_range,
        duplicate_range,
        truncate,
        splice,
        insert_token,
        replace_number,
        nest,
    };

    fn editBytes(self: *Mutator, allocator: Allocator, bytes: *std.ArrayList(u8), format: Format) error{OutOfMemory}!void {
        const random = self.random;
        const edit = random.enumValueWithIndex(Edit, u32);
        const len = bytes.items.len;
        switch (edit) {
            .flip_bit => if (len > 0) {
                const at = random.uintLessThan(usize, len);
                bytes.items[at] ^= @as(u8, 1) << random.int(u3);
            },
            .random_byte => if (len > 0) {
                bytes.items[random.uintLessThan(usize, len)] = random.int(u8);
            },
            .interesting_byte => if (len > 0) {
                bytes.items[random.uintLessThan(usize, len)] = interesting_bytes[random.uintLessThan(usize, interesting_bytes.len)];
            },
            .interesting_u16 => if (len >= 2) {
                const value: u16 = @truncate(interesting_u32[random.uintLessThan(usize, interesting_u32.len)]);
                const at = random.uintLessThan(usize, len - 1);
                std.mem.writeInt(u16, bytes.items[at..][0..2], value, if (random.boolean()) .little else .big);
            },
            .interesting_u32 => if (len >= 4) {
                const value = interesting_u32[random.uintLessThan(usize, interesting_u32.len)];
                const at = random.uintLessThan(usize, len - 3);
                std.mem.writeInt(u32, bytes.items[at..][0..4], value, if (random.boolean()) .little else .big);
            },
            .insert_random => {
                var run: [16]u8 = undefined;
                const count = 1 + random.uintLessThan(usize, run.len);
                random.bytes(run[0..count]);
                try bytes.insertSlice(allocator, random.uintAtMost(usize, len), run[0..count]);
            },
            .delete_range => if (len > 0) {
                const start = random.uintLessThan(usize, len);
                const count = 1 + random.uintLessThan(usize, @max(1, @min(len - start, len / 4 + 1)));
                bytes.replaceRangeAssumeCapacity(start, @min(count, len - start), &.{});
            },
            .duplicate_range => if (len > 0) {
                const start = random.uintLessThan(usize, len);
                const count = 1 + random.uintLessThan(usize, @min(len - start, 4096));
                const copy = try allocator.dupe(u8, bytes.items[start..][0..count]);
                defer allocator.free(copy);
                try bytes.insertSlice(allocator, random.uintAtMost(usize, len), copy);
            },
            .truncate => if (len > 0) {
                bytes.shrinkRetainingCapacity(random.uintLessThan(usize, len));
            },
            .splice => if (self.seeds.len > 0) {
                const other = self.seeds[random.uintLessThan(usize, self.seeds.len)];
                const keep = random.uintAtMost(usize, len);
                const from = random.uintAtMost(usize, other.len);
                bytes.shrinkRetainingCapacity(keep);
                try bytes.appendSlice(allocator, other[from..]);
            },
            .insert_token => {
                const inserted = self.token(format);
                try bytes.insertSlice(allocator, random.uintAtMost(usize, len), inserted);
            },
            .replace_number => try self.replaceNumber(allocator, bytes, null),
            .nest => if (format == .json or format == .json_lines) {
                // Deep nesting: a stack-overflow probe for anything that walks
                // a document level by level, or writes it again. Closed where it
                // is opened, in a number's place, or the text is no JSON and
                // the parser is all it ever reaches.
                const depth = 1 + random.uintLessThan(usize, 2000);
                const nested = try allocator.alloc(u8, depth * 2);
                defer allocator.free(nested);
                @memset(nested[0..depth], '[');
                @memset(nested[depth..], ']');
                try self.replaceNumber(allocator, bytes, nested);
            },
        }
    }

    fn token(self: *Mutator, format: Format) []const u8 {
        const random = self.random;
        const own = self.dictionary.len;
        const shared: usize = switch (format) {
            .json, .json_lines => json_tokens.len,
            .binary, .text => 0,
        };
        const pick = random.uintLessThan(usize, own + shared + interesting_numbers.len);
        if (pick < own) return self.dictionary[pick];
        if (pick < own + shared) return json_tokens[pick - own];
        return interesting_numbers[pick - own - shared];
    }

    /// Swap one number in the text for `with`, or for an interesting number: the
    /// edit that finds `@intCast` panics, because it keeps the rest of the
    /// document valid.
    fn replaceNumber(self: *Mutator, allocator: Allocator, bytes: *std.ArrayList(u8), with: ?[]const u8) error{OutOfMemory}!void {
        const len = bytes.items.len;
        if (len == 0) return;
        const probe = self.random.uintLessThan(usize, len);
        // The first digit at or after the probe, wrapping once.
        var at: ?usize = null;
        for (0..len) |offset| {
            const index = (probe + offset) % len;
            if (std.ascii.isDigit(bytes.items[index])) {
                at = index;
                break;
            }
        }
        const found = at orelse return;
        var start = found;
        while (start > 0 and isNumberByte(bytes.items[start - 1])) start -= 1;
        var end = found;
        while (end < len and isNumberByte(bytes.items[end])) end += 1;
        const replacement = with orelse interesting_numbers[self.random.uintLessThan(usize, interesting_numbers.len)];
        try bytes.replaceRange(allocator, start, end - start, replacement);
    }

    // ─── Structural JSON edits ─────────────────────────────────────────────

    /// A variant of a JSON document made by editing its parsed tree, or null
    /// when `input` is not JSON, or nests deeper than the engine writes again
    /// (a seed may: that is what it is there to try).
    pub fn mutateJson(self: *Mutator, allocator: Allocator, input: []const u8) error{OutOfMemory}!?[]u8 {
        if (json_depth.exceeds(input, json_depth.max_depth)) return null;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var root = std.json.parseFromSliceLeaky(Value, arena, input, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const edits = 1 + self.random.uintLessThan(usize, 3);
        for (0..edits) |_| try self.editTree(arena, &root);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const whitespace: std.json.Stringify.Options = if (self.random.boolean()) .{} else .{ .whitespace = .indent_2 };
        std.json.Stringify.value(root, whitespace, &out.writer) catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }

    /// `mutateJson` on one line of a JSON Lines file, the rest kept.
    fn mutateJsonLine(self: *Mutator, allocator: Allocator, input: []const u8) error{OutOfMemory}!?[]u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(allocator);
        var split = std.mem.splitScalar(u8, input, '\n');
        while (split.next()) |line| try lines.append(allocator, line);
        if (lines.items.len == 0) return null;
        const pick = self.random.uintLessThan(usize, lines.items.len);
        const edited = try self.mutateJson(allocator, lines.items[pick]) orelse return null;
        defer allocator.free(edited);
        // Keep the variant on one line: the row structure is the format.
        for (edited) |*byte| {
            if (byte.* == '\n') byte.* = ' ';
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (lines.items, 0..) |line, index| {
            if (index != 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, if (index == pick) edited else line);
        }
        return try out.toOwnedSlice(allocator);
    }

    const TreeEdit = enum { replace, delete_key, rename_key, duplicate_element, remove_element, wrap };

    fn editTree(self: *Mutator, arena: Allocator, root: *Value) error{OutOfMemory}!void {
        var nodes: std.ArrayList(*Value) = .empty;
        try collect(arena, root, &nodes, 0);
        const node = nodes.items[self.random.uintLessThan(usize, nodes.items.len)];
        switch (self.random.enumValueWithIndex(TreeEdit, u32)) {
            .replace => node.* = try self.interestingValue(arena, node.*),
            .wrap => {
                var array = std.json.Array.init(arena);
                try array.append(node.*);
                node.* = .{ .array = array };
            },
            .delete_key => switch (node.*) {
                .object => |*object| if (object.count() > 0) {
                    const index = self.random.uintLessThan(usize, object.count());
                    object.orderedRemoveAt(index);
                },
                else => node.* = .null,
            },
            .rename_key => switch (node.*) {
                .object => |*object| if (object.count() > 0) {
                    const index = self.random.uintLessThan(usize, object.count());
                    const value = object.values()[index];
                    object.orderedRemoveAt(index);
                    try object.put(arena, self.keyName(), value);
                },
                else => node.* = try self.interestingValue(arena, node.*),
            },
            .duplicate_element => switch (node.*) {
                .array => |*array| if (array.items.len > 0) {
                    const copies = 1 + self.random.uintLessThan(usize, if (self.random.boolean()) 2 else 300);
                    const element = array.items[self.random.uintLessThan(usize, array.items.len)];
                    // Deep copies: a `Value` copied by value shares its map's
                    // storage, and a later edit of one copy would corrupt all.
                    for (0..copies) |_| try array.append(try clone(arena, element));
                },
                else => {},
            },
            .remove_element => switch (node.*) {
                .array => |*array| if (array.items.len > 0) {
                    _ = array.orderedRemove(self.random.uintLessThan(usize, array.items.len));
                },
                else => {},
            },
        }
    }

    fn keyName(self: *Mutator) []const u8 {
        const own = self.dictionary.len;
        const pick = self.random.uintLessThan(usize, own + 3);
        if (pick < own) return self.dictionary[pick];
        return switch (pick - own) {
            0 => "",
            1 => "id",
            else => "x",
        };
    }

    /// A replacement value chosen to break whatever the old one was: another
    /// type, an out-of-range number, an over-long string.
    fn interestingValue(self: *Mutator, arena: Allocator, old: Value) error{OutOfMemory}!Value {
        const random = self.random;
        return switch (random.uintLessThan(u8, 12)) {
            0 => .null,
            1 => .{ .bool = random.boolean() },
            2, 3 => .{ .number_string = interesting_numbers[random.uintLessThan(usize, interesting_numbers.len)] },
            4 => .{ .integer = switch (random.uintLessThan(u8, 6)) {
                0 => std.math.minInt(i64),
                1 => std.math.maxInt(i64),
                2 => -1,
                3 => std.math.maxInt(u32),
                4 => @as(i64, std.math.maxInt(u32)) + 1,
                else => random.int(i32),
            } },
            5 => .{ .float = switch (random.uintLessThan(u8, 5)) {
                0 => 1e300,
                1 => -1e300,
                2 => 1e-310,
                3 => -0.0,
                else => random.float(f64) * 1e6 - 5e5,
            } },
            6 => .{ .string = "" },
            7 => blk: {
                const long = try arena.alloc(u8, 1 + random.uintLessThan(usize, 600));
                @memset(long, 'x');
                break :blk .{ .string = long };
            },
            8 => .{ .string = self.keyName() },
            9 => .{ .array = std.json.Array.init(arena) },
            10 => .{ .object = .empty },
            else => switch (old) {
                // Same type, nudged: an integer off by one past an edge.
                .integer => |number| .{ .integer = number +% @as(i64, random.intRangeAtMost(i8, -2, 2)) *% (@as(i64, 1) << random.uintLessThan(u6, 40)) },
                .float => |number| .{ .float = -number },
                .bool => |flag| .{ .bool = !flag },
                else => .null,
            },
        };
    }
};

/// A deep copy of `value` in `arena` (strings are shared: they are never edited).
fn clone(arena: Allocator, value: Value) error{OutOfMemory}!Value {
    return switch (value) {
        .array => |array| blk: {
            var copy = try std.json.Array.initCapacity(arena, array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try clone(arena, item));
            break :blk .{ .array = copy };
        },
        .object => |object| blk: {
            var copy: std.json.ObjectMap = .empty;
            try copy.ensureTotalCapacity(arena, object.count());
            var iterator = object.iterator();
            while (iterator.next()) |entry| copy.putAssumeCapacity(entry.key_ptr.*, try clone(arena, entry.value_ptr.*));
            break :blk .{ .object = copy };
        },
        else => value,
    };
}

fn collect(arena: Allocator, node: *Value, nodes: *std.ArrayList(*Value), depth: usize) error{OutOfMemory}!void {
    try nodes.append(arena, node);
    // A seed is shallow; the bound only keeps a nested variant from recursing
    // without end when a mutant becomes the next seed.
    if (depth > 64) return;
    switch (node.*) {
        .array => |*array| for (array.items) |*item| try collect(arena, item, nodes, depth + 1),
        .object => |*object| for (object.values()) |*item| try collect(arena, item, nodes, depth + 1),
        else => {},
    }
}

fn isNumberByte(byte: u8) bool {
    return std.ascii.isDigit(byte) or byte == '-' or byte == '+' or byte == '.' or byte == 'e' or byte == 'E';
}

test {
    _ = @import("mutator_tests.zig");
}
