//! What a script tells a controller (docs/SCRIPTING.md -> "Input"):
//!
//! ```lua
//! zigame.input.rumble("hit")               -- a pattern
//! zigame.input.rumble("hit", 0.5)          -- half of it
//! zigame.input.rumble(0.8, 0.4, 0.3)       -- heavy motor, light motor, seconds
//! zigame.input.rumble{ pattern = "shot", pad = 2 }
//! zigame.input.rumble{ low = 1, seconds = 0.2, left = 0, right = 1 }
//! zigame.input.feel("fire", "buzz", { hertz = 12 })  -- the trigger behind it
//! zigame.input.feel("fire")                -- as the project says again
//! zigame.input.light("#ff3300", 0.3)       -- for a moment
//! zigame.input.light()                     -- the player's own again
//! ```
const std = @import("std");
const zlua = @import("zlua");
const haptics = @import("../runtime/haptics.zig");
const pad_light = @import("../runtime/pad_light.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");
const trigger_feel = @import("../runtime/trigger_feel.zig");
const bindings = @import("bindings.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const raise = bindings.raise;

const what = "zigame.input.rumble";

/// The request the arguments from `first` on make, for `zigame.input.rumble`
/// (`with_pad`: the last positional one is a controller) and for a player's.
pub fn rumble(lua: *Lua, first: i32, with_pad: bool) haptics.Rumble {
    var out = haptics.Rumble{};
    switch (lua.typeOf(first)) {
        .table => readTable(lua, first, &out),
        .string => {
            out.pattern = patternOf(lua, lua.checkString(first));
            if (!lua.isNoneOrNil(first + 1)) out.strength = @floatCast(lua.checkNumber(first + 1));
            if (with_pad and !lua.isNoneOrNil(first + 2)) out.pad = padOf(lua, lua.checkInteger(first + 2));
        },
        else => {
            if (!lua.isNoneOrNil(first)) {
                out.low = @floatCast(lua.checkNumber(first));
                out.high = out.low;
            }
            if (!lua.isNoneOrNil(first + 1)) out.high = @floatCast(lua.checkNumber(first + 1));
            if (!lua.isNoneOrNil(first + 2)) out.seconds = @floatCast(lua.checkNumber(first + 2));
            if (with_pad and !lua.isNoneOrNil(first + 3)) out.pad = padOf(lua, lua.checkInteger(first + 3));
        },
    }
    return out;
}

/// Whether the first argument of a player's own function is that player
/// (`player(2):rumble("hit")`) and not what it takes: `rumble{ low = 1 }`.
pub fn isPlayer(lua: *Lua) bool {
    if (lua.typeOf(1) != .table) return false;
    defer lua.pop(1);
    return lua.getField(1, "rumble") == .function;
}

fn readTable(lua: *Lua, index: i32, out: *haptics.Rumble) void {
    const fields = .{ "low", "high", "seconds", "left", "right", "strength" };
    var said: [fields.len]bool = @splat(false);
    inline for (fields, 0..) |name, place| {
        const kind = lua.getField(index, name);
        if (kind == .number) {
            @field(out, name) = @floatCast(lua.toNumber(-1) catch 0);
            said[place] = true;
        } else if (kind != .nil and kind != .none) raise(lua, what ++ ": " ++ name ++ " is a number", .{});
        lua.pop(1);
    }
    if (lua.getField(index, "pattern") == .string) {
        out.pattern = patternOf(lua, lua.toString(-1) catch "");
    } else if (!said[0] and !said[1] and (said[3] or said[4])) {
        // The triggers alone: the grips stay still.
        out.low = 0;
        out.high = 0;
    } else if (said[0] and !said[1]) {
        out.high = out.low;
    } else if (said[1] and !said[0]) {
        out.low = 0;
    }
    lua.pop(1);
    if (lua.getField(index, "pad") == .number) out.pad = padOf(lua, lua.toInteger(-1) catch 0);
    lua.pop(1);
}

fn padOf(lua: *Lua, number: i64) u8 {
    if (number < 1 or number > haptics.max_pad) raise(lua, what ++ ": {s}", .{haptics.Rumble.Problem.pad_out_of_range.describe()});
    return @intCast(number);
}

/// A script's pattern is one the project or the engine has, or an error that
/// says which there are.
fn patternOf(lua: *Lua, name: []const u8) rumble_patterns.Name {
    const self = ScriptRuntime.fromState(lua);
    if (self.rumble_hook) |hook| if (hook.unknown) |unknown| {
        var buffer: [512]u8 = undefined;
        // An error of Lua's has room for so many letters.
        if (unknown(hook.ctx, name, &buffer)) |wrong| raise(lua, what ++ ": {s}", .{wrong[0..@min(wrong.len, 220)]});
    };
    return rumble_patterns.Name.of(name) orelse raise(lua, what ++ ": \"{s}\" is no name of a pattern", .{name});
}

/// `zigame.input.<name>`, and `zigame.input.player(n).<name>` for that player.
pub const functions = .{ .{ "feel", luaFeel }, .{ "light", luaLight } };

/// `zigame.input.feel(action [, kind [, numbers]])`: how the trigger behind an
/// action feels from now on, in place of what the project says of it; no kind
/// is as the project says.
fn luaFeel(lua: *Lua) i32 {
    const said = "zigame.input.feel";
    bindings.refuseReadOnly(lua, said);
    const first: i32 = if (isPlayer(lua)) 2 else 1;
    const action = lua.checkString(first);
    var feel: ?trigger_feel.Feel = null;
    if (!lua.isNoneOrNil(first + 1)) {
        var wanted: trigger_feel.Feel = .{};
        wanted.kind = std.meta.stringToEnum(trigger_feel.Kind, lua.checkString(first + 1)) orelse raise(lua, said ++ ": " ++ trigger_feel.kinds, .{});
        if (!lua.isNoneOrNil(first + 2)) {
            lua.checkType(first + 2, .table);
            inline for (.{ "from", "to", "strength", "hertz" }) |name| {
                const kind = lua.getField(first + 2, name);
                if (kind == .number) @field(wanted, name) = @floatCast(lua.toNumber(-1) catch 0) else if (kind != .nil) raise(lua, said ++ ": " ++ name ++ " is a number", .{});
                lua.pop(1);
            }
        }
        if (!wanted.isWhole()) raise(lua, said ++ ": " ++ trigger_feel.numbers, .{});
        feel = wanted;
    }
    const self = ScriptRuntime.fromState(lua);
    const hook = self.pad_hook orelse return 0;
    if (hook.feel(hook.ctx, bindings.upvalueSlot(lua), action, feel)) |wrong| raise(lua, said ++ ": \"{s}\": {s}", .{ action[0..@min(action.len, 64)], wrong });
    return 0;
}

/// `zigame.input.light([color [, seconds]])`: the controller's light in this
/// colour, for a moment or until it is told otherwise; no colour is the
/// player's own again.
fn luaLight(lua: *Lua) i32 {
    const said = "zigame.input.light";
    bindings.refuseReadOnly(lua, said);
    const first: i32 = if (isPlayer(lua)) 2 else 1;
    var ask: pad_light.Ask = .{};
    if (!lua.isNoneOrNil(first)) {
        ask.color = pad_light.parse(lua.checkString(first)) orelse raise(lua, said ++ ": a colour is #rrggbb", .{});
        if (!lua.isNoneOrNil(first + 1)) ask.seconds = @floatCast(lua.checkNumber(first + 1));
    }
    if (!ask.isWhole()) raise(lua, said ++ ": seconds is 0 to {d}", .{pad_light.max_seconds});
    const self = ScriptRuntime.fromState(lua);
    const hook = self.pad_hook orelse return 0;
    hook.light(hook.ctx, if (self.current) |instance| instance.entity else null, bindings.upvalueSlot(lua), ask);
    return 0;
}
