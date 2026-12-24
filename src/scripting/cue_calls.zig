//! **Cues in Lua** (docs/SCRIPTING.md → "Playing over the network",
//! docs/NETWORKING.md → "Cues"): `zigame.cue(name, …)` plays one, and the
//! `cue` event says that one was played at this machine.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const Entity = core.ecs.Entity;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Vec = core.math.Vec;

/// What a script asks for.
pub const Asked = struct {
    name: []const u8,
    entity: ?Entity = null,
    at: ?Vec = null,
    normal: ?Vec = null,
    seed: ?u32 = null,
    scale: f32 = 1,
    to: u8 = 0,
};

pub const Answer = union(enum) {
    /// The cue's number, from 1.
    number: u32,
    refused: []const u8,
};

/// What `zigame.cue` calls (`ops/cue_ops.zig`).
pub const Hook = struct {
    ctx: *anyopaque,
    play: *const fn (ctx: *anyopaque, asked: Asked) Answer,
};

/// A cue as it was played here, for the `cue` event.
pub const Told = struct {
    name: []const u8,
    entity: ?Entity,
    at: Vec,
    normal: ?Vec,
    seed: u32,
    scale: f32,
};

/// `zigame.cue(name [, entity or {at =, entity =, normal =, seed =, scale =, to =}])`
/// -> the cue's number, or nil and why not.
pub fn luaCue(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.cue");
    const self = ScriptRuntime.fromState(lua);
    var asked = Asked{ .name = lua.checkString(1) };
    if (!lua.isNoneOrNil(2)) {
        if (lua.typeOf(2) == .number or isEntity(lua, 2)) {
            asked.entity = bindings.entityArg(lua, 2);
        } else {
            lua.checkType(2, .table);
            readOptions(lua, &asked);
        }
    }
    // About nobody and at no place: about the one whose script this is.
    if (asked.entity == null and asked.at == null) {
        if (self.current) |instance| asked.entity = instance.entity;
    }
    const hook = self.cue_hook orelse {
        lua.pushNil();
        _ = lua.pushString("nothing plays cues here");
        return 2;
    };
    switch (hook.play(hook.ctx, asked)) {
        .number => |number| {
            lua.pushInteger(number);
            return 1;
        },
        .refused => |reason| {
            lua.pushNil();
            _ = lua.pushString(reason);
            return 2;
        },
    }
}

/// An entity's handle, and not a table of options.
fn isEntity(lua: *Lua, index: i32) bool {
    if (lua.typeOf(index) != .table) return false;
    _ = lua.pushString("id");
    defer lua.pop(1);
    return lua.getTableRaw(index) == .number;
}

/// Every option by its name: one that is none of them is a mistake to be told,
/// not one to play a cue without.
fn readOptions(lua: *Lua, asked: *Asked) void {
    lua.pushNil();
    while (lua.next(2)) {
        if (lua.typeOf(-2) != .string) bindings.raise(lua, "zigame.cue: the options are {{at =, entity =, normal =, seed =, scale =, to =}}", .{});
        const key = lua.toString(-2) catch unreachable;
        const value = lua.getTop();
        if (std.mem.eql(u8, key, "entity")) {
            asked.entity = bindings.entityArg(lua, value);
        } else if (std.mem.eql(u8, key, "at")) {
            asked.at = vectorOption(lua, "at", value);
        } else if (std.mem.eql(u8, key, "normal")) {
            asked.normal = vectorOption(lua, "normal", value);
        } else if (std.mem.eql(u8, key, "seed")) {
            const seed = numberOption(lua, "seed", value);
            asked.seed = @truncate(@as(u64, @bitCast(bindings.intPart(seed) orelse 0)));
        } else if (std.mem.eql(u8, key, "scale")) {
            asked.scale = @floatCast(numberOption(lua, "scale", value));
        } else if (std.mem.eql(u8, key, "to")) {
            const slot = bindings.intPart(numberOption(lua, "to", value)) orelse -1;
            asked.to = std.math.cast(u8, slot) orelse bindings.raise(lua, "zigame.cue: to is a player's slot", .{});
        } else bindings.raise(lua, "zigame.cue has no option \"{s}\" (at, entity, normal, seed, scale, to)", .{key});
        lua.pop(1);
    }
}

fn vectorOption(lua: *Lua, name: []const u8, index: i32) Vec {
    if (lua.typeOf(index) != .table) bindings.raise(lua, "zigame.cue: {s} is a table like {{x = 0, y = 1, z = 0}}", .{name});
    return bindings.vec3Arg(lua, index);
}

fn numberOption(lua: *Lua, name: []const u8, index: i32) f64 {
    if (lua.typeOf(index) != .number) bindings.raise(lua, "zigame.cue: {s} is a number", .{name});
    return lua.toNumber(index) catch 0;
}

/// Tell the scripts of this machine that a cue was played here: what shakes a
/// camera or a controller when something blows up near the player.
pub fn queueShown(self: *ScriptRuntime, told: *const Told) void {
    if (!self.hasListener("cue")) return;
    const payload_ref = bindings.payloadOf(self, told, pushTold) orelse return;
    // Untraced: a cue has a row of its own, with its name.
    self.queueUntraced("cue", payload_ref) catch self.dropRef(payload_ref);
}

fn pushTold(lua: *Lua, told: *const Told) void {
    lua.createTable(0, 6);
    _ = lua.pushString(told.name);
    lua.setField(-2, "name");
    if (told.entity) |entity| {
        bindings.pushEntityHandle(ScriptRuntime.fromState(lua), lua, entity);
        lua.setField(-2, "entity");
    }
    bindings.pushVec3(lua, told.at);
    lua.setField(-2, "at");
    if (told.normal) |normal| {
        bindings.pushVec3(lua, normal);
        lua.setField(-2, "normal");
    }
    lua.pushInteger(told.seed);
    lua.setField(-2, "seed");
    lua.pushNumber(told.scale);
    lua.setField(-2, "scale");
}

test {
    _ = @import("cue_calls_tests.zig");
}
