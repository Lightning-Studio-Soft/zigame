//! **`zigame.effects.*`** (docs/SCRIPTING.md -> "zigame.effects"): play an
//! effect by name from a script, and change, move and stop what plays.
//!
//! What a script may ask back (`playing`, `count`, the handle, whether there
//! was one to stop or change) follows from what the game started and stopped
//! alone, never from a camera or a machine's speed, and is put back with the
//! game by a rollback (`effects/rewind.zig`): an online game may branch on it.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const runtime_mod = @import("runtime.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Entity = core.ecs.Entity;
const effects = core.effects;
const System = effects.System;
const Value = effects.settings.Value;
const Named = effects.settings.Named;

/// The most settings one call names.
const most_named = effects.definition.max_settings;

/// Leave the table of functions on top of the stack.
pub fn pushTable(lua: *Lua) void {
    lua.newTable();
    inline for (.{
        .{ "play", play },     .{ "stop", stop },              .{ "set", set },
        .{ "move", move },     .{ "seek", seek },              .{ "playing", isPlaying },
        .{ "count", count },   .{ "list", list },              .{ "load", load },
        .{ "simple", simple }, .{ "shake_share", shakeShare }, .{ "flash_share", flashShare },
    }) |entry| {
        lua.pushFunction(zlua.wrap(entry[1]));
        lua.setField(-2, entry[0]);
    }
}

fn raise(lua: *Lua, comptime text: []const u8, args: anytype) noreturn {
    var buffer: [320]u8 = undefined;
    const said: [:0]const u8 = std.mem.printSentinel(&buffer, text, args, 0) catch "zigame.effects: script error";
    lua.raiseErrorStr("%s", .{said.ptr});
}

/// The system of the script's world. Null in a runtime no session ticks, where
/// every call answers nothing.
fn systemOf(lua: *Lua) ?*System {
    return effects.of(ScriptRuntime.fromState(lua).world);
}

fn refuseReadOnly(lua: *Lua, comptime what: []const u8) void {
    if (ScriptRuntime.fromState(lua).read_only) raise(lua, "read-only: zigame.effects." ++ what ++ " would change the game", .{});
}

// ─── Arguments ──────────────────────────────────────────────────────────────

const Kind = enum { none, entity, place, options };

/// What a table (or a number) given as an argument is: an entity handle has an
/// `id`, a place has `x` or `[1]`, anything else is options.
fn kindOf(lua: *Lua, index: i32) Kind {
    if (lua.isNoneOrNil(index)) return .none;
    if (lua.typeOf(index) == .number) return .entity;
    if (lua.typeOf(index) != .table) raise(lua, "zigame.effects: expected an entity, a place {{x, y, z}} or a table of options, got {s}", .{lua.typeNameIndex(index)});
    const table = lua.absIndex(index);
    if (hasNumber(lua, table, "id")) return .entity;
    if (hasNumber(lua, table, "x") or hasNumber(lua, table, "y") or hasNumber(lua, table, "z")) return .place;
    defer lua.pop(1);
    return if (lua.getIndexRaw(table, 1) == .number) .place else .options;
}

fn hasNumber(lua: *Lua, table: i32, key: [:0]const u8) bool {
    defer lua.pop(1);
    _ = lua.pushString(key);
    return lua.getTableRaw(table) == .number;
}

fn entityAt(lua: *Lua, index: i32) Entity {
    const at = lua.absIndex(index);
    if (lua.typeOf(at) == .number) {
        const raw = lua.toInteger(at) catch raise(lua, "zigame.effects: expected an entity id", .{});
        return std.math.cast(Entity, raw) orelse raise(lua, "zigame.effects: entity id {d} is out of range", .{raw});
    }
    if (lua.typeOf(at) != .table) raise(lua, "zigame.effects: expected an entity, got {s}", .{lua.typeNameIndex(at)});
    _ = lua.pushString("id");
    _ = lua.getTableRaw(at);
    const raw = lua.toInteger(-1) catch raise(lua, "zigame.effects: expected an entity (a table with an id)", .{});
    lua.pop(1);
    return std.math.cast(Entity, raw) orelse raise(lua, "zigame.effects: entity id {d} is out of range", .{raw});
}

/// `{x, y, z}` or `{x =, y =, z =}`; a lane it leaves out is 0.
fn placeAt(lua: *Lua, index: i32, comptime what: []const u8) [3]f32 {
    const at = lua.absIndex(index);
    if (lua.typeOf(at) != .table) raise(lua, "zigame.effects: " ++ what ++ " is a place {{x, y, z}}, got {s}", .{lua.typeNameIndex(at)});
    var out: [3]f32 = undefined;
    for (&out, 0..) |*lane, nth| lane.* = laneAt(lua, at, ([_][:0]const u8{ "x", "y", "z" })[nth], @intCast(nth + 1)) orelse 0;
    if (!effects.instance.finite(out)) raise(lua, "zigame.effects: " ++ what ++ " needs finite numbers", .{});
    return out;
}

fn laneAt(lua: *Lua, table: i32, key: [:0]const u8, nth: i32) ?f32 {
    defer lua.pop(1);
    if (lua.getField(table, key) == .number) return @floatCast(lua.toNumber(-1) catch return null);
    lua.pop(1);
    _ = lua.getIndexRaw(table, nth);
    return @floatCast(lua.toNumber(-1) catch return null);
}

fn numberAt(lua: *Lua, index: i32, comptime what: []const u8) f32 {
    const number: f32 = @floatCast(lua.toNumber(index) catch raise(lua, "zigame.effects: " ++ what ++ " is a number, got {s}", .{lua.typeNameIndex(index)}));
    if (!std.math.isFinite(number)) raise(lua, "zigame.effects: " ++ what ++ " needs a finite number", .{});
    return number;
}

/// A setting's value: a number, `"#rrggbb"`, or a colour `{r, g, b [, a]}`.
fn valueAt(lua: *Lua, index: i32, name: []const u8) Value {
    const at = lua.absIndex(index);
    switch (lua.typeOf(at)) {
        .number => {
            const number: f32 = @floatCast(lua.toNumber(at) catch 0);
            if (!std.math.isFinite(number)) raise(lua, "zigame.effects: {s} needs a finite number", .{name});
            return .{ .number = number };
        },
        .string => {
            const text = lua.toString(at) catch "";
            return .{ .color = effects.curve.parseHex(text) orelse raise(lua, "zigame.effects: {s} is a number or a colour (\"#rrggbb\"), got \"{s}\"", .{ name, text }) };
        },
        .table => {
            var color: [4]f32 = .{ 0, 0, 0, 1 };
            for (&color, 0..) |*lane, nth| {
                lane.* = laneAt(lua, at, ([_][:0]const u8{ "r", "g", "b", "a" })[nth], @intCast(nth + 1)) orelse lane.*;
                if (!std.math.isFinite(lane.*)) raise(lua, "zigame.effects: {s} needs finite numbers", .{name});
            }
            return .{ .color = color };
        },
        else => raise(lua, "zigame.effects: {s} is a number or a colour, got {s}", .{ name, lua.typeNameIndex(at) }),
    }
}

/// A handle; 0, which names nothing, for the nil a `play` that failed gave.
fn handleAt(lua: *Lua, index: i32) effects.Handle {
    if (lua.isNoneOrNil(index)) return 0;
    const raw = lua.checkInteger(index);
    return std.math.cast(effects.Handle, raw) orelse 0;
}

fn targetAt(lua: *Lua, index: i32) effects.instance.Target {
    return switch (kindOf(lua, index)) {
        .none => .none,
        .entity => .{ .entity = entityAt(lua, index) },
        .place => .{ .place = placeAt(lua, index, "target") },
        .options => raise(lua, "zigame.effects: target is an entity or a place {{x, y, z}}", .{}),
    };
}

// ─── The calls ──────────────────────────────────────────────────────────────

/// `zigame.effects.play(name [, entity | place] [, opts])` -> handle, or nil
/// when it could not start (its file does not read, or too much plays).
fn play(lua: *Lua) i32 {
    refuseReadOnly(lua, "play");
    const name = lua.checkString(1);
    var start: effects.Start = .{ .name = name };
    var named: [most_named]Named = undefined;
    var count_named: usize = 0;
    var options: i32 = 2;
    switch (kindOf(lua, 2)) {
        .entity => {
            start.entity = entityAt(lua, 2);
            options = 3;
        },
        .place => {
            start.place.position = placeAt(lua, 2, "the place");
            options = 3;
        },
        .none => options = 3,
        .options => {},
    }
    if (!lua.isNoneOrNil(options)) {
        if (lua.typeOf(options) != .table) raise(lua, "zigame.effects.play: options are a table, got {s}", .{lua.typeNameIndex(options)});
        readOptions(lua, options, &start, &named, &count_named);
    }
    start.set = named[0..count_named];
    const system = systemOf(lua) orelse {
        lua.pushNil();
        return 1;
    };
    const entry = system.library.get(name) orelse {
        if (!system.library.broken(name)) raiseNoSuch(lua, system, name);
        lua.pushNil();
        return 1;
    };
    for (start.set) |one| checkSetting(lua, name, entry.definition, one.name, one.value);
    const self = ScriptRuntime.fromState(lua);
    if (start.entity) |entity| if (!self.world.isAlive(entity)) raise(lua, "zigame.effects.play: entity {d} is not alive", .{entity});
    if (effects.play(self.world, &start)) |handle| lua.pushInteger(@intCast(handle)) else lua.pushNil();
    return 1;
}

const Option = enum { at, entity, bone, offset, normal, facing, rotation, target, size, speed, seed, from, weather_wind };

fn readOptions(lua: *Lua, options: i32, start: *effects.Start, named: *[most_named]Named, count_named: *usize) void {
    const table = lua.absIndex(options);
    lua.pushNil();
    while (lua.next(table)) {
        // `toString` would turn a number key into a string where it stands.
        if (lua.typeOf(-2) != .string) raise(lua, "zigame.effects.play: options have names, as in {{ size = 2 }}", .{});
        const key = lua.toString(-2) catch "";
        if (std.meta.stringToEnum(Option, key)) |option| {
            switch (option) {
                .at => start.place.position = placeAt(lua, -1, "at"),
                .offset => start.place.position = placeAt(lua, -1, "offset"),
                .entity => start.entity = entityAt(lua, -1),
                .bone => {
                    if (lua.typeOf(-1) != .string) raise(lua, "zigame.effects.play: bone is a name", .{});
                    start.bone = lua.toString(-1) catch "";
                },
                .normal => start.place.turned = effects.instance.turnTo(.{ 0, 1, 0 }, placeAt(lua, -1, "normal")),
                .facing => start.place.turned = effects.instance.turnTo(.{ 0, 0, -1 }, placeAt(lua, -1, "facing")),
                .rotation => start.place.turned = rotationAt(lua, -1),
                .target => start.target = targetAt(lua, -1),
                .size => start.size = numberAt(lua, -1, "size"),
                .speed => start.speed = numberAt(lua, -1, "speed"),
                .seed => start.seed = effects.Start.seedFrom(numberAt(lua, -1, "seed")),
                .from => start.from = numberAt(lua, -1, "from"),
                .weather_wind => start.weather_wind = numberAt(lua, -1, "weather_wind"),
            }
        } else {
            if (count_named.* == named.len) raise(lua, "zigame.effects.play: more than {d} settings", .{named.len});
            named[count_named.*] = .{ .name = key, .value = valueAt(lua, -1, key) };
            count_named.* += 1;
        }
        lua.pop(1);
    }
}

/// A quaternion `{x, y, z, w}`, as `Transform.rotation` is read.
fn rotationAt(lua: *Lua, index: i32) [4]f32 {
    const xyz = placeAt(lua, index, "rotation");
    const last = laneAt(lua, lua.absIndex(index), "w", 4) orelse raise(lua, "zigame.effects.play: rotation is a quaternion {{x, y, z, w}}, as Transform.rotation gives it; facing = {{x, y, z}} takes a direction", .{});
    return effects.instance.unitTurn(.{ xyz[0], xyz[1], xyz[2], last });
}

fn raiseNoSuch(lua: *Lua, system: *System, name: []const u8) noreturn {
    var nearest = Nearest.init(name);
    for (&effects.ready.all) |*ready| nearest.consider(ready.name);
    const files: [][]u8 = effects.library.listFiles(system.allocator, system.library.root) catch &.{};
    for (files) |file| nearest.consider(file);
    // The name outlives the list: the error is raised past every defer.
    var kept: [96]u8 = undefined;
    const near = nearest.best orelse "";
    const length = @min(near.len, kept.len);
    @memcpy(kept[0..length], near[0..length]);
    effects.library.freeNames(system.allocator, files);
    if (length > 0) raise(lua, "zigame.effects: there is no effect called \"{s}\" (did you mean \"{s}\"?)", .{ name, kept[0..length] });
    raise(lua, "zigame.effects: there is no effect called \"{s}\": no effects/{s}.effect.json, and no ready one of that name", .{ name, name });
}

fn checkSetting(lua: *Lua, effect: []const u8, definition: *const effects.Definition, name: []const u8, value: Value) void {
    if (effects.settings.indexOf(definition, name)) |index| {
        const is_color = definition.settings[index].color != null;
        if (is_color and value != .color) raise(lua, "zigame.effects: {s} of \"{s}\" is a colour: \"#rrggbb\" or {{r, g, b}}", .{ name, effect });
        if (!is_color and value != .number) raise(lua, "zigame.effects: {s} of \"{s}\" is a number", .{ name, effect });
        return;
    }
    var buffer: [200]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.writeAll("size, speed, target, seed, weather_wind") catch {};
    for (definition.settings) |*setting| writer.print(", {s}", .{setting.name.slice()}) catch break;
    raise(lua, "zigame.effects: \"{s}\" has no setting called \"{s}\" (it has: {s})", .{ effect, name, writer.buffered() });
}

/// `zigame.effects.stop(handle [, now])`: what lives finishes, or, with `now`,
/// is gone in the next picture. False when it does not play.
fn stop(lua: *Lua) i32 {
    refuseReadOnly(lua, "stop");
    const handle = handleAt(lua, 1);
    const now = lua.toBoolean(2);
    lua.pushBoolean(if (systemOf(lua)) |system| system.stop(handle, if (now) .now else .let_go) else false);
    return 1;
}

/// `zigame.effects.set(handle, name, value)` or `set(handle, { name = value })`.
/// False when it does not play.
fn set(lua: *Lua) i32 {
    refuseReadOnly(lua, "set");
    const handle = handleAt(lua, 1);
    const system = systemOf(lua) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    if (!system.playing(handle)) {
        lua.pushBoolean(false);
        return 1;
    }
    if (lua.typeOf(2) == .table) {
        lua.pushNil();
        while (lua.next(2)) {
            if (lua.typeOf(-2) != .string) raise(lua, "zigame.effects.set: settings have names, as in {{ strength = 2 }}", .{});
            changeTo(lua, system, handle, lua.toString(-2) catch "", -1);
            lua.pop(1);
        }
    } else {
        changeTo(lua, system, handle, lua.checkString(2), 3);
    }
    lua.pushBoolean(true);
    return 1;
}

/// Set `name` to what is at `index`: for `target` an entity, a place, or nil,
/// which is the place its file names; for every other a number or a colour.
fn changeTo(lua: *Lua, system: *System, handle: effects.Handle, name: []const u8, index: i32) void {
    if (std.mem.eql(u8, name, "target")) {
        _ = system.aimAt(handle, targetAt(lua, index), ScriptRuntime.fromState(lua).world.write_revision);
        return;
    }
    const value = valueAt(lua, index, name);
    const instance = system.find(handle) orelse return;
    const own = std.meta.stringToEnum(enum { size, speed, seed }, name) != null;
    if (own and value != .number) raise(lua, "zigame.effects.set: {s} is a number", .{name});
    if (!own) checkSetting(lua, instance.variant.name(), instance.definition(), name, value);
    system.set(handle, name, value) catch {};
}

/// `zigame.effects.move(handle, place [, { normal | facing | rotation }])`: to
/// another place of the world, or of the entity it moves with.
fn move(lua: *Lua) i32 {
    refuseReadOnly(lua, "move");
    const handle = handleAt(lua, 1);
    var start: effects.Start = .{ .name = "" };
    start.place.position = placeAt(lua, 2, "the place");
    const system = systemOf(lua);
    if (system) |own| if (own.find(handle)) |instance| {
        start.place.turned = instance.on.turned;
    };
    if (!lua.isNoneOrNil(3)) {
        if (lua.typeOf(3) != .table) raise(lua, "zigame.effects.move: options are a table, got {s}", .{lua.typeNameIndex(3)});
        var named: [most_named]Named = undefined;
        var count_named: usize = 0;
        readOptions(lua, 3, &start, &named, &count_named);
        if (count_named > 0) raise(lua, "zigame.effects.move takes normal, facing or rotation, not \"{s}\"", .{named[0].name});
    }
    lua.pushBoolean(if (system) |own| own.move(handle, start.place) else false);
    return 1;
}

/// `zigame.effects.seek(handle, seconds)`: to a moment of its own time.
fn seek(lua: *Lua) i32 {
    refuseReadOnly(lua, "seek");
    const handle = handleAt(lua, 1);
    const seconds = numberAt(lua, 2, "seconds");
    lua.pushBoolean(if (systemOf(lua)) |system| system.seek(handle, seconds) else false);
    return 1;
}

/// `zigame.effects.playing(handle)`: started, not told to stop, not at its end.
fn isPlaying(lua: *Lua) i32 {
    const handle = handleAt(lua, 1);
    lua.pushBoolean(if (systemOf(lua)) |system| system.playing(handle) else false);
    return 1;
}

/// `zigame.effects.count()`: how many play, those that fade out among them.
fn count(lua: *Lua) i32 {
    lua.pushInteger(if (systemOf(lua)) |system| system.count() else 0);
    return 1;
}

/// `zigame.effects.load(name, …)`: read them now, so the first of each to
/// play does not stop the picture. A name a script writes in a `play` call is
/// read by itself.
fn load(lua: *Lua) i32 {
    var index: i32 = 1;
    while (!lua.isNoneOrNil(index)) : (index += 1) {
        const name = lua.toString(index) catch raise(lua, "zigame.effects.load takes names, got {s}", .{lua.typeNameIndex(index)});
        if (systemOf(lua)) |system| if (system.library.get(name) == null and !system.library.broken(name)) raiseNoSuch(lua, system, name);
    }
    return 0;
}

/// `zigame.effects.shake_share([share])` and `flash_share([share])`: how much
/// of their camera shakes and screen flashes effects do, 0 (none) to 1, for the
/// options menu; answers what it is. `zigame.camera.shake` is what shakes.
fn shakeShare(lua: *Lua) i32 {
    return shareOf(lua, "shake");
}

fn flashShare(lua: *Lua) i32 {
    return shareOf(lua, "flash");
}

/// `zigame.effects.simple([on])`: draw effects the simple way, for a small
/// graphics card, for the options menu too; answers whether they are.
fn simple(lua: *Lua) i32 {
    const system = systemOf(lua);
    if (!lua.isNoneOrNil(1)) {
        refuseReadOnly(lua, "simple");
        if (lua.typeOf(1) != .boolean) raise(lua, "zigame.effects.simple takes true or false, got {s}", .{lua.typeNameIndex(1)});
        if (system) |of| of.simple = lua.toBoolean(1);
    }
    lua.pushBoolean(if (system) |of| of.isSimple() else false);
    return 1;
}

fn shareOf(lua: *Lua, comptime what: []const u8) i32 {
    const system = systemOf(lua);
    if (!lua.isNoneOrNil(1)) {
        refuseReadOnly(lua, what ++ "_share");
        const share = numberAt(lua, 1, "the share");
        if (!(share >= 0 and share <= 1)) raise(lua, "zigame.effects." ++ what ++ "_share is 0 (none) to 1 (all of it), got {d}", .{share});
        if (system) |of| @field(of, what) = share;
    }
    lua.pushNumber(if (system) |of| @field(of, what) else 1);
    return 1;
}

/// `zigame.effects.list()`: the names of the effects there are, the project's
/// own and the ready ones, in order.
fn list(lua: *Lua) i32 {
    const system = systemOf(lua) orelse {
        lua.newTable();
        return 1;
    };
    var names: std.ArrayList([]const u8) = .empty;
    const files: [][]u8 = effects.library.listFiles(system.allocator, system.library.root) catch &.{};
    for (files) |file| names.append(system.allocator, file) catch {};
    for (&effects.ready.all) |*ready| {
        for (files) |file| {
            if (std.mem.eql(u8, file, ready.name)) break;
        } else names.append(system.allocator, ready.name) catch {};
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    lua.createTable(@intCast(names.items.len), 0);
    for (names.items, 1..) |name, nth| {
        _ = lua.pushString(name);
        lua.setIndexRaw(-2, @intCast(nth));
    }
    names.deinit(system.allocator);
    effects.library.freeNames(system.allocator, files);
    return 1;
}

test {
    _ = @import("effects_lua_tests.zig");
}
