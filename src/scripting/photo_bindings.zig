//! A script requests a frame. Only the host knows where a picture can go.
const std = @import("std");
const Lua = @import("zlua").Lua;
const bindings = @import("bindings.zig");
const Runtime = @import("runtime.zig").ScriptRuntime;

/// Zero on both axes means the game's viewport at the time of the request.
pub const Request = struct {
    width: u32 = 0,
    height: u32 = 0,
    screens: bool = false,
    pointer: bool = false,
    /// Off: the game only shows it. No file, and no wait before the next.
    save: bool = true,
};

/// Null request opens the album. A non-null answer explains a refusal.
pub const Hook = struct {
    ctx: *anyopaque,
    request: *const fn (*anyopaque, ?Request) ?[]const u8,
};

/// Install on the same read-only proxy as the other game services.
pub fn install(lua: *Lua) void {
    bindings.setFn(lua, "take", take);
    bindings.setFn(lua, "open_folder", openFolder);
}

fn refuse(lua: *Lua, why: []const u8) i32 {
    lua.pushBoolean(false);
    _ = lua.pushString(why);
    return 2;
}

fn send(lua: *Lua, request: ?Request) i32 {
    const runtime = Runtime.fromState(lua);
    const hook = runtime.photo_hook orelse return refuse(lua, "No game is running");
    if (runtime.current == null or runtime.read_only or runtime.writing_calls != null)
        return refuse(lua, "Only a game script can take or open photos");
    if (hook.request(hook.ctx, request)) |why| return refuse(lua, why);
    lua.pushBoolean(true);
    return 1;
}

fn openFolder(lua: *Lua) i32 {
    if (lua.getTop() != 0) return refuse(lua, "open_folder takes no arguments");
    return send(lua, null);
}

fn take(lua: *Lua) i32 {
    var request = Request{};
    if (lua.getTop() == 0 or (lua.getTop() == 1 and lua.typeOf(1) == .nil)) return send(lua, request);
    const invalid = "Expected only width, height, screens, pointer and save";
    if (lua.getTop() != 1 or lua.typeOf(1) != .table) return refuse(lua, invalid);
    lua.pushNil();
    while (lua.next(1)) {
        if (lua.typeOf(-2) != .string) return refuse(lua, invalid);
        const key = lua.toString(-2) catch return refuse(lua, invalid);
        if (std.mem.eql(u8, key, "width") or std.mem.eql(u8, key, "height")) {
            const bad_size = "Use a width and height from 1 to 4096";
            if (lua.typeOf(-1) != .number) return refuse(lua, bad_size);
            const side = lua.toInteger(-1) catch return refuse(lua, bad_size);
            if (side < 1 or side > 4096) return refuse(lua, bad_size);
            if (key[0] == 'w') request.width = @intCast(side) else request.height = @intCast(side);
        } else if (std.mem.eql(u8, key, "screens") or std.mem.eql(u8, key, "pointer") or std.mem.eql(u8, key, "save")) {
            if (lua.typeOf(-1) != .boolean) return refuse(lua, "screens, pointer and save must be booleans");
            const on = lua.toBoolean(-1);
            if (key[0] == 'p') request.pointer = on else if (key[1] == 'c') request.screens = on else request.save = on;
        } else return refuse(lua, invalid);
        lua.pop(1);
    }
    if ((request.width == 0) != (request.height == 0)) return refuse(lua, "Give both width and height");
    return send(lua, request);
}

/// The preview is available before the worker finishes the file.
pub fn deliver(runtime: *Runtime, request: Request, file: ?[]const u8, texture: []const u8, failure: ?[]const u8) void {
    const event = if (file == null and failure == null) "photo_ready" else "photo";
    if (!runtime.hasListener(event)) return;
    const lua = runtime.lua;
    lua.createTable(0, 4);
    if (failure) |why| {
        _ = lua.pushString(why);
        lua.setField(-2, "error");
    } else {
        if (file) |name| {
            _ = lua.pushString(name);
            lua.setField(-2, "file");
        }
        if (texture.len != 0) {
            _ = lua.pushString(texture);
            lua.setField(-2, "texture");
        }
        lua.pushInteger(request.width);
        lua.setField(-2, "width");
        lua.pushInteger(request.height);
        lua.setField(-2, "height");
    }
    const payload = runtime.takeRef();
    runtime.queueEvent(event, payload) catch runtime.dropRef(payload);
}
