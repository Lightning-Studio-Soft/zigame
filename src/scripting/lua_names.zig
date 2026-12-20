//! **Every name a script can reach**, for the engine's public surface
//! (`surface/surface.zig`): the sandbox's globals, `zigame` and its tables, and
//! the methods of an entity and of a timer's handle. Read from the runtime's
//! own tables, so a binding that is not installed is not listed.
const std = @import("std");
const zlua = @import("zlua");
const runtime_mod = @import("runtime.zig");

const ScriptRuntime = runtime_mod.ScriptRuntime;
const Writer = std.Io.Writer;

/// How deep a table in a table is followed (`zigame.physics.joints`…).
const max_depth = 6;

/// One `lua <name>\ttype=<type>` line for each, in no order.
pub fn write(runtime: *ScriptRuntime, writer: *Writer) Writer.Error!void {
    const lua = runtime.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    runtime.pushRef(runtime.base_ref);
    try writeTable(lua, writer, "", max_depth);
    lua.setTop(top);
    runtime.pushRef(runtime.entity_methods_ref);
    try writeTable(lua, writer, "entity:", 1);
    lua.setTop(top);
    runtime.pushRef(runtime.handle_meta_ref);
    _ = lua.getField(-1, "__index");
    try writeTable(lua, writer, "handle:", 1);
}

/// The string keys of the table on top of the stack, and those of the tables
/// under them. Leaves the stack as it was.
fn writeTable(lua: *zlua.Lua, writer: *Writer, prefix: []const u8, depth: usize) Writer.Error!void {
    if (depth == 0 or lua.typeOf(-1) != .table) return;
    const top = lua.getTop();
    defer lua.setTop(top);
    // The API's tables are read-only proxies: an empty table whose
    // metatable's `__index` holds the names.
    if (lua.getMetatable(-1)) |_| {
        if (lua.getField(-1, "__index") != .table) lua.setTop(top);
    } else |_| {}
    const table = lua.getTop();
    lua.pushNil();
    while (lua.next(table)) {
        defer lua.setTop(table + 1);
        // `toString` turns a number into a string in place, which `next` cannot follow.
        if (lua.typeOf(-2) != .string) continue;
        const key = lua.toString(-2) catch continue;
        const kind = lua.typeOf(-1);
        var buffer: [256]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "{s}{s}", .{ prefix, key }) catch continue;
        try writer.print("lua {s}\ttype={s}\n", .{ name, @tagName(kind) });
        if (kind != .table) continue;
        var child_buffer: [256]u8 = undefined;
        const child = std.fmt.bufPrint(&child_buffer, "{s}.", .{name}) catch continue;
        try writeTable(lua, writer, child, depth - 1);
    }
}
