//! **Play tests that go by name** (docs/TESTING.md -> "Screens by name"): `t.widget`,
//! `t.click`, `t.drag`, `t.hover`, `t.type`, `t.scroll` and `t.pad_to`. Here is what a test
//! may ask and how that is read from Lua; the widget is found and worked by the host
//! (`ops/named_hands.zig`), with the input a person's hands would make.
const std = @import("std");
const zlua = @import("zlua");
const data = @import("../ui/data.zig");
const runner_mod = @import("test_runner.zig");

const Allocator = std.mem.Allocator;
const FileRunner = runner_mod.FileRunner;
const Lua = zlua.Lua;

/// Which row of a list.
pub const Row = union(enum) {
    none,
    /// Its place among the rows shown, from 1.
    number: u32,
    /// Something it says.
    text: []const u8,
};

/// What a test calls a thing on a screen.
pub const Target = struct {
    /// The widget's name, or exactly what it says.
    name: []const u8 = "",
    /// Only on this screen; "" is whichever has it, the front-most first.
    screen: []const u8 = "",
    row: Row = .none,
    /// A piece of a player's window: `title`, `lock`, `close` or `corner`.
    part: []const u8 = "",
    /// How far along a slider, 0…1.
    along: ?f32 = null,
    /// A place in the window, in pixels, instead of a name.
    at: ?[2]f32 = null,
};

/// One thing asked of the hands.
pub const Ask = union(enum) {
    /// What it is, says and holds; nothing is pressed.
    widget: Target,
    click: struct { target: Target, button: []const u8 = "left", times: u32 = 1 },
    drag: struct { from: Target, to: Target },
    /// The pointer goes there and stays for so many frames.
    hover: struct { target: Target, frames: u32 = 1 },
    /// Text for the field that is typed in.
    type: []const u8,
    /// The wheel over it, down or on being more than 0; no notches bring it into sight.
    scroll: struct { target: Target, notches: ?f32 = null },
    /// The focus goes there by the d-pad alone.
    pad_to: Target,
};

pub const Answer = union(enum) {
    /// `widget`: nothing like that is up.
    nothing,
    done,
    /// `drag`: whether the slot took what was let go of over it.
    taken: bool,
    /// `pad_to`: how many presses it took.
    presses: u32,
    /// `widget`: a JSON object.
    widget: []const u8,
    /// It cannot be done, and why, in words for whoever wrote the test.
    refused: []const u8,
};

/// Most a test may ask for at once.
const max_times: i64 = 10;
/// Longest reason shown.
const max_reason: usize = 1000;

/// The functions on the `t` table at the top of the stack.
pub fn install(lua: *Lua) void {
    runner_mod.setFn(lua, "widget", luaWidget);
    runner_mod.setFn(lua, "click", luaClick);
    runner_mod.setFn(lua, "drag", luaDrag);
    runner_mod.setFn(lua, "hover", luaHover);
    runner_mod.setFn(lua, "type", luaType);
    runner_mod.setFn(lua, "scroll", luaScroll);
    runner_mod.setFn(lua, "pad_to", luaPadTo);
}

/// `t.widget("Sword")`: a table of what it is and says, or nil when it is not up.
fn luaWidget(lua: *Lua) i32 {
    return ask(lua, "t.widget", .{ .widget = targetAt(lua, "t.widget", 1) });
}

/// `t.click("Buy")`, `t.click{"Slot", row = 3, button = "right", times = 2}`.
fn luaClick(lua: *Lua) i32 {
    const target = targetAt(lua, "t.click", 1);
    const options: i32 = if (lua.typeOf(2) == .table) 2 else 1;
    const times = numberField(lua, "t.click", options, "times") orelse 1;
    if (!(times >= 1 and times <= max_times)) runner_mod.raise(lua, "t.click: times is 1 to {d}", .{max_times});
    return ask(lua, "t.click", .{ .click = .{
        .target = target,
        .button = textField(lua, "t.click", options, "button") orelse "left",
        .times = @round(times),
    } });
}

/// `t.drag("Sword", "MainHand")`, each a name, a table as for `t.click`, or `{x =, y =}`.
fn luaDrag(lua: *Lua) i32 {
    return ask(lua, "t.drag", .{ .drag = .{ .from = targetAt(lua, "t.drag", 1), .to = targetAt(lua, "t.drag", 2) } });
}

/// `t.hover("Sword", seconds)`: the pointer rests there, long enough for a tooltip.
fn luaHover(lua: *Lua) i32 {
    return ask(lua, "t.hover", .{ .hover = .{
        .target = targetAt(lua, "t.hover", 1),
        .frames = runner_mod.framesFromSeconds(lua.optNumber(2)),
    } });
}

/// `t.type("hello")`, into the field that is typed in.
fn luaType(lua: *Lua) i32 {
    return ask(lua, "t.type", .{ .type = lua.checkString(1) });
}

/// `t.scroll("Goods", 3)`: so many notches of the wheel; without a number, into sight.
fn luaScroll(lua: *Lua) i32 {
    const notches = lua.optNumber(2);
    if (notches) |number| if (!(@abs(number) <= 1000)) runner_mod.raise(lua, "t.scroll: at most 1000 notches at once", .{});
    return ask(lua, "t.scroll", .{ .scroll = .{
        .target = targetAt(lua, "t.scroll", 1),
        .notches = if (notches) |number| @floatCast(number) else null,
    } });
}

/// `t.pad_to("Buy")`: how many presses of the d-pad it took.
fn luaPadTo(lua: *Lua) i32 {
    return ask(lua, "t.pad_to", .{ .pad_to = targetAt(lua, "t.pad_to", 1) });
}

// ─── Lua and back ────────────────────────────────────────────────────────────

fn targetAt(lua: *Lua, comptime call: []const u8, index: i32) Target {
    const example = ": say what by its name or by what it says, as in " ++ call ++ "(\"Buy\") or " ++ call ++ "{\"Slot\", row = 3}";
    switch (lua.typeOf(index)) {
        .string => return .{ .name = lua.toString(index) catch "" },
        .table => {},
        else => runner_mod.raise(lua, "{s}", .{call ++ example}),
    }
    var target = Target{
        .name = textField(lua, call, index, "name") orelse firstOf(lua, index),
        .screen = textField(lua, call, index, "screen") orelse "",
        .part = textField(lua, call, index, "part") orelse "",
        .row = rowField(lua, call, index),
    };
    if (numberField(lua, call, index, "along")) |along| {
        if (!(along >= 0 and along <= 1)) runner_mod.raise(lua, call ++ ": along is 0 to 1, the slider's two ends", .{});
        target.along = @floatCast(along);
    }
    const x = numberField(lua, call, index, "x");
    const y = numberField(lua, call, index, "y");
    if (x != null and y != null) target.at = .{ @floatCast(x.?), @floatCast(y.?) };
    if (target.name.len == 0 and target.at == null) runner_mod.raise(lua, "{s}", .{call ++ example});
    return target;
}

/// `{"Slot", …}`: what stands first in the table. The table keeps the string.
fn firstOf(lua: *Lua, index: i32) []const u8 {
    defer lua.pop(1);
    return if (lua.getIndex(index, 1) == .string) lua.toString(-1) catch "" else "";
}

fn rowField(lua: *Lua, comptime call: []const u8, index: i32) Row {
    defer lua.pop(1);
    switch (lua.getField(index, "row")) {
        .nil => return .none,
        .string => return .{ .text = lua.toString(-1) catch "" },
        .number => {
            const number = lua.toNumber(-1) catch 0;
            if (number >= 1 and number <= std.math.maxInt(u32)) return .{ .number = @round(number) };
        },
        else => {},
    }
    runner_mod.raise(lua, call ++ ": row is a number from 1, or something the row says", .{});
}

fn textField(lua: *Lua, comptime call: []const u8, index: i32, comptime name: [:0]const u8) ?[]const u8 {
    if (lua.typeOf(index) != .table) return null;
    defer lua.pop(1);
    return switch (lua.getField(index, name)) {
        .nil => null,
        .string => lua.toString(-1) catch null,
        else => runner_mod.raise(lua, call ++ ": " ++ name ++ " is a string", .{}),
    };
}

fn numberField(lua: *Lua, comptime call: []const u8, index: i32, comptime name: [:0]const u8) ?f64 {
    if (lua.typeOf(index) != .table) return null;
    defer lua.pop(1);
    return switch (lua.getField(index, name)) {
        .nil => null,
        .number => lua.toNumber(-1) catch null,
        else => runner_mod.raise(lua, call ++ ": " ++ name ++ " is a number", .{}),
    };
}

/// Have the host do it. What it cannot do fails the case with the host's own words.
fn ask(lua: *Lua, comptime call: []const u8, request: Ask) i32 {
    const runner = FileRunner.fromState(lua);
    // The reason outlives what it was made in: a Lua error jumps over every `defer`.
    var reason: [max_reason]u8 = undefined;
    const why = answerOf(runner, lua, request, &reason) catch |err| switch (err) {
        error.NoScreens => runner_mod.fail(runner, lua, call ++ ": this host shows no screens", .{}),
        else => runner_mod.fail(runner, lua, call ++ " failed: {s}", .{@errorName(err)}),
    };
    if (why.refused) |text| runner_mod.fail(runner, lua, call ++ ": {s}", .{text});
    return why.results;
}

const Said = struct { results: i32 = 0, refused: ?[]const u8 = null };

/// Ask, and leave the answer on the stack.
fn answerOf(runner: *FileRunner, lua: *Lua, request: Ask, reason: []u8) anyerror!Said {
    const byName = runner.host.vtable.byName orelse return error.NoScreens;
    var arena_state = std.heap.ArenaAllocator.init(runner.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (try byName(runner.host.ctx, arena, request)) {
        .done => return .{},
        .nothing => lua.pushNil(),
        .taken => |was_taken| lua.pushBoolean(was_taken),
        .presses => |count| lua.pushInteger(count),
        .widget => |json| runner_mod.pushJson(lua, try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}), 0),
        .refused => |text| {
            const kept = data.cutText(text, reason.len);
            @memcpy(reason[0..kept.len], kept);
            return .{ .refused = reason[0..kept.len] };
        },
    }
    return .{ .results = 1 };
}

test {
    _ = @import("screen_tests_tests.zig");
}
