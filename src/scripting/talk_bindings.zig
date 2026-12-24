//! **`zigame.talk`** (docs/SCRIPTING.md → "Conversations"): the conversations
//! from Lua. Every call takes an entity, or a name: an entity's, or a
//! conversation's (`"gate"` is `talks/gate.talk.json`). They write the same
//! component a reaction row and a line of another file do
//! (`story/talk_control.zig`), and the next step speaks it.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Entity = core.ecs.Entity;
const Talk = core.components.Talk;
const Script = core.story.talk_file.Script;
const control = core.story.talk_control;
const talk_mod = core.components.talk_mod;
const raise = bindings.raise;
const refuseReadOnly = bindings.refuseReadOnly;

/// Put this file's table in the `zigame` table on top of the stack.
pub fn install(lua: *Lua) void {
    lua.newTable();
    bindings.setFn(lua, "start", luaStart);
    bindings.setFn(lua, "stop", luaStop);
    bindings.setFn(lua, "hurry", luaHurry);
    bindings.setFn(lua, "answer", luaAnswer);
    bindings.setFn(lua, "speaking", luaSpeaking);
    bindings.setFn(lua, "now", luaNow);
    bindings.pushReadOnlyProxy(lua);
    lua.setField(-2, "talk");
}

/// The conversation the first argument means, or null. With no argument, the
/// first that is on.
fn talkAt(self: *ScriptRuntime, lua: *Lua) ?Entity {
    switch (lua.typeOf(1)) {
        .none, .nil => {
            var first: ?Entity = null;
            for (self.world.entitiesWith(Talk)) |entity| {
                if (self.world.getComponent(entity, Talk).?.state != .on) continue;
                if (first == null or entity < first.?) first = entity;
            }
            return first;
        },
        .string => return control.find(self.world, lua.checkString(1)),
        else => {
            const entity = bindings.entityArg(lua, 1);
            if (!self.world.isAlive(entity) or !self.world.hasComponent(entity, Talk)) return null;
            return entity;
        },
    }
}

fn needTalk(self: *ScriptRuntime, lua: *Lua, what: []const u8) Entity {
    return talkAt(self, lua) orelse switch (lua.typeOf(1)) {
        .none, .nil => raise(lua, "{s}: nobody speaks", .{what}),
        .string => raise(lua, "{s}: no conversation called \"{s}\"", .{ what, lua.checkString(1) }),
        else => raise(lua, "{s}: entity {d} has no Talk", .{ what, bindings.entityArg(lua, 1) }),
    };
}

fn scriptOf(self: *ScriptRuntime, entity: Entity) ?*const Script {
    const hook = self.story_hook orelse return null;
    const talk = self.world.getComponent(entity, Talk) orelse return null;
    return hook.script(hook.ctx, talk.getFile());
}

/// `zigame.talk.start(who [, { from = }])` -> the entity that speaks. A name
/// nobody has yet gets an entity of its own. `from` is a line's id: it begins
/// there, also when it is on already.
fn luaStart(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.talk.start";
    refuseReadOnly(lua, what);
    const entity = if (lua.typeOf(1) == .string) control.findOrMake(self.world, lua.checkString(1)) catch |err| switch (err) {
        error.NameTooLong => raise(lua, what ++ ": \"{s}\" is not a conversation's name", .{lua.checkString(1)}),
        error.OutOfMemory => raise(lua, what ++ ": out of memory", .{}),
    } else needTalk(self, lua, what);
    var first: ?usize = null;
    if (lua.typeOf(2) == .table) {
        if (lua.getField(2, "from") != .nil) {
            const id = lua.toString(-1) catch raise(lua, what ++ ": from is a line's id", .{});
            const script = scriptOf(self, entity) orelse raise(lua, what ++ ": its file does not read, so \"{s}\" is nowhere in it", .{id});
            first = script.find(id) orelse raise(lua, what ++ ": no line is called \"{s}\"", .{id});
        }
        lua.pop(1);
    }
    control.start(self.world, entity, first);
    bindings.pushEntityHandle(self, lua, entity);
    return 1;
}

/// `zigame.talk.stop([who])`: nothing more is said.
fn luaStop(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.talk.stop");
    if (talkAt(self, lua)) |entity| control.stop(self.world, entity);
    return 0;
}

/// `zigame.talk.hurry([who])`: on to the next answer to give, or to its end.
fn luaHurry(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.talk.hurry");
    if (talkAt(self, lua)) |entity| control.hurry(self.world, entity);
    return 0;
}

/// `zigame.talk.answer(who, number [, player])` -> whether it was taken: a
/// player's answer, by its number in `now().choices`; nil says they are done
/// with a line that asks nothing.
fn luaAnswer(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.talk.answer";
    refuseReadOnly(lua, what);
    const entity = needTalk(self, lua, what);
    const choice: ?u8 = switch (lua.typeOf(2)) {
        .none, .nil => null,
        else => blk: {
            const number = lua.toInteger(2) catch raise(lua, what ++ ": an answer is a number from 1", .{});
            if (number < 1 or number > talk_mod.max_choices) raise(lua, what ++ ": an answer is a number from 1 to {d}", .{talk_mod.max_choices});
            break :blk @intCast(number - 1);
        },
    };
    const player: usize = switch (lua.typeOf(3)) {
        .none, .nil => 0,
        else => blk: {
            const number = lua.toInteger(3) catch raise(lua, what ++ ": a player is a number from 1", .{});
            if (number < 1 or number > talk_mod.max_players) raise(lua, what ++ ": a player is a number from 1 to {d}", .{talk_mod.max_players});
            break :blk @intCast(number - 1);
        },
    };
    lua.pushBoolean(control.answer(self.world, entity, player, choice));
    return 1;
}

/// `zigame.talk.speaking([who])` -> whether it is on; with no argument, whether
/// any is.
fn luaSpeaking(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = talkAt(self, lua);
    lua.pushBoolean(if (entity) |found| self.world.getComponent(found, Talk).?.state == .on else false);
    return 1;
}

/// `zigame.talk.now([who])` -> what is said now, or nil: `entity`, `file`,
/// `line` (from 1), `id`, `who`, `name`, `text`, `time`, and `choices`, a row of
/// `{ number =, text = }` for each answer that is offered.
fn luaNow(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = talkAt(self, lua) orelse return nothing(lua);
    const talk = self.world.getComponent(entity, Talk).?;
    if (talk.state != .on) return nothing(lua);
    const script = scriptOf(self, entity) orelse return nothing(lua);
    const line = script.lineOf(talk) orelse return nothing(lua);
    const row = &script.file.lines[line];
    const speaker = script.speakerOf(line);
    lua.newTable();
    bindings.pushEntityHandle(self, lua, entity);
    lua.setField(-2, "entity");
    setText(lua, "file", talk.getFile());
    lua.pushInteger(@intCast(line + 1));
    lua.setField(-2, "line");
    setText(lua, "id", row.id);
    setText(lua, "who", row.who);
    setText(lua, "name", if (speaker) |known| known.shownName() else "");
    setText(lua, "text", row.say);
    lua.pushNumber(talk.time);
    lua.setField(-2, "time");
    lua.newTable();
    var count: i32 = 0;
    for (row.choices, 0..) |*choice, index| {
        if (!talk.isOffered(index)) continue;
        lua.newTable();
        lua.pushInteger(@intCast(index + 1));
        lua.setField(-2, "number");
        setText(lua, "text", choice.say);
        count += 1;
        lua.setIndexRaw(-2, count);
    }
    lua.setField(-2, "choices");
    return 1;
}

fn nothing(lua: *Lua) i32 {
    lua.pushNil();
    return 1;
}

fn setText(lua: *Lua, key: [:0]const u8, text: []const u8) void {
    _ = lua.pushString(text);
    lua.setField(-2, key);
}

test {
    _ = @import("talk_bindings_tests.zig");
}
