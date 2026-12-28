//! **A component's rows from a Lua table** (docs/SCRIPTING.md → "Rows"):
//! `entity:set("Reactions", { reactions = { … } })`, the shape the scene file
//! has and the one `entity:get` answers. The Lua list is made the JSON list
//! that file would hold and goes through the file's own check
//! (`serialization.applyComponentJsonDiag`): what a scene refuses a script
//! cannot write either, and the words are the same, rows counted from 1 as
//! Lua counts them.
//!
//! **Raw reads only.** Nothing here runs script code or allocates in Lua: no
//! error jumps past the arena, no string moves while it is held, and the
//! table's metamethods stay out of it.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");

const Allocator = std.mem.Allocator;
const ComponentMeta = core.ecs.ComponentMeta;
const FieldDescriptor = core.ecs.FieldDescriptor;
const Lua = zlua.Lua;
const RowsDescriptor = core.ecs.RowsDescriptor;
const Value = std.json.Value;
const field_access = core.ecs.field_access;
const serialization = core.serialization;

/// Lua stack slots `apply` needs: ask for them before the call.
pub const stack_slots: i32 = 8;

pub const Error = error{
    /// `diag` says why; the component is as it was.
    Refused,
    OutOfMemory,
};

/// Replace every row of `meta`'s `table` in the component at `ptr` with the
/// list at `index`. All or nothing.
pub fn apply(
    allocator: Allocator,
    lua: *Lua,
    meta: *const ComponentMeta,
    table: *const RowsDescriptor,
    ptr: [*]u8,
    index: i32,
    diag: *serialization.Diag,
) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    diag.first_row = 1;
    const list = lua.absIndex(index);
    const count = try countRows(lua, meta, table, list, diag);
    var rows: std.json.Array = .init(arena);
    try rows.ensureTotalCapacity(count);
    for (1..count + 1) |position| {
        defer lua.pop(1);
        const kind = lua.getIndexRaw(list, @intCast(position));
        if (table.numbers) {
            if (kind != .number) {
                diag.set("{s}.{s}[{d}] must be a number", .{ meta.name, table.name, position });
                return error.Refused;
            }
            rows.appendAssumeCapacity(try valueOf(arena, lua, table, &table.fields[0]));
            continue;
        }
        if (kind != .table) {
            diag.set("{s}.{s}[{d}] must be a table of that row's fields", .{ meta.name, table.name, position });
            return error.Refused;
        }
        rows.appendAssumeCapacity(try rowOf(arena, lua, meta, table, position, diag));
    }
    var fields: std.json.ObjectMap = .empty;
    try fields.put(arena, table.name, .{ .array = rows });
    serialization.applyComponentJsonDiag(meta, ptr, .{ .object = fields }, diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Refused,
    };
}

/// How many rows the value at `list` has, when it is a list: keys 1 to n and
/// no other. One row written where the list belongs (`{ name = "pause" }`) is
/// the usual slip, so the message shows the shape.
fn countRows(lua: *Lua, meta: *const ComponentMeta, table: *const RowsDescriptor, list: i32, diag: *serialization.Diag) Error!usize {
    if (lua.typeOf(list) != .table) {
        diag.set("{s}.{s} must be a list of rows: {{ {{ … }}, {{ … }} }}", .{ meta.name, table.name });
        return error.Refused;
    }
    const count: usize = @intCast(lua.lenRaw(list));
    if (count > table.capacity) {
        diag.set("{s}.{s} holds at most {d} rows (got {d})", .{ meta.name, table.name, table.capacity, count });
        return error.Refused;
    }
    var keys: usize = 0;
    lua.pushNil();
    while (lua.next(list)) {
        lua.pop(1);
        keys += 1;
        if (lua.isInteger(-1)) {
            const position = lua.toInteger(-1) catch 0;
            if (position >= 1 and position <= count) continue;
        }
        lua.pop(1);
        keys = std.math.maxInt(usize);
        break;
    }
    if (keys != count) {
        diag.set("{s}.{s} must be a list of rows with no gaps and no other keys: {{ {{ … }}, {{ … }} }}", .{ meta.name, table.name });
        return error.Refused;
    }
    return count;
}

/// The row at the top of the stack as the JSON object a scene file holds.
fn rowOf(arena: Allocator, lua: *Lua, meta: *const ComponentMeta, table: *const RowsDescriptor, position: usize, diag: *serialization.Diag) Error!Value {
    const row = lua.getTop();
    var object: std.json.ObjectMap = .empty;
    lua.pushNil();
    while (lua.next(row)) {
        if (lua.typeOf(-2) != .string) {
            lua.pop(2);
            diag.set("{s}.{s}[{d}]: a row's keys are its field names", .{ meta.name, table.name, position });
            return error.Refused;
        }
        const name = lua.toString(-2) catch "";
        const descriptor = serialization.rowField(table, name) orelse {
            // The check refuses the row for this name, in its own words. What
            // else is in the table, and that may be a great deal, is not read.
            lua.pop(2);
            object.clearRetainingCapacity();
            try object.put(arena, name, .null);
            return .{ .object = object };
        };
        const value = valueOf(arena, lua, table, descriptor) catch |err| {
            lua.pop(2);
            return err;
        };
        lua.pop(1);
        object.put(arena, name, value) catch |err| {
            lua.pop(1);
            return err;
        };
    }
    return .{ .object = object };
}

/// The value at the top of the stack as JSON. One no scene file could hold is
/// passed on as a value the field's check refuses, so the words are its own.
fn valueOf(arena: Allocator, lua: *Lua, table: *const RowsDescriptor, descriptor: *const FieldDescriptor) error{OutOfMemory}!Value {
    const refused: Value = if (descriptor.field_type == .entity) .{ .bool = false } else .null;
    return switch (lua.typeOf(-1)) {
        .boolean => .{ .bool = lua.toBoolean(-1) },
        .number => if (lua.isInteger(-1)) .{ .integer = lua.toInteger(-1) catch 0 } else .{ .float = lua.toNumber(-1) catch 0 },
        .string => .{ .string = lua.toString(-1) catch "" },
        .table => switch (descriptor.field_type) {
            .vec2, .vec3, .vec4, .color => try vectorOf(arena, lua, table, descriptor),
            .entity => if (handleId(lua)) |id| .{ .integer = id } else refused,
            else => refused,
        },
        else => refused,
    };
}

/// A vector table at the top of the stack: `{ x =, y = }`, `{ 1, 2 }`, a
/// colour's `{ r =, g = }` too, in the order `entity:set` prefers them. A lane
/// it leaves out is the row's default.
fn vectorOf(arena: Allocator, lua: *Lua, table: *const RowsDescriptor, descriptor: *const FieldDescriptor) error{OutOfMemory}!Value {
    const lanes = descriptor.field_type.lanes();
    var named: [4]?f64 = @splat(null);
    var tinted: [4]?f64 = @splat(null);
    var listed: [4]?f64 = @splat(null);
    const vector = lua.getTop();
    lua.pushNil();
    while (lua.next(vector)) {
        defer lua.pop(1);
        if (lua.typeOf(-1) != .number) continue;
        const number = lua.toNumber(-1) catch continue;
        if (lua.isInteger(-2)) {
            const lane = lua.toInteger(-2) catch continue;
            if (lane >= 1 and lane <= lanes) listed[@intCast(lane - 1)] = number;
        } else if (lua.typeOf(-2) == .string) {
            const name = lua.toString(-2) catch continue;
            if (name.len != 1) continue;
            if (std.mem.indexOfScalar(u8, "xyzw"[0..lanes], name[0])) |lane| named[lane] = number;
            if (std.mem.indexOfScalar(u8, "rgba"[0..lanes], name[0])) |lane| tinted[lane] = number;
        }
    }
    const defaults: [4]f32 = if (table.default_row.len == table.stride) field_access.readLanes(table.default_row.ptr, descriptor) else @splat(0);
    var out: std.json.Array = .init(arena);
    try out.ensureTotalCapacity(lanes);
    for (0..lanes) |lane| {
        const colour = if (descriptor.field_type == .color) tinted[lane] else null;
        out.appendAssumeCapacity(.{ .float = named[lane] orelse colour orelse listed[lane] orelse defaults[lane] });
    }
    return .{ .array = out };
}

/// The `id` of the entity handle at the top of the stack, or null.
fn handleId(lua: *Lua) ?i64 {
    const handle = lua.getTop();
    lua.pushNil();
    while (lua.next(handle)) {
        const is_id = lua.typeOf(-2) == .string and std.mem.eql(u8, lua.toString(-2) catch "", "id") and lua.isInteger(-1);
        const id = if (is_id) lua.toInteger(-1) catch 0 else 0;
        lua.pop(1);
        if (is_id) {
            lua.pop(1);
            return id;
        }
    }
    return null;
}

test {
    _ = @import("row_tables_tests.zig");
}
