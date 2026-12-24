//! **`zigame.quest`** (docs/SCRIPTING.md → "Quests"): the quests from Lua, each by
//! its file's name (`"harbour"` is `quests/harbour.quest.json`). Starting and
//! ending one leaves the same wish a reaction row and a line of a conversation do
//! (`story/quest_control.zig`), and the next step grants it; what a script reads
//! counts it as granted.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Plan = core.story.quest_file.Plan;
const Quest = core.components.quests_mod.Quest;
const quests_mod = core.components.quests_mod;
const control = core.story.quest_control;
const raise = bindings.raise;
const refuseReadOnly = bindings.refuseReadOnly;

/// Put this file's table in the `zigame` table on top of the stack.
pub fn install(lua: *Lua) void {
    lua.newTable();
    bindings.setFn(lua, "start", luaStart);
    bindings.setFn(lua, "done", luaDone);
    bindings.setFn(lua, "fail", luaFail);
    bindings.setFn(lua, "track", luaTrack);
    bindings.setFn(lua, "state", luaState);
    bindings.setFn(lua, "get", luaGet);
    bindings.setFn(lua, "list", luaList);
    bindings.pushReadOnlyProxy(lua);
    lua.setField(-2, "quest");
}

/// The quest the first argument names.
fn nameArg(lua: *Lua, what: []const u8) []const u8 {
    if (lua.typeOf(1) != .string) raise(lua, "{s}: a quest is its file's name, \"harbour\" for quests/harbour.quest.json", .{what});
    return control.nameOf(lua.checkString(1));
}

fn planOf(self: *ScriptRuntime, name: []const u8) ?*const Plan {
    const hook = self.story_hook orelse return null;
    return control.planOf(hook.quests, name);
}

fn needPlan(self: *ScriptRuntime, lua: *Lua, what: []const u8, name: []const u8) *const Plan {
    return planOf(self, name) orelse raise(lua, "{s}: no quest called \"{s}\" (quests/{s}.quest.json is not there, or does not read)", .{ what, name, name });
}

/// The step the second argument names: its id, or its number from 1.
fn stepArg(lua: *Lua, what: []const u8, name: []const u8, plan: *const Plan) usize {
    if (lua.typeOf(2) == .number) {
        const number = lua.toInteger(2) catch 0;
        if (number >= 1 and number <= plan.file.steps.len) return @intCast(number - 1);
        raise(lua, "{s}: \"{s}\" has {d} steps", .{ what, name, plan.file.steps.len });
    }
    const id = lua.checkString(2);
    return plan.find(id) orelse raise(lua, "{s}: no step of \"{s}\" is called \"{s}\"", .{ what, name, id });
}

fn raiseFor(lua: *Lua, what: []const u8, name: []const u8, err: control.Error) noreturn {
    switch (err) {
        error.BadName => raise(lua, "{s}: \"{s}\" is not a quest's name", .{ what, name }),
        error.Full => raise(lua, "{s}: a scene holds {d} quests at most", .{ what, quests_mod.capacity }),
        error.OutOfMemory => raise(lua, "{s}: out of memory", .{what}),
    }
}

/// `zigame.quest.start(name [, { again = true }])`: one that is on goes on, and one
/// that is over stays so unless its file repeats it; `again` takes it from its first
/// step whatever it is.
fn luaStart(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.quest.start";
    refuseReadOnly(lua, what);
    const name = nameArg(lua, what);
    const plan = needPlan(self, lua, what, name);
    var again = false;
    if (lua.typeOf(2) == .table) {
        _ = lua.getField(2, "again");
        again = lua.toBoolean(-1);
        lua.pop(1);
    }
    // One that is over and repeats begins anew, and reads so at once.
    if (questOf(self, name)) |quest| again = again or (plan.file.repeats and quest.isOver() and quest.wish != .again);
    control.start(self.world, name, again) catch |err| raiseFor(lua, what, name, err);
    return 0;
}

/// `zigame.quest.done(name [, step])` -> whether it was taken: the quest, or one
/// step of it, is done whatever its file waits for.
fn luaDone(lua: *Lua) i32 {
    return luaEnd(lua, "zigame.quest.done", .done);
}

/// `zigame.quest.fail(name [, step])`, the other way.
fn luaFail(lua: *Lua) i32 {
    return luaEnd(lua, "zigame.quest.fail", .fail);
}

fn luaEnd(lua: *Lua, what: []const u8, comptime how: enum { done, fail }) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, what);
    const name = nameArg(lua, what);
    const plan = needPlan(self, lua, what, name);
    if (lua.typeOf(2) == .none or lua.typeOf(2) == .nil) {
        const taken = control.end(self.world, name, if (how == .done) .done else .fail) catch |err| raiseFor(lua, what, name, err);
        lua.pushBoolean(taken);
        return 1;
    }
    const step = stepArg(lua, what, name, plan);
    lua.pushBoolean(control.endStep(self.world, name, step, if (how == .done) .done else .fail));
    return 1;
}

/// `zigame.quest.track([name])`: the one the tracker shows; nil shows none.
fn luaTrack(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.quest.track";
    refuseReadOnly(lua, what);
    const name = if (lua.typeOf(1) == .none or lua.typeOf(1) == .nil) "" else nameArg(lua, what);
    if (name.len > 0) {
        const quests = quests_mod.table(self.world);
        if (quests == null or quests.?.find(name) == null) raise(lua, "{s}: \"{s}\" was not started, and this scene's Quests do not list it", .{ what, name });
    }
    control.track(self.world, name);
    return 0;
}

/// `zigame.quest.state(name [, step])` -> "off", "on", "done" or "failed".
fn luaState(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.quest.state";
    const name = nameArg(lua, what);
    const plan = needPlan(self, lua, what, name);
    const quest = questOf(self, name);
    if (lua.typeOf(2) == .none or lua.typeOf(2) == .nil) {
        _ = lua.pushString(@tagName(if (quest) |row| control.stateOf(row) else .off));
        return 1;
    }
    const step = stepArg(lua, what, name, plan);
    const seen = asGranted(quest);
    _ = lua.pushString(@tagName(plan.stateOf(&seen, step)));
    return 1;
}

/// The quest with what was asked of it counted as done.
fn asGranted(quest: ?*const Quest) Quest {
    var seen: Quest = (quest orelse return .{}).*;
    seen.state = control.stateOf(&seen);
    return seen;
}

fn questOf(self: *ScriptRuntime, name: []const u8) ?*const Quest {
    const quests = quests_mod.table(self.world) orelse return null;
    return &quests.quests[quests.find(name) orelse return null];
}

/// `zigame.quest.get([name])` -> a table of what it is, or nil: `name`, `state`,
/// `title`, `text`, `tracked` and `steps`, a row of `{ id =, text =, state =,
/// hidden =, optional =, count =, to = }` each. A number is a row of the scene's
/// list, as an event's `value` gives it, and nothing is the tracked one.
fn luaGet(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.quest.get";
    const quests = quests_mod.table(self.world);
    const name = switch (lua.typeOf(1)) {
        .none, .nil => if (quests) |rows| rows.getTracked() else "",
        .number => blk: {
            const number = lua.toInteger(1) catch return nothing(lua);
            const rows = quests orelse return nothing(lua);
            if (number < 1 or number > rows.all().len) return nothing(lua);
            break :blk rows.quests[@intCast(number - 1)].getName();
        },
        else => nameArg(lua, what),
    };
    if (name.len == 0) return nothing(lua);
    const plan = planOf(self, name) orelse return nothing(lua);
    const quest = &asGranted(questOf(self, name));
    pushQuest(self, lua, name, plan, quest);
    lua.createTable(@intCast(plan.file.steps.len), 0);
    for (plan.file.steps, 0..) |*step, index| {
        lua.createTable(0, 7);
        setText(lua, "id", step.id);
        setText(lua, "text", step.text);
        setText(lua, "state", @tagName(plan.stateOf(quest, index)));
        lua.pushBoolean(step.hidden);
        lua.setField(-2, "hidden");
        lua.pushBoolean(step.optional);
        lua.setField(-2, "optional");
        if (plan.countOf(self.world, quest, index)) |count| {
            lua.pushNumber(count[0]);
            lua.setField(-2, "count");
            lua.pushNumber(count[1]);
            lua.setField(-2, "to");
        }
        lua.setIndexRaw(-2, @intCast(index + 1));
    }
    lua.setField(-2, "steps");
    return 1;
}

/// `zigame.quest.list()` -> every quest of the scene, a row of `{ name =, state =,
/// title =, text =, tracked = }` each, in the order they came.
fn luaList(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const rows: []const Quest = if (quests_mod.table(self.world)) |quests| quests.all() else &.{};
    lua.createTable(@intCast(rows.len), 0);
    var count: i32 = 0;
    for (rows) |*quest| {
        const plan = planOf(self, quest.getName()) orelse continue;
        pushQuest(self, lua, quest.getName(), plan, quest);
        count += 1;
        lua.setIndexRaw(-2, count);
    }
    return 1;
}

fn pushQuest(self: *ScriptRuntime, lua: *Lua, name: []const u8, plan: *const Plan, quest: *const Quest) void {
    lua.createTable(0, 6);
    setText(lua, "name", name);
    setText(lua, "state", @tagName(asGranted(quest).state));
    setText(lua, "title", plan.file.title);
    setText(lua, "text", plan.file.text);
    const tracked = if (quests_mod.table(self.world)) |quests| std.mem.eql(u8, quests.getTracked(), name) else false;
    lua.pushBoolean(tracked);
    lua.setField(-2, "tracked");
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
    _ = @import("quest_bindings_tests.zig");
}
