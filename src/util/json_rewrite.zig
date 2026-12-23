//! **A JSON file written again after a change to what it says, every other byte
//! its own.** A person lays a file out by hand (a fighter's moves, one a line;
//! a blank line between two groups), and an upgrade that moved one key must not
//! show them a file that changed from top to bottom.
//!
//! `rewrite` walks the changed value beside the text it was read from: what is
//! the same is copied, an object or a list that changed keeps its own line
//! breaks and spaces, and only what is new is printed, the way zigame prints
//! (`encode`). Lengths and depth are a stranger's: a text nested deeper than
//! `json_depth.max_depth`, or that is not JSON, is printed whole.
const std = @import("std");
const json_depth = @import("json_depth.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Out = std.Io.Writer;

/// `file` as text: the bytes of `bytes` it was read from, but where it says
/// something else. In `arena`; `bytes` itself when nothing does.
pub fn rewrite(arena: Allocator, bytes: []const u8, file: Value) error{OutOfMemory}![]const u8 {
    const root = (try read(arena, bytes)) orelse return encode(arena, file);
    if (same(file, &root, bytes)) return bytes;
    var out: Out.Allocating = .init(arena);
    const writer: Writer = .{ .bytes = bytes, .out = &out.writer, .line_end = lineEnd(bytes) };
    writer.whole(file, &root) catch return error.OutOfMemory;
    return out.written();
}

/// **A parsed file as the text zigame writes**: two spaces a level, and a list
/// of plain values (a position, a colour) on one line. Caller frees.
pub fn encode(allocator: Allocator, file: Value) error{OutOfMemory}![]u8 {
    var out: Out.Allocating = .init(allocator);
    defer out.deinit();
    print(&out.writer, file, "\n", "", 0) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// How the lines of `bytes` end.
fn lineEnd(bytes: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, bytes, '\n') orelse return "\n";
    return if (at != 0 and bytes[at - 1] == '\r') "\r\n" else "\n";
}

// ─── The text, with where each value is ────────────────────────────────────

/// A value and the bytes it is, the brackets or quotes included.
pub const Node = struct {
    start: usize,
    end: usize,
    what: union(enum) {
        object: []const Member,
        array: []const Node,
        string: []const u8,
        /// A number, `true`, `false` or `null`: its bytes say which.
        word,
    },
};

/// `start` to `key_end` is the key, quotes included.
pub const Member = struct { key: []const u8, start: usize, key_end: usize, node: Node };

/// `bytes` as nodes, or null when it is not JSON or nests too deep to walk.
pub fn read(arena: Allocator, bytes: []const u8) error{OutOfMemory}!?Node {
    if (json_depth.exceeds(bytes, json_depth.max_depth)) return null;
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    defer scanner.deinit();
    const root = readNode(arena, &scanner) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const rest = scanner.next() catch return null;
    return if (rest == .end_of_document) root else null;
}

fn readNode(arena: Allocator, scanner: *std.json.Scanner) !Node {
    // Peeking leaves the cursor on the value's first byte.
    const kind = try scanner.peekNextTokenType();
    const start = scanner.cursor;
    switch (kind) {
        .object_begin => {
            _ = try scanner.next();
            var members: std.ArrayList(Member) = .empty;
            while (try scanner.peekNextTokenType() != .object_end) {
                const key_start = scanner.cursor;
                const key = switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
                    .string, .allocated_string => |text| text,
                    else => return error.SyntaxError,
                };
                const key_end = scanner.cursor;
                try members.append(arena, .{ .key = key, .start = key_start, .key_end = key_end, .node = try readNode(arena, scanner) });
            }
            _ = try scanner.next();
            return .{ .start = start, .end = scanner.cursor, .what = .{ .object = members.items } };
        },
        .array_begin => {
            _ = try scanner.next();
            var items: std.ArrayList(Node) = .empty;
            while (try scanner.peekNextTokenType() != .array_end) try items.append(arena, try readNode(arena, scanner));
            _ = try scanner.next();
            return .{ .start = start, .end = scanner.cursor, .what = .{ .array = items.items } };
        },
        .string => {
            const text = switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
                .string, .allocated_string => |text| text,
                else => return error.SyntaxError,
            };
            return .{ .start = start, .end = scanner.cursor, .what = .{ .string = text } };
        },
        else => {
            _ = try scanner.nextAlloc(arena, .alloc_if_needed);
            return .{ .start = start, .end = scanner.cursor, .what = .word };
        },
    }
}

/// Whether `value` is what the text at `node` says.
fn same(value: Value, node: *const Node, bytes: []const u8) bool {
    const word = bytes[node.start..node.end];
    switch (value) {
        .object => |object| {
            if (node.what != .object or node.what.object.len != object.count()) return false;
            for (object.keys(), object.values(), node.what.object) |key, member, *old| {
                if (!std.mem.eql(u8, key, old.key) or !same(member, &old.node, bytes)) return false;
            }
            return true;
        },
        .array => |array| {
            if (node.what != .array or node.what.array.len != array.items.len) return false;
            for (array.items, node.what.array) |item, *old| if (!same(item, old, bytes)) return false;
            return true;
        },
        .string => |text| return node.what == .string and std.mem.eql(u8, text, node.what.string),
        .null => return node.what == .word and std.mem.eql(u8, word, "null"),
        .bool => |on| return node.what == .word and std.mem.eql(u8, word, if (on) "true" else "false"),
        .number_string => |digits| return node.what == .word and std.mem.eql(u8, word, digits),
        .integer, .float => {
            if (node.what != .word) return false;
            const read_now = std.fmt.parseFloat(f64, word) catch return false;
            const number: f64 = if (value == .integer) @floatFromInt(value.integer) else value.float;
            return read_now == number;
        },
    }
}

// ─── Writing ───────────────────────────────────────────────────────────────

const Writer = struct {
    bytes: []const u8,
    out: *Out,
    line_end: []const u8,

    fn whole(self: Writer, file: Value, root: *const Node) Out.Error!void {
        try self.out.writeAll(self.bytes[0..root.start]);
        try self.value(file, root, "");
        try self.out.writeAll(self.bytes[root.end..]);
    }

    /// `changed` where `old` was, or where nothing was, after `gap`: the bytes
    /// between the value before it and this one.
    fn value(self: Writer, changed: Value, old: ?*const Node, gap: []const u8) Out.Error!void {
        if (old) |node| {
            if (same(changed, node, self.bytes)) return self.out.writeAll(self.bytes[node.start..node.end]);
            if (changed == .object and node.what == .object and node.what.object.len != 0 and changed.object.count() != 0)
                return self.object(changed.object, node);
            if (changed == .array and node.what == .array and node.what.array.len != 0 and changed.array.items.len != 0)
                return self.array(changed.array.items, node);
        }
        const line = std.mem.lastIndexOfScalar(u8, gap, '\n');
        // Beside others on one line, or on a line of its own as far in.
        if (line == null and gap.len != 0) return std.json.Stringify.value(changed, .{}, self.out);
        return print(self.out, changed, self.line_end, if (line) |at| gap[at + 1 ..] else "", 0);
    }

    fn object(self: Writer, changed: std.json.ObjectMap, node: *const Node) Out.Error!void {
        const members = node.what.object;
        const first = self.bytes[node.start + 1 .. members[0].start];
        const next = if (members.len > 1) self.bytes[members[0].node.end..members[1].start] else null;
        const colon = self.bytes[members[0].key_end..members[0].node.start];
        try self.out.writeByte('{');
        for (changed.keys(), changed.values(), 0..) |key, member, index| {
            const at: ?usize = for (members, 0..) |*old, position| {
                if (std.mem.eql(u8, old.key, key)) break position;
            } else null;
            const gap = if (index == 0)
                first
            else if (at != null and at.? != 0)
                self.bytes[members[at.? - 1].node.end..members[at.?].start]
            else
                next orelse "";
            if (index != 0 and gap.len == 0) {
                // The one member it had gives no gap between two.
                try self.out.writeByte(',');
                try self.out.writeAll(if (first.len == 0) " " else first);
            } else try self.out.writeAll(gap);
            const around = if (gap.len != 0) gap else if (first.len != 0) first else " ";
            if (at) |position| {
                const old = &members[position];
                try self.out.writeAll(self.bytes[old.start..old.node.start]);
                try self.value(member, &old.node, around);
            } else {
                try std.json.Stringify.encodeJsonString(key, .{}, self.out);
                try self.out.writeAll(colon);
                try self.value(member, null, around);
            }
        }
        try self.out.writeAll(self.bytes[members[members.len - 1].node.end..node.end]);
    }

    fn array(self: Writer, changed: []const Value, node: *const Node) Out.Error!void {
        const items = node.what.array;
        const first = self.bytes[node.start + 1 .. items[0].start];
        const next = if (items.len > 1) self.bytes[items[0].end..items[1].start] else null;
        try self.out.writeByte('[');
        // An item is the one it was: by its place in a list as long as it was,
        // else the next one that says the same.
        var from: usize = 0;
        for (changed, 0..) |item, index| {
            const at: ?usize = if (changed.len == items.len) index else for (items[from..], from..) |*old, position| {
                if (same(item, old, self.bytes)) break position;
            } else null;
            if (at) |position| from = position + 1;
            const gap = if (index == 0)
                first
            else if (at != null and at.? != 0)
                self.bytes[items[at.? - 1].end..items[at.?].start]
            else
                next orelse "";
            if (index != 0 and gap.len == 0) {
                try self.out.writeByte(',');
                try self.out.writeAll(if (first.len == 0) " " else first);
            } else try self.out.writeAll(gap);
            try self.value(item, if (at) |position| &items[position] else null, if (gap.len != 0) gap else if (first.len != 0) first else " ");
        }
        try self.out.writeAll(self.bytes[items[items.len - 1].end..node.end]);
    }
};

/// `value` as zigame writes it, on lines that end with `line_end` and start
/// with `indent` and two spaces more for each level.
fn print(out: *Out, value: Value, line_end: []const u8, indent: []const u8, depth: usize) Out.Error!void {
    switch (value) {
        .object => |object| {
            if (object.count() == 0) return out.writeAll("{}");
            try out.writeByte('{');
            for (object.keys(), object.values(), 0..) |key, member, index| {
                try newLine(out, index != 0, line_end, indent, depth + 1);
                try std.json.Stringify.encodeJsonString(key, .{}, out);
                try out.writeAll(": ");
                try print(out, member, line_end, indent, depth + 1);
            }
            try newLine(out, false, line_end, indent, depth);
            try out.writeByte('}');
        },
        .array => |array| {
            const plain = for (array.items) |item| {
                if (item == .object or item == .array) break false;
            } else true;
            try out.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (!plain) try newLine(out, index != 0, line_end, indent, depth + 1) else if (index != 0) try out.writeAll(", ");
                try print(out, item, line_end, indent, depth + 1);
            }
            if (!plain) try newLine(out, false, line_end, indent, depth);
            try out.writeByte(']');
        },
        else => try std.json.Stringify.value(value, .{}, out),
    }
}

fn newLine(out: *Out, comma: bool, line_end: []const u8, indent: []const u8, depth: usize) Out.Error!void {
    if (comma) try out.writeByte(',');
    try out.writeAll(line_end);
    try out.writeAll(indent);
    try out.splatByteAll(' ', depth * 2);
}

test {
    _ = @import("json_rewrite_tests.zig");
}
