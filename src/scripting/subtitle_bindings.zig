//! `zigame.subtitles` (docs/SCRIPTING.md → "Subtitles"): a line of words on the
//! screen that belongs to no recording.
//!
//! ```lua
//! zigame.subtitles.say("The gate is open.", { speaker = "Mira", from = self })
//! zigame.subtitles.say("@intro_2", { seconds = 3 })
//! zigame.subtitles.say("[a door slams]", { from = { 4, 0, -12 } })
//! zigame.subtitles.clear()
//! ```
//!
//! A sound with words in `subtitles.json` needs none of it. Nothing is
//! answered: what a player reads is theirs, and the game must be the same for
//! one who turned them off.
const std = @import("std");
const zlua = @import("zlua");
const bindings = @import("bindings.zig");
const runtime_mod = @import("runtime.zig");
const subtitles = @import("../runtime/subtitles.zig");
const file = @import("../project/subtitles.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const raise = bindings.raise;

/// The functions of `zigame.subtitles`.
pub const functions = .{ .{ "say", luaSay }, .{ "clear", luaClear } };

const what = "zigame.subtitles.say";

fn luaSay(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, what);
    var line: subtitles.Said = .{ .text = lua.checkString(1) };
    if (line.text.len > file.max_text) raise(lua, what ++ ": a line has up to {d} letters: say the rest after it", .{file.max_text});
    // Lua keeps a field's string while its table does.
    var name: [file.max_name]u8 = undefined;
    if (!lua.isNoneOrNil(2)) {
        lua.checkType(2, .table);
        switch (lua.getField(2, "speaker")) {
            .nil => {},
            .string => {
                const text = lua.toString(-1) catch "";
                if (text.len > name.len) raise(lua, what ++ ": speaker is a name of up to {d} letters", .{name.len});
                @memcpy(name[0..text.len], text);
                line.speaker = name[0..text.len];
            },
            else => raise(lua, what ++ ": speaker is a name", .{}),
        }
        lua.pop(1);
        switch (lua.getField(2, "seconds")) {
            .nil => {},
            .number => line.seconds = @floatCast(lua.toNumber(-1) catch 0),
            else => raise(lua, what ++ ": seconds is a number", .{}),
        }
        lua.pop(1);
        if (!(line.seconds >= 0 and line.seconds <= file.max_seconds)) raise(lua, what ++ ": seconds is 0 to {d}, and 0 goes by how long it takes to read", .{file.max_seconds});
        line.from = fromOf(lua);
    }
    const self = ScriptRuntime.fromState(lua);
    const hook = self.subtitle_hook orelse return 0;
    hook.say(hook.ctx, line);
    return 0;
}

/// Where it comes from: an entity, or a point of the world.
fn fromOf(lua: *Lua) subtitles.From {
    defer lua.pop(1);
    switch (lua.getField(2, "from")) {
        .nil => return .nowhere,
        .number => return .{ .entity = bindings.entityArg(lua, -1) },
        .table => {
            const is_entity = lua.getField(-1, "id") == .number;
            lua.pop(1);
            if (is_entity) return .{ .entity = bindings.entityArg(lua, -1) };
            const point = bindings.vec3Arg(lua, -1);
            for (0..3) |lane| if (!std.math.isFinite(([4]f32{ point[0], point[1], point[2], 0 })[lane])) raise(lua, what ++ ": from is a point of the world", .{});
            return .{ .at = .{ point[0], point[1], point[2] } };
        },
        else => raise(lua, what ++ ": from is an entity or a point ({{x, y, z}})", .{}),
    }
}

fn luaClear(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.subtitles.clear");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.subtitle_hook orelse return 0;
    hook.clear(hook.ctx);
    return 0;
}
