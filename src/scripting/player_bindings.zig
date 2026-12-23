//! **`zigame.player.*`**: a player's own controls and options from a script
//! (docs/CONTROLS.md → "From a script"). The engine's own pages and the
//! `player_settings` op need none of it; a game that draws a page of its own,
//! or shows something only to those who asked for it, does.
//!
//! What an option answers follows the rule of `zigame.input.controllers`: a
//! recording holds it, and a match that computes the same on every machine is
//! told the game's own value, so no script plays differently for it.
const std = @import("std");
const zlua = @import("zlua");
const bindings = @import("bindings.zig");
const control_listen = @import("../runtime/control_listen.zig");
const control_rows = @import("../runtime/control_rows.zig");
const player_options = @import("../runtime/player_options.zig");
const player_settings = @import("../runtime/player_settings.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const Option = player_options.Option;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const raise = bindings.raise;

/// Push the `zigame.player` table.
pub fn push(lua: *Lua) void {
    lua.newTable();
    bindings.setFn(lua, "option", option);
    bindings.setFn(lua, "options", options);
    bindings.setFn(lua, "controls", controls);
    bindings.setFn(lua, "listen", listen);
    bindings.setFn(lua, "reset", reset);
    bindings.setFn(lua, "read_aloud", readAloud);
    bindings.pushReadOnlyProxy(lua);
}

/// `zigame.player.option(name [, value [, player]])` — what a player chose:
/// true or false, a number, or a word; with `value`, that from now on. A name
/// there is none of, and a value it cannot be, are script errors.
fn option(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    const which = player_options.named(name) orelse
        raise(lua, "zigame.player.option: there is no option \"{s}\" (docs/CONTROLS.md lists them)", .{name});
    const player = playerArgument(lua, 3, "option");
    const hook = self.player_hook;
    if (!lua.isNoneOrNil(2)) {
        bindings.refuseReadOnly(lua, "zigame.player.option");
        const value = valueArgument(lua, 2, which) orelse {
            var buffer: [128]u8 = undefined;
            raise(lua, "zigame.player.option: {s} is {s}", .{ name, player_options.describe(which, &buffer) });
        };
        if (hook) |found| found.setOption(found.ctx, player, which, value);
    }
    pushValue(lua, which, if (hook) |found| found.option(found.ctx, player, which) else which.info().default);
    return 1;
}

/// `zigame.input.device([player])` — what they pressed last: `"keyboard"`,
/// `"xbox"`, `"playstation"`, `"nintendo"`, `"deck"` or `"touch"`; what
/// `{action:jump}` in a text is drawn for.
pub fn device(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const player = if (lua.isNoneOrNil(1)) 1 else playerNumber(lua, lua.checkInteger(1), "device");
    _ = lua.pushString(if (self.player_hook) |hook| hook.device(hook.ctx, player) else "keyboard");
    return 1;
}

/// `zigame.player.options([player])` — every option's name and value.
fn options(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const player = playerArgument(lua, 1, "options");
    lua.createTable(0, player_options.count);
    for (&player_options.table) |*info| {
        pushValue(lua, info.option, if (self.player_hook) |hook| hook.option(hook.ctx, player, info.option) else info.default);
        setField(lua, info.name);
    }
    return 1;
}

/// `zigame.player.controls([wanted])` — the rows of the controls page, each
/// `{ name, actions, keyboard, pad, changed, once, clash }`. `change` is what
/// the `player_settings` tool takes: `{ control = "Jump", input = "K", way =
/// "swap" }`, `once`, `reset`, `player`, `slot`, `device`. One that is refused
/// changes nothing and answers nil and why.
fn controls(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    // Everything that can raise comes before the memory is taken.
    const asked = changeArgument(lua);
    if (asked.changes()) bindings.refuseReadOnly(lua, "zigame.player.controls");
    const hook = self.player_hook orelse {
        lua.newTable();
        return 1;
    };
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    var answer: Answer = .{ .rows = null };
    answer.rows = hook.controls(hook.ctx, arena.allocator(), &asked, &answer.refused);
    // Lua that runs out of memory jumps out of the call it is in: out of this
    // one, and the arena would stay behind.
    const before = lua.getTop();
    lua.pushFunction(zlua.wrap(pushAnswer));
    lua.pushLightUserdata(&answer);
    const pushed = lua.protectedCall(.{ .args = 1, .results = zlua.mult_return });
    arena.deinit();
    pushed catch lua.raiseError();
    return lua.getTop() - before;
}

/// What `controls` was told, until it is Lua's.
const Answer = struct {
    /// Null for a change that was refused, with why.
    rows: ?[]const control_rows.View,
    refused: []const u8 = "",
};

/// The `Answer` it is given, as `controls` returns it.
fn pushAnswer(lua: *Lua) i32 {
    const answer: *const Answer = @ptrCast(@alignCast(lua.toPointer(1) orelse return 0));
    const rows = answer.rows orelse {
        lua.pushNil();
        _ = lua.pushString(answer.refused);
        return 2;
    };
    lua.createTable(@intCast(rows.len), 0);
    for (rows, 1..) |*row, number| {
        lua.createTable(0, 8);
        _ = lua.pushString(row.name);
        lua.setField(-2, "name");
        pushList(lua, row.actions);
        lua.setField(-2, "actions");
        pushList(lua, row.keyboard);
        lua.setField(-2, "keyboard");
        pushList(lua, row.pad);
        lua.setField(-2, "pad");
        pushList(lua, row.one_hand);
        lua.setField(-2, "one_hand");
        lua.pushBoolean(row.changed);
        lua.setField(-2, "changed");
        lua.pushBoolean(row.once);
        lua.setField(-2, "once");
        if (row.clash.len == 0) lua.pushNil() else _ = lua.pushString(row.clash);
        lua.setField(-2, "clash");
        lua.setIndexRaw(-2, @intCast(number));
    }
    return 1;
}

/// `zigame.player.listen(device [, player])` — the next thing they press on the
/// `"keyboard"` (the mouse too) or the `"pad"`, for a page that changes a
/// control. Asked every frame: nil while it waits, then once the input as
/// `controls` takes it, or false when they gave up.
fn listen(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    const on = std.meta.stringToEnum(player_settings.Device, name) orelse
        raise(lua, "zigame.player.listen: \"{s}\" is not \"keyboard\" or \"pad\"", .{name});
    const player = playerArgument(lua, 2, "listen");
    const answer: control_listen.Answer = if (self.player_hook) |hook| hook.listen(hook.ctx, player, on) else .cancelled;
    switch (answer) {
        .waiting => lua.pushNil(),
        .cancelled => lua.pushBoolean(false),
        .heard => |*binding| {
            var buffer: [player_settings.max_input_text]u8 = undefined;
            _ = lua.pushString(player_settings.inputText(binding, &buffer));
        },
    }
    return 1;
}

/// `zigame.player.reset([what [, player]])` — back to the game as it is:
/// `"controls"`, `"options"` or both.
fn reset(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    bindings.refuseReadOnly(lua, "zigame.player.reset");
    const what = if (lua.isNoneOrNil(1)) "all" else lua.checkString(1);
    const everything = std.mem.eql(u8, what, "all");
    const only_controls = std.mem.eql(u8, what, "controls");
    if (!everything and !only_controls and !std.mem.eql(u8, what, "options")) {
        raise(lua, "zigame.player.reset: \"{s}\" is not \"controls\", \"options\" or \"all\"", .{what});
    }
    const player = playerArgument(lua, 2, "reset");
    if (self.player_hook) |hook| hook.reset(hook.ctx, player, everything or only_controls, !only_controls);
    return 0;
}

/// `zigame.player.read_aloud(text [, { now = true }])` — say this to a player
/// who has the menus read aloud: after what is being said, or at once. Nothing
/// is answered: whether anybody hears it is theirs.
fn readAloud(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    bindings.refuseReadOnly(lua, "zigame.player.read_aloud");
    const line = lua.checkString(1);
    var now = false;
    if (!lua.isNoneOrNil(2)) {
        lua.checkType(2, .table);
        _ = lua.getField(2, "now");
        now = lua.toBoolean(-1);
        lua.pop(1);
    }
    if (self.player_hook) |hook| hook.readAloud(hook.ctx, line, now);
    return 0;
}

// ─── Values ────────────────────────────────────────────────────────────────

fn pushValue(lua: *Lua, which: Option, value: f32) void {
    switch (which.info().kind) {
        .toggle => lua.pushBoolean(value != 0),
        .number => lua.pushNumber(value),
        .choice => |choices| _ = lua.pushString(choices[player_options.placeOf(value, choices.len)].word),
    }
}

/// The value a script wrote, or null for one the option cannot be.
fn valueArgument(lua: *Lua, index: i32, which: Option) ?f32 {
    return switch (lua.typeOf(index)) {
        .boolean => player_options.parseValue(which, if (lua.toBoolean(index)) "on" else "off"),
        .number => number: {
            if (which.info().kind != .number) break :number null;
            const value = lua.toNumber(index) catch break :number null;
            break :number if (std.math.isFinite(value)) player_options.held(which, @floatCast(std.math.clamp(value, -1e6, 1e6))) else null;
        },
        .string => player_options.parseValue(which, lua.checkString(index)),
        else => null,
    };
}

fn playerArgument(lua: *Lua, index: i32, comptime what: []const u8) u8 {
    if (lua.isNoneOrNil(index)) return 1;
    return playerNumber(lua, lua.checkInteger(index), what);
}

fn playerNumber(lua: *Lua, number: i64, comptime what: []const u8) u8 {
    if (number < 1 or number > player_settings.max_players) raise(lua, "zigame." ++ (if (std.mem.eql(u8, what, "device")) "input." else "player.") ++ what ++ ": a player is 1 to {d}", .{player_settings.max_players});
    return @intCast(number);
}

fn changeArgument(lua: *Lua) control_rows.Asked {
    var asked: control_rows.Asked = .{};
    if (lua.isNoneOrNil(1)) return asked;
    if (lua.typeOf(1) != .table) raise(lua, "zigame.player.controls takes a table: {{ control = \"Jump\", input = \"K\" }}", .{});
    if (field(lua, "player")) |_| {
        asked.player = playerNumber(lua, lua.toInteger(-1) catch 0, "controls");
        lua.pop(1);
    }
    if (field(lua, "slot")) |_| {
        const slot = lua.toInteger(-1) catch 0;
        if (slot < 1 or slot > control_rows.slots) raise(lua, "zigame.player.controls: slot is 1 (what prompts show) or 2", .{});
        asked.slot = @intCast(slot);
        lua.pop(1);
    }
    // The strings stay in the caller's table while the call lasts.
    if (textField(lua, "control")) |text| asked.control = text;
    asked.input = textField(lua, "input");
    if (textField(lua, "device")) |text| asked.device = std.meta.stringToEnum(player_settings.Device, text) orelse
        raise(lua, "zigame.player.controls: device is \"keyboard\" or \"pad\"", .{});
    if (textField(lua, "way")) |text| asked.way = std.meta.stringToEnum(control_rows.Way, text) orelse
        raise(lua, "zigame.player.controls: way is \"swap\", \"take\" or \"both\"", .{});
    if (field(lua, "once")) |_| {
        asked.once = lua.toBoolean(-1);
        lua.pop(1);
    }
    if (field(lua, "reset")) |_| {
        asked.reset = lua.toBoolean(-1);
        lua.pop(1);
    }
    if (asked.control.len == 0 and (asked.input != null or asked.once != null)) raise(lua, "zigame.player.controls: say which control", .{});
    return asked;
}

/// Push field `name` of the table argument; null, and nothing pushed, when it
/// is not there.
fn field(lua: *Lua, name: [:0]const u8) ?void {
    if (lua.getField(1, name) == .nil) {
        lua.pop(1);
        return null;
    }
}

fn textField(lua: *Lua, name: [:0]const u8) ?[]const u8 {
    field(lua, name) orelse return null;
    if (lua.typeOf(-1) != .string) raise(lua, "zigame.player.controls: {s} is a string", .{name});
    const text = lua.toString(-1) catch "";
    lua.pop(1);
    return text;
}

fn pushList(lua: *Lua, list: []const []const u8) void {
    lua.createTable(@intCast(list.len), 0);
    for (list, 1..) |text, number| {
        _ = lua.pushString(text);
        lua.setIndexRaw(-2, @intCast(number));
    }
}

/// `setField` for a name that is not known to end in a zero.
fn setField(lua: *Lua, name: []const u8) void {
    _ = lua.pushString(name);
    lua.insert(-2);
    lua.setTableRaw(-3);
}

test {
    _ = @import("player_bindings_tests.zig");
}
