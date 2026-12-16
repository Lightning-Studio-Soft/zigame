//! **JSON into Lua and Lua into JSON** — the two conversions a project tool
//! needs (docs/PROJECT_FORMAT.md → "Project tools"): its arguments arrive as a
//! JSON object and become a Lua table, its answer is a Lua value that goes back
//! as JSON, and a `schema = { … }` table becomes JSON Schema text.
//!
//! JSON → Lua runs INSIDE a protected call (`pushProtected`): building tables
//! allocates, and an allocation the sandbox's memory cap refuses must be a Lua
//! error the call reports, never a panic in the host. Lua → JSON only reads —
//! raw `next`, raw length, raw gets, no metamethod is ever invoked — so a table
//! with a hostile `__index` or `__pairs` cannot run code while it is converted.
//!
//! | Lua | JSON |
//! | --- | --- |
//! | `nil` | `null` |
//! | boolean, integer, finite float, UTF-8 string | the same |
//! | a table `1..n` with nothing else in it | an array |
//! | any other table | an object, keys sorted (integer keys become their digits) |
//! | an entity handle | its id |
//! | an empty table | `{}` |
//!
//! A function, a coroutine, a userdata, a non-finite number, a string that is
//! not UTF-8 or a table nested past `max_depth` (a table that contains itself)
//! is refused with a reason, never approximated.
const std = @import("std");
const zlua = @import("zlua");

const Lua = zlua.Lua;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

/// Deepest nesting either conversion walks.
pub const max_depth: usize = 32;
/// Most keys one table may have to be written.
pub const max_keys: usize = 4096;

/// Why a Lua value could not become JSON, or JSON a Lua value.
pub const Refusal = struct {
    buffer: [200]u8 = undefined,
    len: usize = 0,

    /// The reason, or "" when there is none.
    pub fn message(self: *const Refusal) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Keep a reason, cut to fit the buffer.
    pub fn set(self: *Refusal, comptime format: []const u8, format_args: anytype) void {
        const text = std.fmt.bufPrint(&self.buffer, format, format_args) catch self.buffer[0..];
        self.len = text.len;
    }
};

/// `Refused` has its reason in the `Refusal`; the other two are the writer's.
pub const WriteError = error{ Refused, OutOfMemory, WriteFailed };

/// Write the Lua value at `index` as JSON. `entity_meta_ref` is the registry
/// ref of the entity-handle metatable (a handle becomes its id; `no_ref` for
/// none). On `error.Refused`, `refusal` says why; the Lua stack is left as it
/// was either way.
pub fn write(allocator: Allocator, lua: *Lua, index: i32, out: *Stringify, entity_meta_ref: i32, refusal: *Refusal) WriteError!void {
    const top = lua.getTop();
    defer lua.setTop(top);
    const writer: Writer = .{ .allocator = allocator, .lua = lua, .out = out, .entity_meta_ref = entity_meta_ref, .refusal = refusal };
    try writer.value(lua.absIndex(index), 0);
}

/// The Lua value at `index` as JSON text (allocated).
pub fn stringify(allocator: Allocator, lua: *Lua, index: i32, entity_meta_ref: i32, refusal: *Refusal) error{ Refused, OutOfMemory }![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    var out: Stringify = .{ .writer = &buffer.writer };
    write(allocator, lua, index, &out, entity_meta_ref, refusal) catch |err| return switch (err) {
        error.Refused => error.Refused,
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
    };
    return buffer.toOwnedSlice() catch error.OutOfMemory;
}

const Writer = struct {
    allocator: Allocator,
    lua: *Lua,
    out: *Stringify,
    entity_meta_ref: i32,
    refusal: *Refusal,

    fn refuse(self: Writer, comptime format: []const u8, format_args: anytype) WriteError {
        self.refusal.set(format, format_args);
        return error.Refused;
    }

    fn value(self: Writer, index: i32, depth: usize) WriteError!void {
        const lua = self.lua;
        if (depth > max_depth) return self.refuse("nested more than {d} tables deep (does a table contain itself?)", .{max_depth});
        switch (lua.typeOf(index)) {
            .none, .nil => try self.out.write(null),
            .boolean => try self.out.write(lua.toBoolean(index)),
            .number => {
                if (lua.isInteger(index)) return self.out.write(lua.toInteger(index) catch unreachable);
                const number = lua.toNumber(index) catch unreachable;
                if (!std.math.isFinite(number)) return self.refuse("a number that is not finite (nan or inf) has no JSON spelling", .{});
                try self.out.write(number);
            },
            .string => {
                // A string is read in place: `toString` converts only numbers.
                const text = lua.toString(index) catch unreachable;
                if (!std.unicode.utf8ValidateSlice(text)) return self.refuse("a string that is not UTF-8 has no JSON spelling", .{});
                try self.out.write(text);
            },
            .table => try self.table(index, depth),
            else => |kind| return self.refuse("a {s} has no JSON spelling", .{@tagName(kind)}),
        }
    }

    /// Push `table[key]` (raw) and write it; the stack is back where it was.
    fn field(self: Writer, table_index: i32, depth: usize) WriteError!void {
        _ = self.lua.getTableRaw(table_index);
        defer self.lua.pop(1);
        try self.value(self.lua.getTop(), depth);
    }

    fn table(self: Writer, index: i32, depth: usize) WriteError!void {
        const lua = self.lua;
        // Each level holds a few slots while it walks: make room first (a
        // C caller gets only 20 by default).
        lua.checkStack(8) catch return self.refuse("nested too deep to read", .{});
        // An entity handle is its id.
        if (self.entity_meta_ref != zlua.no_ref) {
            if (lua.getMetatable(index)) |_| {
                _ = lua.getIndexRaw(zlua.registry_index, self.entity_meta_ref);
                const is_handle = lua.equalRaw(-1, -2);
                lua.pop(2);
                if (is_handle) {
                    _ = lua.pushString("id");
                    return self.field(index, depth + 1);
                }
            } else |_| {}
        }

        // Collect the keys. Strings point into the table, which keeps them
        // alive while nothing writes to it.
        var text_keys: std.ArrayList([]const u8) = .empty;
        defer text_keys.deinit(self.allocator);
        var integer_keys: std.ArrayList(i64) = .empty;
        defer integer_keys.deinit(self.allocator);
        lua.pushNil();
        while (lua.next(index)) {
            // Stack: key, value. The value goes now; the key stays for `next`.
            lua.pop(1);
            if (text_keys.items.len + integer_keys.items.len >= max_keys) {
                lua.pop(1);
                return self.refuse("a table with more than {d} keys is too large to answer with", .{max_keys});
            }
            switch (lua.typeOf(-1)) {
                .string => try text_keys.append(self.allocator, lua.toString(-1) catch unreachable),
                .number => {
                    if (!lua.isInteger(-1)) {
                        lua.pop(1);
                        return self.refuse("a table key that is a fractional number has no JSON spelling", .{});
                    }
                    try integer_keys.append(self.allocator, lua.toInteger(-1) catch unreachable);
                },
                else => |kind| {
                    lua.pop(1);
                    return self.refuse("a table key that is a {s} has no JSON spelling", .{@tagName(kind)});
                },
            }
        }

        // `1..n` and nothing else: an array.
        const count = integer_keys.items.len;
        std.mem.sort(i64, integer_keys.items, {}, std.sort.asc(i64));
        const sequence = count > 0 and text_keys.items.len == 0 and
            integer_keys.items[0] == 1 and integer_keys.items[count - 1] == @as(i64, @intCast(count));
        if (sequence) {
            try self.out.beginArray();
            for (integer_keys.items) |key| {
                lua.pushInteger(key);
                try self.field(index, depth + 1);
            }
            return self.out.endArray();
        }

        // Anything else: an object, keys sorted so the same table always
        // writes the same text (Lua's own order moves with the hash seed).
        std.mem.sort([]const u8, text_keys.items, {}, struct {
            fn lessThan(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.lessThan);
        try self.out.beginObject();
        for (integer_keys.items) |key| {
            var digits: [24]u8 = undefined;
            try self.out.objectField(std.fmt.bufPrint(&digits, "{d}", .{key}) catch unreachable);
            lua.pushInteger(key);
            try self.field(index, depth + 1);
        }
        for (text_keys.items) |key| {
            if (!std.unicode.utf8ValidateSlice(key)) return self.refuse("a table key that is not UTF-8 has no JSON spelling", .{});
            try self.out.objectField(key);
            _ = lua.pushString(key);
            try self.field(index, depth + 1);
        }
        try self.out.endObject();
    }
};

// ─── JSON into Lua ───────────────────────────────────────────────────────

/// Push `value` as a Lua value, inside a protected call so an allocation the
/// memory cap refuses is an error and not a panic. On failure nothing is left
/// pushed and the Lua error's text is in `refusal`.
pub fn pushProtected(lua: *Lua, value: *const std.json.Value, refusal: *Refusal) error{Refused}!void {
    lua.pushFunction(zlua.wrap(pushThunk));
    lua.pushLightUserdata(value);
    lua.protectedCall(.{ .args = 1, .results = 1 }) catch {
        const text = lua.toString(-1) catch "the arguments could not be built";
        refusal.set("{s}", .{text});
        lua.pop(1);
        return error.Refused;
    };
}

fn pushThunk(lua: *Lua) i32 {
    const pointer = lua.toPointer(1) orelse return 0;
    const value: *const std.json.Value = @ptrCast(@alignCast(pointer));
    pushValue(lua, value.*, 0);
    return 1;
}

/// Push `value` (depth-limited; past `max_depth` a nil stands in).
fn pushValue(lua: *Lua, value: std.json.Value, depth: usize) void {
    if (depth > max_depth) {
        lua.pushNil();
        return;
    }
    // Room for the table, a key and a value at every level (raises inside
    // the protected call when the stack cannot grow).
    lua.checkStackErr(4, "the arguments are nested too deep");
    switch (value) {
        .null => lua.pushNil(),
        .bool => |flag| lua.pushBoolean(flag),
        .integer => |number| lua.pushInteger(number),
        .float => |number| lua.pushNumber(number),
        .number_string => |text| lua.pushNumber(std.fmt.parseFloat(f64, text) catch 0),
        .string => |text| _ = lua.pushString(text),
        .array => |array| {
            lua.createTable(@intCast(@min(array.items.len, std.math.maxInt(i32))), 0);
            for (array.items, 1..) |item, position| {
                pushValue(lua, item, depth + 1);
                lua.setIndexRaw(-2, @intCast(position));
            }
        },
        .object => |object| {
            lua.createTable(0, @intCast(@min(object.count(), std.math.maxInt(i32))));
            var fields = object.iterator();
            while (fields.next()) |entry| {
                if (entry.value_ptr.* == .null) continue;
                _ = lua.pushString(entry.key_ptr.*);
                pushValue(lua, entry.value_ptr.*, depth + 1);
                lua.setTableRaw(-3);
            }
        },
    }
}

test {
    _ = @import("lua_json_tests.zig");
}
