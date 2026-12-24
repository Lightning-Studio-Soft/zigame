//! **Predicted actions in Lua** (docs/NETWORKING.md → "Predicted actions",
//! docs/SCRIPTING.md → "Playing over the network").
//!
//! `zigame.net.on_action(name, fn)` says what an action does, and
//! `zigame.net.act(name, target, data)` starts one. The handler is a listener
//! like `zigame.on`'s (`ScriptRuntime.listeners`, under a name no `zigame.on`
//! can spell), so a rollback's snapshot, a hot reload and the end of its script
//! treat it as one.
//!
//! **What a handler did to its script is taken back too** (`Memory`): the
//! fields of its `self`, its script's globals and the locals its functions
//! share are written down before the call, and after it when the host may still
//! refuse. Going back works like the World's (`ecs/world_journal.zig`): a
//! number by what the handler added to it, anything else only while it still is
//! what the handler left. Entities, functions and other engine objects are kept
//! as they are.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const lua_json = @import("lua_json.zig");
const runtime_mod = @import("runtime.zig");
const actions = @import("../net/actions.zig");
const player_slot = @import("../components/player_slot.zig");
const json_depth = @import("../util/json_depth.zig");

const Lua = zlua.Lua;
const Entity = core.ecs.Entity;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Instance = runtime_mod.Instance;
const Action = actions.Action;
const Verdict = actions.Verdict;
const log = @import("../util/log.zig").scoped(.script);

/// What sets a handler's name apart from every `zigame.on` name.
const handler_mark = "\x01";
/// Values one action's memory holds, over every table and local it covers.
pub const max_values: usize = 4096;
/// Tables nested deeper than this are kept as they are.
const max_depth: u32 = 8;
/// Functions whose shared locals are covered, the handler's own first.
const max_functions: usize = 64;

/// What `zigame.net.act` answers.
pub const Started = union(enum) {
    /// The action's number.
    number: u32,
    refused: actions.Reason,

    pub fn refuse(reason: []const u8) Started {
        return .{ .refused = actions.Reason.of(reason) };
    }
};

/// What `zigame.net.act` calls (`ops/action_ops.zig`).
pub const Hook = struct {
    ctx: *anyopaque,
    start: *const fn (ctx: *anyopaque, entity: Entity, name: []const u8, target: ?Entity, data: []const u8) Started,
    /// The tick an action started now would say it was started in.
    tick: *const fn (ctx: *anyopaque) u64,
};

// ─── The three Lua functions ─────────────────────────────────────────────────

/// `zigame.net.tick()` -> the match's tick now, what `action.tick` counts in
/// (outside a match: the frame).
pub fn luaTick(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const tick = if (self.action_hook) |hook| hook.tick(hook.ctx) else 0;
    lua.pushInteger(@intCast(tick & std.math.maxInt(i64)));
    return 1;
}

/// `zigame.net.act(name [, target [, data]])` -> the action's number, or nil
/// and why not.
pub fn luaAct(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.net.act");
    const self = ScriptRuntime.fromState(lua);
    const instance = bindings.currentInstance(self, lua);
    const name = lua.checkString(1);
    const target: ?Entity = if (lua.isNoneOrNil(2)) null else bindings.entityArg(lua, 2);
    var data = actions.Data{};
    if (!lua.isNoneOrNil(3)) {
        var refusal = lua_json.Refusal{};
        dataOf(self, lua, 3, &data, &refusal) catch bindings.raise(lua, "zigame.net.act: {s}", .{refusal.message()});
    }
    const hook = self.action_hook orelse {
        lua.pushNil();
        _ = lua.pushString("nothing runs actions here");
        return 2;
    };
    switch (hook.start(hook.ctx, instance.entity, name, target, data.slice())) {
        .number => |number| {
            lua.pushInteger(number);
            return 1;
        },
        .refused => |reason| {
            lua.pushNil();
            _ = lua.pushString(reason.slice());
            return 2;
        },
    }
}

/// The value at `index` as the action's data. A key of over forty letters is a
/// new string of Lua's each time it is looked up, and with no memory left for
/// one that jumps out of the writing: so it is written in a protected call,
/// into memory that is given back here either way. The caller may raise.
fn dataOf(self: *ScriptRuntime, lua: *Lua, index: i32, data: *actions.Data, refusal: *lua_json.Refusal) error{Refused}!void {
    const value = lua.absIndex(index);
    var memory = std.heap.ArenaAllocator.init(self.allocator);
    var writing = Writing{ .memory = memory.allocator(), .entity_meta_ref = self.entity_meta_ref, .data = data, .refusal = refusal };
    lua.pushFunction(zlua.wrap(Writing.call));
    lua.pushLightUserdata(&writing);
    lua.pushValue(value);
    lua.protectedCall(.{ .args = 2, .results = 0 }) catch {
        refusal.set("{s}", .{lua.toString(-1) catch "out of memory"});
        lua.pop(1);
    };
    memory.deinit();
    if (!writing.done) return error.Refused;
}

/// The protected part of `dataOf`.
const Writing = struct {
    memory: std.mem.Allocator,
    entity_meta_ref: i32,
    data: *actions.Data,
    refusal: *lua_json.Refusal,
    done: bool = false,

    fn call(lua: *Lua) i32 {
        const self: *Writing = @ptrCast(@alignCast(@constCast(lua.toPointer(1) orelse return 0)));
        const text = lua_json.stringify(self.memory, lua, 2, self.entity_meta_ref, self.refusal) catch |err| {
            if (err == error.OutOfMemory) self.refusal.set("out of memory writing the data", .{});
            return 0;
        };
        if (text.len > actions.max_data_len) {
            self.refusal.set("the data is {d} bytes as JSON; an action carries at most {d}", .{ text.len, actions.max_data_len });
            return 0;
        }
        self.data.* = actions.Data.of(text);
        self.done = true;
        return 0;
    }
};

/// `zigame.net.on_action(name, fn)` -> a handle, as `zigame.on`. A script's
/// second handler for a name replaces its first.
pub fn luaOnAction(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, "zigame.net.on_action");
    const self = ScriptRuntime.fromState(lua);
    const instance = bindings.currentInstance(self, lua);
    const name = lua.checkString(1);
    if (name.len == 0 or name.len > actions.max_name_len) bindings.raise(lua, "zigame.net.on_action: a name is 1 to {d} bytes", .{actions.max_name_len});
    lua.checkType(2, .function);
    var marked: [handler_mark.len + actions.max_name_len]u8 = undefined;
    const full = markedName(&marked, name);
    for (self.listeners.items) |*listener| {
        if (listener.cancelled or listener.owner != instance or !std.mem.eql(u8, listener.name, full)) continue;
        _ = self.cancelHandle(listener.id);
    }
    lua.pushValue(2);
    const fn_ref = bindings.takeRefOn(lua);
    const id = self.addListener(instance, full, fn_ref) catch {
        self.dropRef(fn_ref);
        bindings.raise(lua, "out of memory registering a handler", .{});
    };
    bindings.pushHandle(self, lua, id);
    return 1;
}

fn markedName(buffer: *[handler_mark.len + actions.max_name_len]u8, name: []const u8) []const u8 {
    @memcpy(buffer[0..handler_mark.len], handler_mark);
    @memcpy(buffer[handler_mark.len..][0..name.len], name);
    return buffer[0 .. handler_mark.len + name.len];
}

// ─── Which handler ───────────────────────────────────────────────────────────

/// **The handler of `name` for a player's action**: the one its own script
/// registered, else the world's (a script no player owns). Never another
/// player's: its `self` is somebody else.
fn find(self: *const ScriptRuntime, name: []const u8, slot: u8) ?usize {
    var worlds: ?usize = null;
    for (self.listeners.items, 0..) |*listener, index| {
        if (listener.cancelled or listener.owner.failed) continue;
        if (!std.mem.startsWith(u8, listener.name, handler_mark)) continue;
        if (!std.mem.eql(u8, listener.name[handler_mark.len..], name)) continue;
        if (!self.world.isAlive(listener.owner.entity)) continue;
        const owner = player_slot.ownerOf(self.world, listener.owner.entity);
        if (owner == slot) return index;
        if (owner == 0 and worlds == null) worlds = index;
    }
    return worlds;
}

/// Whether some script here handles `name` for `slot`.
pub fn handles(self: *const ScriptRuntime, name: []const u8, slot: u8) bool {
    return find(self, name, slot) != null;
}

/// The name behind a hash from the wire, among the handlers here.
pub fn nameOf(self: *const ScriptRuntime, hash: u32) ?[]const u8 {
    for (self.listeners.items) |*listener| {
        if (listener.cancelled or !std.mem.startsWith(u8, listener.name, handler_mark)) continue;
        const name = listener.name[handler_mark.len..];
        if (actions.nameHash(name) == hash) return name;
    }
    return null;
}

// ─── The call ────────────────────────────────────────────────────────────────

/// What a call left behind.
pub const Outcome = struct {
    verdict: Verdict,
    /// What it changed in its script, when the caller asked to keep it and
    /// there is something (`takeBack` or `forget` it).
    memory: ?Memory = null,
};

/// What one handler call changed in its script.
pub const Memory = struct {
    /// Registry ref of the written-down values (`Values`).
    ref: i32 = zlua.no_ref,
    /// The timers, coroutines and listeners it started.
    first_id: u32,
    past_id: u32,
};

pub const How = struct {
    /// The caller may be refused later: the handler hears `action.predicted`,
    /// and what it changes is kept.
    predicted: bool = false,
};

/// **Run `action`'s handler**, or null when no script here has one. Refused —
/// it returned false, or raised — the script is as it was.
pub fn run(self: *ScriptRuntime, action: *const Action, how: How) ?Outcome {
    const index = find(self, action.name.slice(), action.slot) orelse return null;
    const instance = self.listeners.items[index].owner;
    const fn_ref = self.listeners.items[index].fn_ref;
    const lua = self.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    lua.checkStack(8) catch return .{ .verdict = Verdict.refuse("out of memory") };
    const first_id = self.next_id;
    const pending = self.pending.items.len;

    var values = Values{ .runtime = self, .instance = instance, .fn_ref = fn_ref };
    const remembered = values.protect(rememberBefore);
    if (values.left == 0 and !self.action_memory_full) {
        self.action_memory_full = true;
        log.warn("{s} holds more than {d} values: a refused action may leave some of what it changed there", .{ instance.path, max_values });
    }
    const memory_ref: i32 = if (remembered) values.ref else zlua.no_ref;

    lua.pushFunction(zlua.wrap(bindings.messageHandler));
    const handler = lua.getTop();
    self.pushRef(fn_ref);
    // A script at its memory cap raises here, and everything the action opened
    // (the world's journal) is to be shut again.
    const told = bindings.Handover.from(lua, &Telling{ .action = action, .predicted = how.predicted }, pushAction);
    if (told.failed or told.results(lua) == 0) {
        self.dropRef(memory_ref);
        return .{ .verdict = Verdict.refuse(if (told.failed) "out of memory" else "the data can't be read") };
    }
    const verdict: Verdict = if (!self.ask(instance, .event, 1, 2, handler))
        Verdict.refuse("an error in its script")
    else if (lua.typeOf(-2) == .boolean and !lua.toBoolean(-2))
        Verdict.refuse(if (lua.typeOf(-1) == .string) lua.toString(-1) catch "refused" else "refused")
    else
        .done;

    values.left = max_values;
    switch (verdict) {
        .done => {
            if (!how.predicted) {
                self.dropRef(memory_ref);
                return .{ .verdict = verdict };
            }
            const kept = remembered and values.protect(rememberAfter) and values.changed and isUnderCap(self);
            if (!kept) self.dropRef(memory_ref);
            if (!kept and self.next_id == first_id) return .{ .verdict = verdict };
            return .{ .verdict = verdict, .memory = .{ .ref = if (kept) memory_ref else zlua.no_ref, .first_id = first_id, .past_id = self.next_id } };
        },
        .refused => {
            // At once: what it emitted is unsaid, what it started never ran.
            self.dropPendingFrom(pending);
            if (remembered and values.protect(rememberAfter)) _ = values.protect(putBack);
            self.dropRef(memory_ref);
            self.cancelStarted(first_id, self.next_id);
            return .{ .verdict = verdict };
        },
    }
}

/// Whether everything kept for the scripts fits under their cap. What is above
/// it is spare for the engine's own calls, which nothing catches when they find
/// no memory, so nothing may stay there until a host has answered.
fn isUnderCap(self: *ScriptRuntime) bool {
    const limiter = &self.limiter;
    if (limiter.used > limiter.limit) self.lua.gcCollect();
    return limiter.used <= limiter.limit;
}

/// The host refused it after all: take back what the handler did to its
/// script. The memory is spent.
pub fn takeBack(self: *ScriptRuntime, memory: *Memory) void {
    if (memory.ref != zlua.no_ref) {
        var values = Values{ .runtime = self, .instance = null, .fn_ref = zlua.no_ref, .ref = memory.ref };
        _ = values.protect(putBack);
    }
    self.cancelStarted(memory.first_id, memory.past_id);
    forget(self, memory);
}

/// A call from before this one is about to be taken back (`earlier`): what
/// this one goes back to is what the script held before both.
pub fn forgetEarlier(self: *ScriptRuntime, memory: *const Memory, earlier: *const Memory) void {
    if (memory.ref == zlua.no_ref or earlier.ref == zlua.no_ref) return;
    var values = Values{ .runtime = self, .instance = null, .fn_ref = zlua.no_ref, .ref = memory.ref, .earlier = earlier.ref };
    _ = values.protect(forgetInValues);
}

/// The host confirmed it: nothing to take back any more.
pub fn forget(self: *ScriptRuntime, memory: *Memory) void {
    self.dropRef(memory.ref);
    memory.ref = zlua.no_ref;
}

const Telling = struct { action: *const Action, predicted: bool };

/// The table a handler gets, or nothing when its data is not JSON a script can
/// have. In a protected call (`run`): it may raise.
fn pushAction(lua: *Lua, telling: *const Telling) i32 {
    const action = telling.action;
    lua.createTable(0, 10);
    if (action.data.len > 0) {
        if (!pushData(ScriptRuntime.fromState(lua), action.data.slice())) return 0;
        lua.setField(-2, "data");
    }
    pushAbout(lua, action);
    lua.pushInteger(action.seed());
    lua.setField(-2, "seed");
    lua.pushInteger(@intCast(@min(action.tick, std.math.maxInt(i64))));
    lua.setField(-2, "tick");
    lua.pushNumber(@as(f64, @floatFromInt(action.late)) / 60.0);
    lua.setField(-2, "late");
    lua.pushBoolean(telling.predicted);
    lua.setField(-2, "predicted");
    return 1;
}

/// The part of the table an event about the action has too: its name, number,
/// slot, target and the player's entity.
fn pushAbout(lua: *Lua, action: *const Action) void {
    const self = ScriptRuntime.fromState(lua);
    _ = lua.pushString(action.name.slice());
    lua.setField(-2, "name");
    lua.pushInteger(action.number);
    lua.setField(-2, "number");
    lua.pushInteger(action.slot);
    lua.setField(-2, "slot");
    if (action.target) |target| {
        if (self.world.isAlive(target)) {
            bindings.pushEntityHandle(self, lua, target);
            lua.setField(-2, "target");
        }
    }
    if (player_slot.playerOf(self.world, action.slot)) |player| {
        bindings.pushEntityHandle(self, lua, player);
        lua.setField(-2, "player");
    }
}

fn pushData(self: *ScriptRuntime, text: []const u8) bool {
    if (json_depth.exceeds(text, json_depth.max_depth)) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, text, .{}) catch return false;
    defer parsed.deinit();
    var refusal = lua_json.Refusal{};
    lua_json.pushProtected(self.lua, &parsed.value, &refusal) catch return false;
    return true;
}

/// Tell the scripts what the host decided about an action of this machine's
/// player: `action_confirmed` or `action_refused` (with `reason`).
pub fn queueDecision(self: *ScriptRuntime, action: *const Action, refusal: ?*const actions.Reason) void {
    const event: []const u8 = if (refusal != null) "action_refused" else "action_confirmed";
    if (!self.hasListener(event)) return;
    const payload_ref = bindings.payloadOf(self, &Decision{ .action = action, .refusal = refusal }, pushDecision) orelse return;
    self.queueEvent(event, payload_ref) catch self.dropRef(payload_ref);
}

const Decision = struct { action: *const Action, refusal: ?*const actions.Reason };

fn pushDecision(lua: *Lua, decision: *const Decision) void {
    lua.createTable(0, 6);
    pushAbout(lua, decision.action);
    const reason = decision.refusal orelse return;
    _ = lua.pushString(reason.slice());
    lua.setField(-2, "reason");
}

// ─── What a script held ──────────────────────────────────────────────────────

/// The written-down values of one call, as a Lua table in the registry:
///
///   [1] the tables: live, before, after, live, before, after …
///   [2] the shared locals: function, index, before, after, function …
///
/// where before and after are copies. Built and used inside protected calls,
/// and only kept under the script's memory cap (`isUnderCap`), so a script that
/// is at it loses its undo, never the process.
const Values = struct {
    runtime: *ScriptRuntime,
    /// Whose (null: only `putBack` and `forgetInValues`).
    instance: ?*Instance,
    fn_ref: i32,
    ref: i32 = zlua.no_ref,
    /// The values of a call before it (`forgetInValues`).
    earlier: i32 = zlua.no_ref,
    /// Values it may still look at.
    left: usize = max_values,
    /// `rememberAfter` found something the handler changed.
    changed: bool = false,
    /// Tables `putBack` has done, so one reached twice moves once.
    done: [64]?*const anyopaque = @splat(null),
    done_count: usize = 0,

    fn protect(self: *Values, comptime body: fn (lua: *Lua, self: *Values) void) bool {
        const Thunk = struct {
            fn call(lua: *Lua) i32 {
                const pointer = lua.toPointer(1) orelse return 0;
                const values: *Values = @ptrCast(@alignCast(@constCast(pointer)));
                body(lua, values);
                return 0;
            }
        };
        const lua = self.runtime.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        // The engine's own work: it may spend the reserve above the cap for as
        // long as it takes.
        const strict = self.runtime.limiter.strict;
        self.runtime.limiter.strict = false;
        defer self.runtime.limiter.strict = strict;
        lua.pushFunction(zlua.wrap(Thunk.call));
        lua.pushLightUserdata(self);
        lua.protectedCall(.{ .args = 1, .results = 0 }) catch return false;
        return true;
    }
};

const tables_index = 1;
const locals_index = 2;

fn rememberBefore(lua: *Lua, self: *Values) void {
    lua.checkStackErr(16, "an action's memory");
    lua.createTable(2, 0);
    const memory = lua.getTop();
    lua.newTable();
    const seen = lua.getTop();

    // The tables: `self`, then the script's own globals.
    lua.createTable(6, 0);
    const tables = lua.getTop();
    const instance = self.instance.?;
    for ([_]i32{ instance.self_ref, instance.env_ref }, 0..) |ref, index| {
        bindings.pushRefOn(lua, ref);
        if (lua.typeOf(-1) != .table) {
            lua.pop(1);
            continue;
        }
        const slot: i32 = @intCast(index * 3);
        pushTableCopy(lua, self, lua.getTop(), seen, 0);
        lua.setIndexRaw(tables, slot + 2);
        lua.setIndexRaw(tables, slot + 1);
    }
    lua.setIndexRaw(memory, tables_index);

    // The locals: the handler's, then those of every function they, and the
    // script's globals, name.
    lua.newTable();
    const locals = lua.getTop();
    var walk = Functions{ .values = self, .seen = seen, .locals = locals };
    bindings.pushRefOn(lua, self.fn_ref);
    walk.visit(lua, lua.getTop());
    lua.pop(1);
    bindings.pushRefOn(lua, instance.env_ref);
    if (lua.typeOf(-1) == .table) {
        const env = lua.getTop();
        lua.pushNil();
        while (lua.next(env)) {
            if (lua.typeOf(-1) == .function) walk.visit(lua, lua.getTop());
            lua.pop(1);
        }
    }
    lua.pop(1);
    lua.setIndexRaw(memory, locals_index);
    lua.pushValue(memory);
    self.ref = bindings.takeRefOn(lua);
}

/// The walk over the functions a handler can reach by name, writing down each
/// local they share once.
const Functions = struct {
    values: *Values,
    /// Stack index of the originals → copies map.
    seen: i32,
    /// Stack index of the list the locals go into.
    locals: i32,
    count: i32 = 0,
    functions: [max_functions]?*const anyopaque = @splat(null),
    function_count: usize = 0,
    cells: [max_functions * 2]?*anyopaque = @splat(null),
    cell_count: usize = 0,

    fn visit(self: *Functions, lua: *Lua, function: i32) void {
        if (lua.isCFunction(function)) return;
        const pointer = lua.toPointer(function);
        if (std.mem.indexOfScalar(?*const anyopaque, self.functions[0..self.function_count], pointer) != null) return;
        if (self.function_count == max_functions) return;
        self.functions[self.function_count] = pointer;
        self.function_count += 1;
        lua.checkStackErr(12, "an action's memory");
        var index: i32 = 1;
        while (true) : (index += 1) {
            const name = lua.getUpvalue(function, index) catch break;
            defer lua.pop(1);
            if (std.mem.eql(u8, name, "_ENV")) continue;
            const cell = lua.upvalueId(function, index);
            if (std.mem.indexOfScalar(?*anyopaque, self.cells[0..self.cell_count], cell) != null) continue;
            if (self.cell_count == self.cells.len) continue;
            self.cells[self.cell_count] = cell;
            self.cell_count += 1;
            if (lua.typeOf(-1) == .function) {
                self.visit(lua, lua.getTop());
                continue;
            }
            const value = lua.getTop();
            lua.pushValue(function);
            lua.setIndexRaw(self.locals, self.count + 1);
            lua.pushInteger(index);
            lua.setIndexRaw(self.locals, self.count + 2);
            pushCopy(lua, self.values, value, self.seen, 0);
            lua.setIndexRaw(self.locals, self.count + 3);
            self.count += 4;
        }
    }
};

fn rememberAfter(lua: *Lua, self: *Values) void {
    lua.checkStackErr(16, "an action's memory");
    bindings.pushRefOn(lua, self.ref);
    const memory = lua.getTop();
    lua.newTable();
    const seen = lua.getTop();
    _ = lua.getIndexRaw(memory, tables_index);
    const tables = lua.getTop();
    for (0..2) |index| {
        const slot: i32 = @intCast(index * 3);
        if (lua.getIndexRaw(tables, slot + 1) == .table) {
            pushTableCopy(lua, self, lua.getTop(), seen, 0);
            const after = lua.getTop();
            _ = lua.getIndexRaw(tables, slot + 2);
            if (!self.changed and !sameContent(lua, lua.getTop(), after, 0)) self.changed = true;
            lua.pop(1);
            lua.setIndexRaw(tables, slot + 3);
        }
        lua.pop(1);
    }
    _ = lua.getIndexRaw(memory, locals_index);
    const locals = lua.getTop();
    var slot: i32 = 0;
    while (true) : (slot += 4) {
        if (lua.getIndexRaw(locals, slot + 1) != .function) {
            lua.pop(1);
            break;
        }
        const function = lua.getTop();
        _ = lua.getIndexRaw(locals, slot + 2);
        const index: i32 = @intCast(lua.toInteger(-1) catch 0);
        lua.pop(1);
        _ = lua.getUpvalue(function, index) catch {
            lua.pop(1);
            continue;
        };
        pushCopy(lua, self, lua.getTop(), seen, 0);
        const after = lua.getTop();
        _ = lua.getIndexRaw(locals, slot + 3);
        if (!self.changed and !sameContent(lua, lua.getTop(), after, 0)) self.changed = true;
        lua.pop(1);
        lua.setIndexRaw(locals, slot + 4);
        lua.pop(2);
    }
}

/// Push a copy of the value at `index`: a plain table by its contents,
/// everything else (a number, a text, an entity, a function) as it is.
fn pushCopy(lua: *Lua, self: *Values, index: i32, seen: i32, depth: u32) void {
    if (lua.typeOf(index) != .table or depth >= max_depth or self.left == 0 or hasMetatable(lua, index)) {
        lua.pushValue(index);
        return;
    }
    pushTableCopy(lua, self, index, seen, depth);
}

/// Push a copy of the table at `index` whatever its metatable (`self` has one).
fn pushTableCopy(lua: *Lua, self: *Values, index: i32, seen: i32, depth: u32) void {
    lua.checkStackErr(10, "an action's memory");
    const source = lua.absIndex(index);
    lua.pushValue(source);
    if (lua.getTableRaw(seen) == .table) return;
    lua.pop(1);
    lua.newTable();
    const copy = lua.getTop();
    lua.pushValue(source);
    lua.pushValue(copy);
    lua.setTableRaw(seen);
    lua.pushNil();
    while (lua.next(source)) {
        if (self.left == 0) {
            lua.pop(2);
            return;
        }
        self.left -= 1;
        const value = lua.getTop();
        lua.pushValue(value - 1);
        pushCopy(lua, self, value, seen, depth + 1);
        lua.setTableRaw(copy);
        lua.pop(1);
    }
}

fn hasMetatable(lua: *Lua, index: i32) bool {
    lua.getMetatable(index) catch return false;
    lua.pop(1);
    return true;
}

/// Whether two values read the same: tables without a metatable by what is in
/// them.
fn sameContent(lua: *Lua, left: i32, right: i32, depth: u32) bool {
    if (lua.equalRaw(left, right)) return true;
    if (lua.typeOf(left) != .table or lua.typeOf(right) != .table or depth >= max_depth) return false;
    if (hasMetatable(lua, left) or hasMetatable(lua, right)) return sameHandle(lua, left, right);
    lua.checkStackErr(8, "an action's memory");
    var count: usize = 0;
    lua.pushNil();
    while (lua.next(left)) {
        const value = lua.getTop();
        lua.pushValue(value - 1);
        _ = lua.getTableRaw(right);
        const same = sameContent(lua, value, lua.getTop(), depth + 1);
        lua.pop(2);
        if (!same) {
            lua.pop(1);
            return false;
        }
        count += 1;
    }
    lua.pushNil();
    while (lua.next(right)) {
        lua.pop(1);
        if (count == 0) {
            lua.pop(1);
            return false;
        }
        count -= 1;
    }
    return count == 0;
}

/// Two entity handles (or two timer handles) are the same one when their ids are.
fn sameHandle(lua: *Lua, left: i32, right: i32) bool {
    _ = lua.pushString("id");
    _ = lua.getTableRaw(left);
    _ = lua.pushString("id");
    _ = lua.getTableRaw(right);
    defer lua.pop(2);
    return lua.typeOf(-1) == .number and lua.equalRaw(-1, -2);
}

fn putBack(lua: *Lua, self: *Values) void {
    lua.checkStackErr(16, "an action's memory");
    bindings.pushRefOn(lua, self.ref);
    const memory = lua.getTop();
    if (lua.typeOf(memory) != .table) return;
    _ = lua.getIndexRaw(memory, tables_index);
    const tables = lua.getTop();
    for (0..2) |index| {
        const slot: i32 = @intCast(index * 3);
        _ = lua.getIndexRaw(tables, slot + 1);
        const live = lua.getTop();
        _ = lua.getIndexRaw(tables, slot + 2);
        _ = lua.getIndexRaw(tables, slot + 3);
        if (lua.typeOf(live) == .table and lua.typeOf(live + 1) == .table and lua.typeOf(live + 2) == .table) {
            putBackTable(lua, self, live, live + 1, live + 2, 0);
        }
        lua.pop(3);
    }
    _ = lua.getIndexRaw(memory, locals_index);
    const locals = lua.getTop();
    var slot: i32 = 0;
    while (true) : (slot += 4) {
        if (lua.getIndexRaw(locals, slot + 1) != .function) {
            lua.pop(1);
            break;
        }
        const function = lua.getTop();
        _ = lua.getIndexRaw(locals, slot + 2);
        const index: i32 = @intCast(lua.toInteger(-1) catch 0);
        lua.pop(1);
        _ = lua.getUpvalue(function, index) catch {
            lua.pop(1);
            continue;
        };
        const live = lua.getTop();
        _ = lua.getIndexRaw(locals, slot + 3);
        _ = lua.getIndexRaw(locals, slot + 4);
        if (pushOlder(lua, self, live, live + 1, live + 2, 0)) {
            _ = lua.setUpvalue(function, index) catch lua.pop(1);
        }
        lua.setTop(function - 1);
    }
}

/// Take what the earlier call changed out of both copies of this one, the one
/// before it and the one after it, as it is taken out of the script itself.
fn forgetInValues(lua: *Lua, self: *Values) void {
    lua.checkStackErr(20, "an action's memory");
    bindings.pushRefOn(lua, self.ref);
    const memory = lua.getTop();
    bindings.pushRefOn(lua, self.earlier);
    const first = lua.getTop();
    if (lua.typeOf(memory) != .table or lua.typeOf(first) != .table) return;
    _ = lua.getIndexRaw(memory, tables_index);
    const tables = lua.getTop();
    _ = lua.getIndexRaw(first, tables_index);
    const first_tables = lua.getTop();
    for (0..2) |index| {
        const slot: i32 = @intCast(index * 3);
        const top = lua.getTop();
        defer lua.setTop(top);
        _ = lua.getIndexRaw(tables, slot + 1);
        _ = lua.getIndexRaw(first_tables, slot + 1);
        // Another script's, or that script loaded anew.
        if (lua.typeOf(-1) != .table or !lua.equalRaw(-1, -2)) continue;
        _ = lua.getIndexRaw(first_tables, slot + 2);
        const was = lua.getTop();
        _ = lua.getIndexRaw(first_tables, slot + 3);
        const then = lua.getTop();
        if (lua.typeOf(was) != .table or lua.typeOf(then) != .table) continue;
        for ([_]i32{ slot + 2, slot + 3 }) |copy| {
            if (lua.getIndexRaw(tables, copy) == .table) putBackTable(lua, self, lua.getTop(), was, then, 0);
            lua.pop(1);
        }
    }
    _ = lua.getIndexRaw(memory, locals_index);
    const locals = lua.getTop();
    _ = lua.getIndexRaw(first, locals_index);
    const first_locals = lua.getTop();
    var slot: i32 = 0;
    while (true) : (slot += 4) {
        const top = lua.getTop();
        defer lua.setTop(top);
        const cell = localAt(lua, locals, slot) orelse break;
        const found = blk: {
            var other: i32 = 0;
            while (localAt(lua, first_locals, other)) |one| : (other += 4) {
                if (one == cell) break :blk other;
            }
            continue;
        };
        _ = lua.getIndexRaw(first_locals, found + 3);
        const was = lua.getTop();
        _ = lua.getIndexRaw(first_locals, found + 4);
        const then = lua.getTop();
        for ([_]i32{ slot + 3, slot + 4 }) |copy| {
            _ = lua.getIndexRaw(locals, copy);
            if (pushOlder(lua, self, lua.getTop(), was, then, 0)) lua.setIndexRaw(locals, copy);
            lua.setTop(then);
        }
    }
}

/// The shared local written down at `slot` of `locals`, null past the last.
fn localAt(lua: *Lua, locals: i32, slot: i32) ?*anyopaque {
    const top = lua.getTop();
    defer lua.setTop(top);
    if (lua.getIndexRaw(locals, slot + 1) != .function) return null;
    _ = lua.getIndexRaw(locals, slot + 2);
    return lua.upvalueId(top + 1, @intCast(lua.toInteger(-1) catch return null));
}

/// Every key the handler changed in the table at `live`.
fn putBackTable(lua: *Lua, self: *Values, live: i32, before: i32, after: i32, depth: u32) void {
    const pointer = lua.toPointer(live);
    if (std.mem.indexOfScalar(?*const anyopaque, self.done[0..self.done_count], pointer) != null) return;
    if (self.done_count < self.done.len) {
        self.done[self.done_count] = pointer;
        self.done_count += 1;
    }
    if (depth >= max_depth) return;
    lua.checkStackErr(12, "an action's memory");
    // What was there before, changed or gone since.
    lua.pushNil();
    while (lua.next(before)) {
        const key = lua.getTop() - 1;
        putBackKey(lua, self, live, after, key, key + 1, depth);
        lua.pop(1);
    }
    // What is new since.
    lua.pushNil();
    while (lua.next(after)) {
        const key = lua.getTop() - 1;
        lua.pushValue(key);
        const added = lua.getTableRaw(before) == .nil;
        lua.pop(1);
        if (added) {
            lua.pushNil();
            putBackKey(lua, self, live, after, key, lua.getTop(), depth);
            lua.pop(1);
        }
        lua.pop(1);
    }
}

/// One key: `was` is its value before (nil for none). The stack is left as it
/// was.
fn putBackKey(lua: *Lua, self: *Values, live: i32, after: i32, key: i32, was: i32, depth: u32) void {
    const top = lua.getTop();
    defer lua.setTop(top);
    lua.pushValue(key);
    _ = lua.getTableRaw(after);
    const then = lua.getTop();
    lua.pushValue(key);
    _ = lua.getTableRaw(live);
    const now = lua.getTop();
    if (!pushOlder(lua, self, now, was, then, depth)) return;
    const older = lua.getTop();
    lua.pushValue(key);
    lua.pushValue(older);
    lua.setTableRaw(live);
}

/// Push what the value `now` becomes with the change from `was` to `then`
/// taken out of it, or push nothing and answer false when it stays.
fn pushOlder(lua: *Lua, self: *Values, now: i32, was: i32, then: i32, depth: u32) bool {
    if (lua.equalRaw(was, then)) return false;
    const kinds = .{ lua.typeOf(now), lua.typeOf(was), lua.typeOf(then) };
    if (kinds[0] == .number and kinds[1] == .number and kinds[2] == .number) {
        if (lua.isInteger(now) and lua.isInteger(was) and lua.isInteger(then)) {
            const step = (lua.toInteger(then) catch 0) -% (lua.toInteger(was) catch 0);
            lua.pushInteger((lua.toInteger(now) catch 0) -% step);
        } else {
            const older = (lua.toNumber(now) catch 0) - ((lua.toNumber(then) catch 0) - (lua.toNumber(was) catch 0));
            lua.pushNumber(if (std.math.isFinite(older)) older else lua.toNumber(was) catch 0);
        }
        return true;
    }
    if (kinds[0] == .table and kinds[1] == .table and kinds[2] == .table and !hasMetatable(lua, now) and !hasMetatable(lua, was) and !hasMetatable(lua, then)) {
        putBackTable(lua, self, now, was, then, depth + 1);
        return false;
    }
    if (sameContent(lua, was, then, 0)) return false;
    if (!sameContent(lua, now, then, 0)) return false;
    lua.pushValue(was);
    return true;
}

test {
    _ = @import("action_calls_tests.zig");
}
