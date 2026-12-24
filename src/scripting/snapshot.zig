//! **The scripts' state as bytes, and back** (docs/NETWORKING.md → "Rollback").
//!
//! A script keeps its state in Lua: `self.state`, the globals of its chunk's
//! environment, the upvalues its functions close over, the timers and
//! listeners it registered, the events it emitted this frame, and the numbers
//! `math.random` will draw next. A rollback has to put all of that back to
//! what it was `N` frames ago, exactly, or the re-simulation is another game.
//!
//! `capture` walks every instance and encodes what it finds as **plain data**
//! — nil, booleans, integers, floats, strings, tables of those, entity handles
//! and cancel handles — into one byte buffer. A value that is not plain data
//! (a function, a userdata, a coroutine thread, a table met twice) is **kept
//! by identity**: the object goes into a Lua table this snapshot holds in the
//! registry, and `restore` puts the same object back where it was. That is
//! the right answer for a function (code is not state) and a documented gap
//! for anything else: every such value is a `Warning` naming the script and
//! where the value sits, so a game meant for rollback can keep its state in
//! plain tables. A coroutine cannot be rewound at all — `restore` cancels
//! them, and `capture` warns about each.
//!
//! `restore` works **in place**: `self`, the environment and every nested
//! table that still exists are cleared and refilled rather than replaced, so
//! a closure holding one of them sees the rolled-back values. An instance
//! the snapshot has and the runtime has not is made again (its chunk run,
//! `on_start` not — the snapshot holds what `on_start` did); one the runtime
//! has and the snapshot has not is dropped without `on_destroy` (on this
//! timeline it never existed).
const std = @import("std");
const zlua = @import("zlua");
const runtime_mod = @import("runtime.zig");
const bindings = @import("bindings.zig");
const span = @import("../util/span.zig");

const Allocator = std.mem.Allocator;
const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Instance = runtime_mod.Instance;
const Entity = runtime_mod.Entity;

pub const magic: u32 = 0x534C_475A; // "ZGLS"
pub const version: u16 = 2;

/// Tables nested deeper than this are kept by identity rather than walked.
pub const max_depth: u32 = 32;

const Tag = enum(u8) {
    nil = 0,
    false_value = 1,
    true_value = 2,
    integer = 3,
    float = 4,
    string = 5,
    table = 6,
    entity = 7,
    /// An object kept by identity: index into the snapshot's ref table.
    ref = 8,
    /// A cancel handle (`{ id }` with the handle metatable).
    handle = 9,
};

/// Something the snapshot could not carry as data.
pub const Warning = struct {
    /// The script's project-relative path (owned).
    path: []u8,
    /// What and where (owned).
    text: []u8,
};

pub const CaptureError = error{
    OutOfMemory,
    /// `capture` was called from inside a script call.
    ScriptRunning,
};

pub const RestoreError = error{
    OutOfMemory,
    /// Not a capture of this version, or cut short.
    Malformed,
    ScriptRunning,
};

pub const Snapshot = struct {
    allocator: Allocator,
    bytes: []u8,
    /// Registry ref of the table holding every object kept by identity.
    refs_ref: i32,
    ref_count: u32,
    warnings: []Warning,

    /// Capture `runtime`'s state. Between frames only.
    pub fn capture(allocator: Allocator, runtime: *ScriptRuntime) CaptureError!Snapshot {
        if (runtime.current != null) return error.ScriptRunning;
        var encoder = Encoder{
            .allocator = allocator,
            .runtime = runtime,
            .lua = runtime.lua,
            .visited = std.AutoHashMap(usize, void).init(allocator),
        };
        defer encoder.visited.deinit();
        errdefer encoder.out.deinit(allocator);
        errdefer encoder.dropWarnings();
        const lua = runtime.lua;
        const top = lua.getTop();
        defer lua.setTop(top);
        // The ref table, and its registry ref, first: every kept object goes
        // into it as it is met.
        lua.newTable();
        lua.pushValue(-1);
        encoder.refs_ref = runtime.takeRef();
        encoder.refs_index = lua.getTop();
        errdefer runtime.dropRef(encoder.refs_ref);

        try encoder.int(u32, magic);
        try encoder.int(u16, version);
        try encoder.int(u32, runtime.next_id);
        try encoder.randomState();
        try encoder.instances();
        try encoder.timers();
        try encoder.listeners();
        try encoder.pendingEvents();
        try encoder.coroutines();
        return .{
            .allocator = allocator,
            .bytes = try encoder.out.toOwnedSlice(allocator),
            .refs_ref = encoder.refs_ref,
            .ref_count = encoder.ref_count,
            .warnings = try encoder.warnings.toOwnedSlice(allocator),
        };
    }

    /// Release the buffer and the kept objects (`runtime` is the one captured).
    pub fn deinit(self: *Snapshot, runtime: *ScriptRuntime) void {
        runtime.dropRef(self.refs_ref);
        self.allocator.free(self.bytes);
        for (self.warnings) |warning| {
            self.allocator.free(warning.path);
            self.allocator.free(warning.text);
        }
        self.allocator.free(self.warnings);
        self.* = undefined;
    }

    /// Bytes the capture holds (the ref table is not counted).
    pub fn len(self: *const Snapshot) usize {
        return self.bytes.len;
    }

    /// Put the runtime's state back as captured. Between frames only.
    pub fn restore(self: *const Snapshot, runtime: *ScriptRuntime) RestoreError!void {
        if (runtime.current != null) return error.ScriptRunning;
        const lua = runtime.lua;
        const top = lua.getTop();
        defer lua.setTop(top);
        runtime.pushRef(self.refs_ref);
        var decoder = Decoder{
            .allocator = self.allocator,
            .runtime = runtime,
            .lua = lua,
            .bytes = self.bytes,
            .refs_index = lua.getTop(),
        };
        if (try decoder.int(u32) != magic) return error.Malformed;
        if (try decoder.int(u16) != version) return error.Malformed;
        runtime.next_id = try decoder.int(u32);
        try decoder.randomState();
        try decoder.instances();
        // Everything registered is rebuilt from the capture.
        runtime.dropAllOwned();
        try decoder.timers();
        try decoder.listeners();
        try decoder.pendingEvents();
        try decoder.coroutines();
        if (decoder.pos != self.bytes.len) return error.Malformed;
    }
};

// ─── Encoding ───────────────────────────────────────────────────────────────

const Encoder = struct {
    allocator: Allocator,
    runtime: *ScriptRuntime,
    lua: *Lua,
    out: std.ArrayList(u8) = .empty,
    refs_ref: i32 = zlua.no_ref,
    /// Stack index of the ref table while capturing.
    refs_index: i32 = 0,
    ref_count: u32 = 0,
    /// Tables met in the current top-level value (by address), for cycles.
    visited: std.AutoHashMap(usize, void),
    warnings: std.ArrayList(Warning) = .empty,
    /// The script whose values are being walked (for warnings).
    current_path: []const u8 = "",

    fn int(self: *Encoder, comptime T: type, number: T) error{OutOfMemory}!void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, number, .little);
        try self.out.appendSlice(self.allocator, &buffer);
    }

    fn float(self: *Encoder, number: f64) error{OutOfMemory}!void {
        try self.int(u64, @bitCast(number));
    }

    fn bytes(self: *Encoder, data: []const u8) error{OutOfMemory}!void {
        try self.int(u32, @intCast(data.len));
        try self.out.appendSlice(self.allocator, data);
    }

    fn warn(self: *Encoder, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        const text = try std.fmt.allocPrint(self.allocator, format, args);
        errdefer self.allocator.free(text);
        const path = try self.allocator.dupe(u8, self.current_path);
        errdefer self.allocator.free(path);
        try self.warnings.append(self.allocator, .{ .path = path, .text = text });
    }

    fn dropWarnings(self: *Encoder) void {
        for (self.warnings.items) |warning| {
            self.allocator.free(warning.path);
            self.allocator.free(warning.text);
        }
        self.warnings.deinit(self.allocator);
    }

    /// `math.random`'s state: the 32 bytes of Lua 5.4's xoshiro256** in the
    /// upvalue of the `random` function. A flag says whether it was found.
    fn randomState(self: *Encoder) error{OutOfMemory}!void {
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        if (randomStatePointer(lua)) |state| {
            try self.int(u8, 1);
            try self.out.appendSlice(self.allocator, std.mem.asBytes(state));
        } else {
            try self.int(u8, 0);
        }
    }

    fn instances(self: *Encoder) error{OutOfMemory}!void {
        const lua = self.lua;
        try self.int(u32, @intCast(self.runtime.instances.items.len));
        for (self.runtime.instances.items) |instance| {
            self.current_path = instance.path;
            try self.int(u32, instance.entity);
            try self.bytes(instance.path);
            try self.int(u8, @intFromBool(instance.started));
            try self.int(u8, @intFromBool(instance.failed));
            const base = lua.getTop();
            defer lua.setTop(base);
            // `self`, then the environment's own keys.
            self.runtime.pushRef(instance.self_ref);
            try self.value(lua.getTop(), 0, "self");
            lua.pop(1);
            self.runtime.pushRef(instance.env_ref);
            if (instance.env_ref == zlua.no_ref) {
                try self.int(u8, @backingInt(Tag.nil));
                try self.int(u16, 0);
                continue;
            }
            const env = lua.getTop();
            try self.value(env, 0, "env");
            try self.upvalues(env);
        }
        self.current_path = "";
    }

    /// Every Lua function under a string key of `env`: its upvalues by
    /// number, `_ENV` excepted.
    fn upvalues(self: *Encoder, env: i32) error{OutOfMemory}!void {
        const lua = self.lua;
        // Count first: the table is walked twice.
        var count: u16 = 0;
        lua.pushNil();
        while (lua.next(env)) {
            if (lua.typeOf(-1) == .function and !lua.isCFunction(-1) and lua.typeOf(-2) == .string) count += 1;
            lua.pop(1);
        }
        try self.int(u16, count);
        lua.pushNil();
        while (lua.next(env)) {
            defer lua.pop(1);
            if (lua.typeOf(-1) != .function or lua.isCFunction(-1) or lua.typeOf(-2) != .string) continue;
            const key = lua.toString(-2) catch continue;
            try self.bytes(key);
            const function = lua.getTop();
            // Count the upvalues worth carrying.
            var carried: u8 = 0;
            var index: i32 = 1;
            while (lua.getUpvalue(function, index)) |name| : (index += 1) {
                lua.pop(1);
                if (!std.mem.eql(u8, name, "_ENV")) carried +|= 1;
                if (index == 255) break;
            } else |_| {}
            try self.int(u8, carried);
            index = 1;
            var written: u8 = 0;
            while (lua.getUpvalue(function, index)) |name| : (index += 1) {
                defer lua.pop(1);
                if (std.mem.eql(u8, name, "_ENV")) continue;
                if (written == carried) break;
                try self.int(u8, @intCast(index));
                var where_buffer: [96]u8 = undefined;
                const where = std.fmt.bufPrint(&where_buffer, "{s}'s upvalue {s}", .{ key, name }) catch key;
                try self.value(lua.getTop(), 0, where);
                written += 1;
                if (index == 255) break;
            } else |_| {}
        }
    }

    fn timers(self: *Encoder) error{OutOfMemory}!void {
        var count: u32 = 0;
        for (self.runtime.timers.items) |timer| {
            if (!timer.cancelled) count += 1;
        }
        try self.int(u32, count);
        for (self.runtime.timers.items) |timer| {
            if (timer.cancelled) continue;
            try self.int(u32, timer.id);
            try self.int(u32, timer.owner.entity);
            try self.float(timer.remaining);
            try self.float(timer.interval);
            try self.int(u32, try self.keepRef(timer.fn_ref));
        }
    }

    fn listeners(self: *Encoder) error{OutOfMemory}!void {
        var count: u32 = 0;
        for (self.runtime.listeners.items) |listener| {
            if (!listener.cancelled) count += 1;
        }
        try self.int(u32, count);
        for (self.runtime.listeners.items) |listener| {
            if (listener.cancelled) continue;
            try self.int(u32, listener.id);
            try self.int(u32, listener.owner.entity);
            try self.bytes(listener.name);
            try self.int(u8, @intFromBool(listener.predicted));
            try self.int(u32, try self.keepRef(listener.fn_ref));
        }
    }

    fn pendingEvents(self: *Encoder) error{OutOfMemory}!void {
        const lua = self.lua;
        try self.int(u32, @intCast(self.runtime.pending.items.len));
        for (self.runtime.pending.items) |event| {
            try self.bytes(event.name);
            try self.int(u8, @intFromBool(event.predicted));
            const base = lua.getTop();
            defer lua.setTop(base);
            self.runtime.pushRef(event.payload_ref);
            self.current_path = "";
            try self.value(lua.getTop(), 0, "an emitted event's payload");
        }
    }

    /// Coroutines are not carried: counted, and each one a warning.
    fn coroutines(self: *Encoder) error{OutOfMemory}!void {
        var count: u32 = 0;
        for (self.runtime.coroutines.items) |routine| {
            if (routine.done) continue;
            count += 1;
            self.current_path = routine.owner.path;
            try self.warn("a coroutine (zigame.spawn) cannot be rolled back: it is cancelled when the state is restored", .{});
        }
        self.current_path = "";
        try self.int(u32, count);
    }

    /// Put the registry object `ref` into the ref table; answer its index.
    fn keepRef(self: *Encoder, ref: i32) error{OutOfMemory}!u32 {
        const lua = self.lua;
        self.runtime.pushRef(ref);
        defer lua.pop(1);
        return self.keepTop();
    }

    /// Put the value on top of the stack into the ref table; answer its index.
    fn keepTop(self: *Encoder) error{OutOfMemory}!u32 {
        const lua = self.lua;
        self.ref_count += 1;
        lua.pushValue(-1);
        lua.setIndex(self.refs_index, self.ref_count);
        return self.ref_count;
    }

    /// Encode the value at `index`.
    fn value(self: *Encoder, index: i32, depth: u32, where: []const u8) error{OutOfMemory}!void {
        const lua = self.lua;
        const absolute = lua.absIndex(index);
        switch (lua.typeOf(absolute)) {
            .nil, .none => try self.int(u8, @backingInt(Tag.nil)),
            .boolean => try self.int(u8, @backingInt(if (lua.toBoolean(absolute)) Tag.true_value else Tag.false_value)),
            .number => {
                if (lua.isInteger(absolute)) {
                    try self.int(u8, @backingInt(Tag.integer));
                    try self.int(i64, lua.toInteger(absolute) catch 0);
                } else {
                    try self.int(u8, @backingInt(Tag.float));
                    try self.float(lua.toNumber(absolute) catch 0);
                }
            },
            .string => {
                try self.int(u8, @backingInt(Tag.string));
                try self.bytes(lua.toString(absolute) catch "");
            },
            .table => try self.table(absolute, depth, where),
            .function => {
                try self.int(u8, @backingInt(Tag.ref));
                lua.pushValue(absolute);
                defer lua.pop(1);
                try self.int(u32, try self.keepTop());
            },
            .userdata, .light_userdata, .thread => |kind| {
                try self.int(u8, @backingInt(Tag.ref));
                lua.pushValue(absolute);
                defer lua.pop(1);
                try self.int(u32, try self.keepTop());
                try self.warn("{s} holds a {s}: kept as it is, not rolled back", .{ where, lua.typeName(kind) });
            },
        }
    }

    fn table(self: *Encoder, absolute: i32, depth: u32, where: []const u8) error{OutOfMemory}!void {
        const lua = self.lua;
        // An entity handle or a cancel handle is its id — below the root only:
        // `self` itself wears the entity metatable (it answers `self:get`),
        // and it is the table being walked, not a handle in it.
        if (depth > 0 and self.hasMetatable(absolute, self.runtime.entity_meta_ref)) {
            try self.int(u8, @backingInt(Tag.entity));
            try self.int(u32, handleId(lua, absolute));
            return;
        }
        if (depth > 0 and self.hasMetatable(absolute, self.runtime.handle_meta_ref)) {
            try self.int(u8, @backingInt(Tag.handle));
            try self.int(u32, handleId(lua, absolute));
            return;
        }
        const address = @intFromPtr(lua.toPointer(absolute) orelse return);
        if (depth >= max_depth or self.visited.contains(address)) {
            // Met before in this value (a cycle, a shared table) or too deep:
            // kept by identity.
            try self.int(u8, @backingInt(Tag.ref));
            lua.pushValue(absolute);
            defer lua.pop(1);
            try self.int(u32, try self.keepTop());
            if (depth >= max_depth) try self.warn("{s} nests deeper than {d} tables: the rest is kept as it is", .{ where, max_depth });
            return;
        }
        if (depth == 0) self.visited.clearRetainingCapacity();
        try self.visited.put(address, {});
        try self.int(u8, @backingInt(Tag.table));
        var count: u32 = 0;
        lua.pushNil();
        while (lua.next(absolute)) : (count += 1) lua.pop(1);
        try self.int(u32, count);
        lua.pushNil();
        while (lua.next(absolute)) {
            // The key is at -2, the value at -1; both encoded, the key first.
            // A table key is kept by identity like any table met again.
            const key = lua.getTop() - 1;
            const item = lua.getTop();
            try self.value(key, depth + 1, where);
            try self.value(item, depth + 1, where);
            lua.pop(1);
        }
    }

    fn hasMetatable(self: *Encoder, absolute: i32, meta_ref: i32) bool {
        const lua = self.lua;
        if (meta_ref == zlua.no_ref) return false;
        lua.getMetatable(absolute) catch return false;
        self.runtime.pushRef(meta_ref);
        const same = lua.equalRaw(-1, -2);
        lua.pop(2);
        return same;
    }
};

/// The `id` field of a handle table (0 when it has none).
fn handleId(lua: *Lua, absolute: i32) u32 {
    _ = lua.pushString("id");
    defer lua.pop(1);
    if (lua.getTableRaw(absolute) != .number) return 0;
    const raw = lua.toInteger(-1) catch return 0;
    return std.math.cast(u32, raw) orelse 0;
}

/// Where `math.random` keeps its state in `runtime`, to read it and put it
/// back; null when it is not the one this engine ships.
pub fn randomState(runtime: *ScriptRuntime) ?*[4]u64 {
    return randomStatePointer(runtime.lua);
}

/// A pointer to Lua 5.4's `RanState` (four u64) behind `math.random`, or null
/// when the library is not there or is not the one this engine ships. Leaves
/// the stack as it found it.
fn randomStatePointer(lua: *Lua) ?*[4]u64 {
    const base = lua.getTop();
    defer lua.setTop(base);
    if (lua.getGlobal("math") != .table) return null;
    if (lua.getField(-1, "random") != .function) return null;
    _ = lua.getUpvalue(-1, 1) catch return null;
    if (lua.typeOf(-1) != .userdata or lua.lenRaw(-1) != @sizeOf([4]u64)) return null;
    return lua.toUserdata([4]u64, -1) catch null;
}

// ─── Decoding ───────────────────────────────────────────────────────────────

const Decoder = struct {
    allocator: Allocator,
    runtime: *ScriptRuntime,
    lua: *Lua,
    bytes: []const u8,
    pos: usize = 0,
    /// Stack index of the ref table while restoring.
    refs_index: i32,

    fn int(self: *Decoder, comptime T: type) error{Malformed}!T {
        const size = @sizeOf(T);
        if (!span.fits(usize, self.pos, size, self.bytes.len)) return error.Malformed;
        const value = std.mem.readInt(T, self.bytes[self.pos..][0..size], .little);
        self.pos += size;
        return value;
    }

    fn float(self: *Decoder) error{Malformed}!f64 {
        return @bitCast(try self.int(u64));
    }

    fn slice(self: *Decoder) error{Malformed}![]const u8 {
        const len = try self.int(u32);
        if (!span.fits(usize, self.pos, len, self.bytes.len)) return error.Malformed;
        const out = self.bytes[self.pos .. self.pos + len];
        self.pos += len;
        return out;
    }

    fn randomState(self: *Decoder) RestoreError!void {
        const present = try self.int(u8);
        if (present == 0) return;
        if (!span.fits(usize, self.pos, @sizeOf([4]u64), self.bytes.len)) return error.Malformed;
        const saved = self.bytes[self.pos..][0..@sizeOf([4]u64)];
        self.pos += @sizeOf([4]u64);
        if (randomStatePointer(self.lua)) |state| @memcpy(std.mem.asBytes(state), saved);
    }

    fn instances(self: *Decoder) RestoreError!void {
        const lua = self.lua;
        const runtime = self.runtime;
        const count = try self.int(u32);
        // Instances the snapshot does not have go first, so an id they held is
        // free for one it does.
        var kept = std.AutoHashMap(Entity, void).init(self.allocator);
        defer kept.deinit();
        const start = self.pos;
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            const entity = try self.int(u32);
            try kept.put(entity, {});
            _ = try self.slice();
            _ = try self.int(u8);
            _ = try self.int(u8);
            try self.skipValue();
            try self.skipValue();
            try self.skipUpvalues();
        }
        var alive: usize = 0;
        while (alive < runtime.instances.items.len) {
            const instance = runtime.instances.items[alive];
            if (kept.contains(instance.entity)) {
                alive += 1;
                continue;
            }
            runtime.dropInstance(instance);
        }
        self.pos = start;
        index = 0;
        while (index < count) : (index += 1) {
            const entity = try self.int(u32);
            const path = try self.slice();
            const started = (try self.int(u8)) != 0;
            const failed = (try self.int(u8)) != 0;
            var instance = runtime.find(entity);
            if (instance) |existing| {
                if (!std.mem.eql(u8, existing.path, path)) {
                    runtime.dropInstance(existing);
                    instance = null;
                }
            }
            if (instance == null) instance = runtime.restoreInstance(entity, path, started, failed);
            const target = instance orelse {
                // Could not be made (the file is gone): skip its state.
                try self.skipValue();
                try self.skipValue();
                try self.skipUpvalues();
                continue;
            };
            target.started = started;
            target.failed = failed;
            const base = lua.getTop();
            defer lua.setTop(base);
            runtime.pushRef(target.self_ref);
            try self.valueInto(lua.getTop());
            lua.pop(1);
            runtime.pushRef(target.env_ref);
            const env = lua.getTop();
            if (target.env_ref == zlua.no_ref) {
                try self.skipValue();
                try self.skipUpvalues();
                continue;
            }
            try self.valueInto(env);
            try self.upvalues(env);
        }
    }

    fn upvalues(self: *Decoder, env: i32) RestoreError!void {
        const lua = self.lua;
        const count = try self.int(u16);
        var index: u16 = 0;
        while (index < count) : (index += 1) {
            const key = try self.slice();
            const carried = try self.int(u8);
            const base = lua.getTop();
            defer lua.setTop(base);
            _ = lua.pushString(key);
            const is_function = lua.getTableRaw(env) == .function and !lua.isCFunction(-1);
            const function = lua.getTop();
            var written: u8 = 0;
            while (written < carried) : (written += 1) {
                const upvalue_index: i32 = try self.int(u8);
                if (!is_function) {
                    try self.skipValue();
                    continue;
                }
                // The current value, so a table is refilled in place.
                if (lua.getUpvalue(function, upvalue_index)) |_| {
                    try self.valueInto(lua.getTop());
                    _ = lua.setUpvalue(function, upvalue_index) catch {};
                } else |_| {
                    try self.skipValue();
                }
            }
        }
    }

    fn skipUpvalues(self: *Decoder) error{Malformed}!void {
        const count = try self.int(u16);
        var index: u16 = 0;
        while (index < count) : (index += 1) {
            _ = try self.slice();
            const carried = try self.int(u8);
            var written: u8 = 0;
            while (written < carried) : (written += 1) {
                _ = try self.int(u8);
                try self.skipValue();
            }
        }
    }

    fn timers(self: *Decoder) RestoreError!void {
        const runtime = self.runtime;
        const count = try self.int(u32);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            const id = try self.int(u32);
            const entity = try self.int(u32);
            const remaining = try self.float();
            const interval = try self.float();
            const ref_index = try self.int(u32);
            const owner = runtime.find(entity) orelse continue;
            const fn_ref = try self.takeRef(ref_index);
            runtime.timers.append(runtime.allocator, .{
                .id = id,
                .owner = owner,
                .fn_ref = fn_ref,
                .remaining = @floatCast(remaining),
                .interval = @floatCast(interval),
            }) catch {
                runtime.dropRef(fn_ref);
                return error.OutOfMemory;
            };
        }
    }

    fn listeners(self: *Decoder) RestoreError!void {
        const runtime = self.runtime;
        const count = try self.int(u32);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            const id = try self.int(u32);
            const entity = try self.int(u32);
            const name = try self.slice();
            const predicted = try self.int(u8) != 0;
            const ref_index = try self.int(u32);
            const owner = runtime.find(entity) orelse continue;
            const name_copy = try runtime.allocator.dupe(u8, name);
            errdefer runtime.allocator.free(name_copy);
            const fn_ref = try self.takeRef(ref_index);
            runtime.listeners.append(runtime.allocator, .{ .id = id, .owner = owner, .name = name_copy, .fn_ref = fn_ref, .predicted = predicted }) catch {
                runtime.dropRef(fn_ref);
                return error.OutOfMemory;
            };
        }
    }

    fn pendingEvents(self: *Decoder) RestoreError!void {
        const lua = self.lua;
        const runtime = self.runtime;
        const count = try self.int(u32);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            const name = try self.slice();
            const predicted = try self.int(u8) != 0;
            const base = lua.getTop();
            defer lua.setTop(base);
            try self.valueFresh();
            const payload_ref: i32 = if (lua.typeOf(-1) == .nil) zlua.no_ref else runtime.takeRef();
            runtime.queueEvent(name, payload_ref) catch {
                runtime.dropRef(payload_ref);
                return error.OutOfMemory;
            };
            runtime.pending.items[runtime.pending.items.len - 1].predicted = predicted;
        }
    }

    fn coroutines(self: *Decoder) error{Malformed}!void {
        _ = try self.int(u32);
    }

    /// A new registry ref of the kept object `index`.
    fn takeRef(self: *Decoder, index: u32) error{Malformed}!i32 {
        const lua = self.lua;
        if (index == 0) return error.Malformed;
        _ = lua.getIndex(self.refs_index, index);
        return self.runtime.takeRef();
    }

    /// Restore a value **into** the slot at `target`: a table there is
    /// refilled in place when the saved value is a table; otherwise the slot
    /// is replaced. Leaves the restored value on top of the stack.
    fn valueInto(self: *Decoder, target: i32) RestoreError!void {
        const lua = self.lua;
        const absolute = lua.absIndex(target);
        const tag_byte = try self.int(u8);
        const tag = std.enums.fromInt(Tag, tag_byte) orelse return error.Malformed;
        if (tag == .table and lua.typeOf(absolute) == .table) {
            lua.pushValue(absolute);
            try self.fillTable(lua.getTop());
            return;
        }
        try self.pushTagged(tag);
    }

    /// Restore a value as a fresh object on top of the stack.
    fn valueFresh(self: *Decoder) RestoreError!void {
        const tag_byte = try self.int(u8);
        const tag = std.enums.fromInt(Tag, tag_byte) orelse return error.Malformed;
        try self.pushTagged(tag);
    }

    fn pushTagged(self: *Decoder, tag: Tag) RestoreError!void {
        const lua = self.lua;
        switch (tag) {
            .nil => lua.pushNil(),
            .false_value => lua.pushBoolean(false),
            .true_value => lua.pushBoolean(true),
            .integer => lua.pushInteger(try self.int(i64)),
            .float => lua.pushNumber(try self.float()),
            .string => _ = lua.pushString(try self.slice()),
            .table => {
                lua.newTable();
                try self.fillTable(lua.getTop());
            },
            .entity => bindings.pushEntityHandle(self.runtime, lua, try self.int(u32)),
            .handle => bindings.pushHandle(self.runtime, lua, try self.int(u32)),
            .ref => {
                const index = try self.int(u32);
                if (index == 0) return error.Malformed;
                _ = lua.getIndex(self.refs_index, index);
            },
        }
    }

    /// Fill the table at `table` from the capture's pairs (the tag has been
    /// read): every saved key set, every other key removed.
    fn fillTable(self: *Decoder, table: i32) RestoreError!void {
        const lua = self.lua;
        const absolute = lua.absIndex(table);
        const count = try self.int(u32);
        // The keys this capture holds, so the rest can be removed after.
        lua.newTable();
        const saved_keys = lua.getTop();
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            try self.valueFresh(); // the key
            lua.pushValue(-1);
            lua.pushBoolean(true);
            lua.setTableRaw(saved_keys);
            // The current value under the key, for an in-place refill.
            lua.pushValue(-1);
            _ = lua.getTableRaw(absolute);
            const current = lua.getTop();
            try self.valueInto(current);
            // Stack: key, current, restored. Assign table[key] = restored.
            lua.remove(current);
            lua.setTableRaw(absolute);
        }
        // Remove every key not in the capture. Setting the CURRENT key to nil
        // during a traversal is allowed by Lua.
        lua.pushNil();
        while (lua.next(absolute)) {
            lua.pop(1);
            lua.pushValue(-1);
            if (lua.getTableRaw(saved_keys) == .nil) {
                lua.pop(1);
                lua.pushValue(-1);
                lua.pushNil();
                lua.setTableRaw(absolute);
            } else {
                lua.pop(1);
            }
        }
        lua.pop(1); // saved_keys
    }

    /// Step over one encoded value without building it.
    fn skipValue(self: *Decoder) error{Malformed}!void {
        const tag_byte = try self.int(u8);
        const tag = std.enums.fromInt(Tag, tag_byte) orelse return error.Malformed;
        switch (tag) {
            .nil, .false_value, .true_value => {},
            .integer => _ = try self.int(i64),
            .float => _ = try self.float(),
            .string => _ = try self.slice(),
            .table => {
                const count = try self.int(u32);
                var index: u32 = 0;
                while (index < count) : (index += 1) {
                    try self.skipValue();
                    try self.skipValue();
                }
            },
            .entity, .handle, .ref => _ = try self.int(u32),
        }
    }
};

test {
    _ = @import("snapshot_tests.zig");
}
