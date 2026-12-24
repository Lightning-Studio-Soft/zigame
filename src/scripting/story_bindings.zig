//! **`zigame.timeline`** (docs/SCRIPTING.md → "Stories"): the time lines from
//! Lua. Every call takes an entity, or a name: an entity's, or a time line's
//! (`"intro"` is `timelines/intro.timeline.json`). They write the same
//! component a reaction row and the engine's own doors do
//! (`story/timeline_control.zig`), and the next step plays it.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Entity = core.ecs.Entity;
const Timeline = core.components.Timeline;
const control = core.story.timeline_control;
const eval = core.story.timeline_eval;
const raise = bindings.raise;
const refuseReadOnly = bindings.refuseReadOnly;

/// Put this file's tables in the `zigame` table on top of the stack.
pub fn install(lua: *Lua) void {
    lua.newTable();
    bindings.setFn(lua, "play", luaPlay);
    bindings.setFn(lua, "pause", luaPause);
    bindings.setFn(lua, "resume", luaResume);
    bindings.setFn(lua, "stop", luaStop);
    bindings.setFn(lua, "skip", luaSkip);
    bindings.setFn(lua, "seek", luaSeek);
    bindings.setFn(lua, "time", luaTime);
    bindings.setFn(lua, "length", luaLength);
    bindings.setFn(lua, "state", luaState);
    bindings.setFn(lua, "playing", luaPlaying);
    bindings.pushReadOnlyProxy(lua);
    lua.setField(-2, "timeline");
    @import("talk_bindings.zig").install(lua);
    @import("quest_bindings.zig").install(lua);
}

/// The time line the first argument means, or null.
fn timelineAt(self: *ScriptRuntime, lua: *Lua) ?Entity {
    if (lua.typeOf(1) == .string) return control.find(self.world, lua.checkString(1));
    const entity = bindings.entityArg(lua, 1);
    if (!self.world.isAlive(entity) or !self.world.hasComponent(entity, Timeline)) return null;
    return entity;
}

/// `timelineAt`, or an error that says what to give.
fn needTimeline(self: *ScriptRuntime, lua: *Lua, what: []const u8) Entity {
    return timelineAt(self, lua) orelse switch (lua.typeOf(1)) {
        .string => raise(lua, "{s}: no time line called \"{s}\"", .{ what, lua.checkString(1) }),
        else => raise(lua, "{s}: entity {d} has no Timeline", .{ what, bindings.entityArg(lua, 1) }),
    };
}

/// `zigame.timeline.play(who [, { from =, speed =, loop =, hold = }])` -> the
/// time line's entity. A name nobody plays yet gets an entity of its own.
/// `from` is seconds, or a shot's name.
fn luaPlay(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.timeline.play");
    const named = lua.typeOf(1) == .string;
    const entity = if (named) control.findOrMake(self.world, lua.checkString(1)) catch |err| switch (err) {
        error.NameTooLong => raise(lua, "zigame.timeline.play: \"{s}\" is not a time line's name", .{lua.checkString(1)}),
        error.OutOfMemory => raise(lua, "zigame.timeline.play: out of memory", .{}),
    } else needTimeline(self, lua, "zigame.timeline.play");
    var options: control.Play = .{};
    if (lua.typeOf(2) == .table) {
        if (bindings.tableNumber(lua, 2, "speed")) |speed| options.speed = finite(lua, "speed", speed);
        options.loop = tableFlag(lua, "loop");
        options.hold = tableFlag(lua, "hold");
        const kind = lua.getField(2, "from");
        if (kind != .nil) options.from = momentAt(self, lua, -1, entity, "zigame.timeline.play");
        lua.pop(1);
    }
    control.play(self.world, entity, options);
    bindings.pushEntityHandle(self, lua, entity);
    return 1;
}

fn finite(lua: *Lua, name: []const u8, value: f64) f32 {
    const narrow: f32 = @floatCast(value);
    if (!std.math.isFinite(narrow)) raise(lua, "zigame.timeline.play: {s} is not a number a clock can run at", .{name});
    return narrow;
}

fn tableFlag(lua: *Lua, key: [:0]const u8) ?bool {
    defer lua.pop(1);
    return if (lua.getField(2, key) == .nil) null else lua.toBoolean(-1);
}

/// A moment: seconds, or the shot of that name.
fn momentAt(self: *ScriptRuntime, lua: *Lua, index: i32, entity: Entity, what: []const u8) f64 {
    switch (lua.typeOf(index)) {
        .number => {
            const seconds = lua.toNumber(index) catch 0;
            if (!std.math.isFinite(seconds) or seconds < 0) raise(lua, "{s}: a moment is 0 seconds or more", .{what});
            return @min(seconds, core.story.timeline_file.max_length);
        },
        .string => {
            const name = lua.toString(index) catch "";
            const plan = planOf(self, entity) orelse raise(lua, "{s}: its file does not read, so \"{s}\" is nowhere in it", .{ what, name });
            const shot = plan.findShot(name) orelse raise(lua, "{s}: no shot is called \"{s}\"", .{ what, name });
            return shot.on;
        },
        else => raise(lua, "{s}: a moment is a number of seconds, or a shot's name", .{what}),
    }
}

fn planOf(self: *ScriptRuntime, entity: Entity) ?*const core.story.timeline_plan.Plan {
    const hook = self.story_hook orelse return null;
    const line = self.world.getComponent(entity, Timeline) orelse return null;
    return hook.plan(hook.ctx, line.getFile());
}

/// `zigame.timeline.pause(who)`: its clock stands still and its picture stays.
fn luaPause(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.timeline.pause");
    control.pause(self.world, needTimeline(self, lua, "zigame.timeline.pause"));
    return 0;
}

/// `zigame.timeline.resume(who)`.
fn luaResume(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.timeline.resume");
    control.goOn(self.world, needTimeline(self, lua, "zigame.timeline.resume"));
    return 0;
}

/// `zigame.timeline.stop(who)`: its camera, screens, sounds and actors go; what
/// its keys set stays.
fn luaStop(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.timeline.stop");
    control.stop(self.world, needTimeline(self, lua, "zigame.timeline.stop"));
    return 0;
}

/// `zigame.timeline.skip(who)`: the rest is played unseen.
fn luaSkip(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.timeline.skip");
    control.skip(self.world, needTimeline(self, lua, "zigame.timeline.skip"));
    return 0;
}

/// `zigame.timeline.seek(who, seconds | shot)`: put its clock there.
fn luaSeek(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.timeline.seek");
    const entity = needTimeline(self, lua, "zigame.timeline.seek");
    control.seek(self.world, entity, momentAt(self, lua, 2, entity, "zigame.timeline.seek"));
    return 0;
}

/// `zigame.timeline.time(who)` -> seconds into it, or nil.
fn luaTime(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (timelineAt(self, lua)) |entity| lua.pushNumber(self.world.getComponent(entity, Timeline).?.time) else lua.pushNil();
    return 1;
}

/// `zigame.timeline.length(who)` -> how long it is in seconds, or nil.
fn luaLength(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const plan = if (timelineAt(self, lua)) |entity| planOf(self, entity) else null;
    if (plan) |known| lua.pushNumber(known.length) else lua.pushNil();
    return 1;
}

/// `zigame.timeline.state(who)` -> "stopped", "playing", "paused" or "done", and
/// the name of the shot that is on; nil when there is no such time line.
fn luaState(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = timelineAt(self, lua) orelse {
        lua.pushNil();
        return 1;
    };
    const line = self.world.getComponent(entity, Timeline).?;
    _ = lua.pushString(@tagName(line.state));
    if (!line.isOn()) return 1;
    const plan = planOf(self, entity) orelse return 1;
    const shot = eval.shotAt(plan, line.time) orelse return 1;
    _ = lua.pushString(plan.shots[shot].row.name);
    return 2;
}

/// `zigame.timeline.playing(who)` -> whether it is on, a paused one included.
fn luaPlaying(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = timelineAt(self, lua);
    lua.pushBoolean(if (entity) |found| self.world.getComponent(found, Timeline).?.isOn() else false);
    return 1;
}

test {
    _ = @import("story_bindings_tests.zig");
}
