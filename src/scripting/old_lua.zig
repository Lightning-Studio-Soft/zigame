//! **A script that says an old name** (docs/PROJECT_FORMAT.md -> "When a name
//! changes"): it runs as if it said today's, and the log says once a run what
//! replaced it, with the script's line. A line somebody asked for (`run_lua`,
//! the console) is answered with it instead.
//!
//! Nothing here is on the way of a script that says today's names: an API table
//! answers from its own keys first, and only a key it does not have comes to
//! `apiIndex`; a component's table wears `fieldIndex` only when one of its
//! fields was renamed.
const std = @import("std");
const builtin = @import("builtin");
const zlua = @import("zlua");
const core = @import("../core.zig");
const old_name = @import("../ecs/old_name.zig");
const old_lua_names = @import("old_lua_names.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const ComponentMeta = core.ecs.ComponentMeta;
const RowsDescriptor = core.ecs.RowsDescriptor;
const log = @import("../util/log.zig").scoped(.script);

/// What `lookup` answers for `arguments`; an old name it goes through is said.
/// `lookup` raises no Lua error: that would leave the listener behind.
pub fn hearing(lua: *Lua, comptime lookup: anytype, arguments: anytype) @typeInfo(@TypeOf(lookup)).@"fn".return_type.? {
    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    const found = @call(.auto, lookup, arguments);
    _ = old_name.listen(before);
    for (heard.uses()) |use| say(lua, use);
    return found;
}

/// Say `use`, which the Lua function that called the running binding made.
fn say(lua: *Lua, use: old_name.Use) void {
    const self = ScriptRuntime.fromState(lua);
    if (self.current == null) return old_name.tell(use);
    if (!self.old_names.add(use)) return;
    lua.where(1);
    defer lua.pop(1);
    warn("{s}{f}", .{ lua.toString(-1) catch "", use });
}

fn warn(comptime format: []const u8, values: anytype) void {
    log.warn(format ++ ". The old name still works", values);
    if (builtin.is_test) last_said_len = (std.mem.print(&last_said, format, values) catch return).len;
}

/// The last line a script was told, for a test: the log is the test runner's.
threadlocal var last_said: [256]u8 = undefined;
threadlocal var last_said_len: usize = 0;

pub fn lastSaid() []const u8 {
    comptime std.debug.assert(builtin.is_test);
    return last_said[0..last_said_len];
}

// ─── The API's own names ────────────────────────────────────────────────────

/// Let each table that had a name of `old_lua_names` answer to it. Called once,
/// when every table is made.
pub fn install(self: *ScriptRuntime) void {
    const lua = self.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    for (old_lua_names.all()) |*row| {
        lua.setTop(top);
        switch (old_lua_names.Kind.of(row.name)) {
            // `entityIndex` and `ScriptRuntime.callback` ask when they miss.
            .entity, .callback => {},
            .handle => {
                self.pushRef(self.handle_meta_ref);
                _ = lua.getField(-1, "__index");
                answerTo(lua, "handle:");
            },
            .path => {
                const table = row.name[0 .. std.mem.lastIndexOfScalar(u8, row.name, '.') orelse 0];
                self.pushRef(self.base_ref);
                if (table.len != 0 and !follow(lua, table)) {
                    log.warn("{s}: no {s} to answer to it", .{ row.name, table });
                    continue;
                }
                answerTo(lua, row.name[0 .. table.len + @intFromBool(table.len != 0)]);
            },
        }
    }
}

/// Replace the table on the stack with the one `path` leads to from it (the
/// table behind a read-only proxy), or say there is none.
fn follow(lua: *Lua, path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| {
        _ = lua.pushString(part);
        if (lua.getTableRaw(-2) != .table) return false;
        lua.remove(-2);
        lua.getMetatable(-1) catch continue;
        if (lua.getField(-1, "__index") != .table) {
            lua.pop(2);
            continue;
        }
        lua.remove(-2);
        lua.remove(-2);
    }
    return true;
}

/// A key the table on the stack does not have is looked for as `<prefix><key>`.
fn answerTo(lua: *Lua, prefix: []const u8) void {
    if (lua.getMetatable(-1)) |_| return lua.pop(1) else |_| {}
    lua.newTable();
    _ = lua.pushString(prefix);
    lua.pushClosure(zlua.wrap(apiIndex), 1);
    lua.setField(-2, "__index");
    lua.setMetatable(-2);
}

/// `__index` of a table of the API, for a key it does not have.
fn apiIndex(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const row = rowOf(lua, lua.toString(Lua.upvalueIndex(1)) catch "") orelse {
        lua.pushNil();
        return 1;
    };
    say(lua, old_lua_names.use(row));
    if (old_lua_names.Kind.of(row.now) == .handle) {
        pushRefOn(lua, self.handle_meta_ref);
        _ = lua.getField(-1, "__index");
        _ = lua.pushString(row.now["handle:".len..]);
        _ = lua.getTableRaw(-2);
        return 1;
    }
    pushRefOn(lua, self.base_ref);
    var parts = std.mem.splitScalar(u8, row.now, '.');
    while (parts.next()) |part| {
        if (lua.typeOf(-1) != .table) {
            lua.pushNil();
            return 1;
        }
        _ = lua.pushString(part);
        _ = lua.getTable(-2);
    }
    return 1;
}

/// `entity:<key>`, for a key no method has: pushes the method it is now, or nil.
pub fn pushEntityMethod(lua: *Lua) void {
    const self = ScriptRuntime.fromState(lua);
    const row = rowOf(lua, "entity:") orelse return lua.pushNil();
    say(lua, old_lua_names.use(row));
    pushRefOn(lua, self.entity_methods_ref);
    _ = lua.pushString(row.now["entity:".len..]);
    _ = lua.getTableRaw(-2);
}

/// The row of `<prefix><key>`, the key being the call's second argument.
fn rowOf(lua: *Lua, prefix: []const u8) ?*const old_lua_names.OldLua {
    if (lua.typeOf(2) != .string) return null;
    return old_lua_names.find(prefix, lua.toString(2) catch return null);
}

/// The function a script defines by a name the callback `name` had before, pushed
/// over the script's environment. It goes before one called `name`: a script that
/// has both was written when that was a name like any, for what it likes.
pub fn pushOldCallback(self: *ScriptRuntime, path: []const u8, name: []const u8) bool {
    const lua = self.lua;
    for (old_lua_names.all()) |*row| {
        if (old_lua_names.Kind.of(row.now) != .callback or !std.mem.eql(u8, row.now["script:".len..], name)) continue;
        _ = lua.pushString(row.name["script:".len..]);
        if (lua.getTableRaw(-2) != .function) {
            lua.pop(1);
            continue;
        }
        if (self.old_names.add(old_lua_names.use(row))) warn("{s}: {f}", .{ path, old_lua_names.use(row) });
        return true;
    }
    return false;
}

fn pushRefOn(lua: *Lua, ref: i32) void {
    _ = lua.getIndexRaw(zlua.registry_index, ref);
}

// ─── A component's fields ───────────────────────────────────────────────────

/// The table on the stack is `meta`'s, or a row of its `rows`: it answers to
/// its fields' old names, read and written (`grip.range` is `grip.reach`).
/// `pairs` sees today's alone.
pub fn answerToOldFields(lua: *Lua, meta: *const ComponentMeta, rows: ?*const RowsDescriptor) void {
    var buffer: [256]u8 = undefined;
    const key = std.mem.printSentinel(&buffer, "zigame.old_fields.{s}.{s}", .{ meta.name, if (rows) |table| table.name else "" }, 0) catch return;
    if (lua.newMetatable(key)) |_| {
        inline for (.{ .{ "__index", fieldIndex }, .{ "__newindex", fieldNewIndex } }) |entry| {
            _ = lua.pushString(meta.name);
            if (rows) |table| _ = lua.pushString(table.name) else lua.pushNil();
            lua.pushClosure(zlua.wrap(entry[1]), 2);
            lua.setField(-2, entry[0]);
        }
    } else |_| {}
    lua.setMetatable(-2);
}

/// Today's name of the field the call's second argument says, when that is an
/// old one.
fn fieldToday(lua: *Lua) ?[]const u8 {
    if (lua.typeOf(2) != .string) return null;
    const key = lua.toString(2) catch return null;
    const self = ScriptRuntime.fromState(lua);
    const meta = self.registry.getMetaByName(lua.toString(Lua.upvalueIndex(1)) catch return null) orelse return null;
    const today = if (lua.typeOf(Lua.upvalueIndex(2)) == .string) row: {
        const table = meta.rowTable(lua.toString(Lua.upvalueIndex(2)) catch return null) orelse return null;
        break :row (hearing(lua, RowsDescriptor.field, .{ table, key }) orelse return null).name;
    } else if (hearing(lua, ComponentMeta.field, .{ meta, key })) |field|
        field.name
    else
        (hearing(lua, ComponentMeta.rowTable, .{ meta, key }) orelse return null).name;
    return if (std.mem.eql(u8, today, key)) null else today;
}

fn fieldIndex(lua: *Lua) i32 {
    const today = fieldToday(lua) orelse {
        lua.pushNil();
        return 1;
    };
    _ = lua.pushString(today);
    _ = lua.getTableRaw(1);
    return 1;
}

fn fieldNewIndex(lua: *Lua) i32 {
    if (fieldToday(lua)) |today| _ = lua.pushString(today) else lua.pushValue(2);
    lua.pushValue(3);
    lua.setTableRaw(1);
    return 0;
}

test {
    _ = @import("old_lua_tests.zig");
}
