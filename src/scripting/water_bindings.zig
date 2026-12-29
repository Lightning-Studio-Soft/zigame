//! `zigame.water.*` (docs/RENDERING.md → "How high it is"): how high the water is at
//! a place, how deep that place lies in it, and where it goes. The surface is the one
//! that is drawn and that a `Buoyancy` floats things on: `water/surface.zig`.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const ScriptRuntime = @import("runtime.zig").ScriptRuntime;

const Lua = zlua.Lua;
const Entity = core.ecs.Entity;
const surface = core.water.surface;
const what = "zigame.water";

/// Put the functions on the table at the top of the stack.
pub fn install(lua: *Lua) void {
    bindings.setFn(lua, "height", height);
    bindings.setFn(lua, "depth", depth);
    bindings.setFn(lua, "at", at);
}

fn now(owner: *const ScriptRuntime) f32 {
    return if (owner.time_hook) |hook| @floatCast(hook.elapsed(hook.ctx)) else 0;
}

fn onlyArg(lua: *Lua, index: i32) ?Entity {
    return if (lua.isNoneOrNil(index)) null else bindings.entityArg(lua, index);
}

/// `zigame.water.height(x, z [, entity])` — how high the surface of the highest water
/// there is, or of that one; nil where none is.
fn height(lua: *Lua) i32 {
    const x: f32 = @floatCast(lua.checkNumber(1));
    const z: f32 = @floatCast(lua.checkNumber(2));
    if (!std.math.isFinite(x + z)) bindings.raise(lua, "{s}: needs finite numbers", .{what});
    const owner = ScriptRuntime.fromState(lua);
    const here = surface.highest(owner.world, x, z, onlyArg(lua, 3), now(owner)) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushNumber(here.height);
    return 1;
}

/// The water its first argument, a place, is in.
fn found(lua: *Lua) ?surface.Here {
    const place = bindings.finiteVec3Arg(lua, 1, what);
    const owner = ScriptRuntime.fromState(lua);
    return surface.holding(owner.world, .{ place[0], place[1], place[2] }, onlyArg(lua, 2), now(owner));
}

/// `zigame.water.depth(place [, entity])` — metres of water over the place, 0 in the dry.
fn depth(lua: *Lua) i32 {
    lua.pushNumber(if (found(lua)) |here| here.depth else 0);
    return 1;
}

/// `zigame.water.at(place [, entity])` — the water the place is in, as
/// `{ entity =, height =, depth =, normal =, current = }`; nil in the dry.
fn at(lua: *Lua) i32 {
    const here = found(lua) orelse {
        lua.pushNil();
        return 1;
    };
    lua.newTable();
    bindings.pushEntityHandle(ScriptRuntime.fromState(lua), lua, here.entity);
    lua.setField(-2, "entity");
    lua.pushNumber(here.height);
    lua.setField(-2, "height");
    lua.pushNumber(here.depth);
    lua.setField(-2, "depth");
    bindings.pushVec3(lua, .{ here.normal[0], here.normal[1], here.normal[2], 0 });
    lua.setField(-2, "normal");
    bindings.pushVec3(lua, .{ here.current[0], here.current[1], here.current[2], 0 });
    lua.setField(-2, "current");
    return 1;
}

test {
    _ = @import("water_bindings_tests.zig");
}
