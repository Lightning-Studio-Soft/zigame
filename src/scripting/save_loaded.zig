//! **`zigame.save.on_load(fn)`** (docs/SCRIPTING.md -> "Saving the game"): once
//! a saved game is back, every script that asked is told what the save said.
//! It is how a game brings its own data forward: the engine brings its files
//! forward and knows its own old names, and only the game knows that its
//! `coins` are `gold` since its version 2.
//!
//! **When.** The load is over: the variables, the entities and every
//! `self.state` hold what the save had, and no script has run since. A script
//! that starts with the next frame, its entity having come with the save,
//! hears it right after its `on_start`.
//!
//! **What.** One table, the same for every script, made the first time one
//! listens (a game that never asks pays a copy of the text):
//!
//! | member | |
//! | --- | --- |
//! | `version` | the game's own `version` in project.json when it was saved, or nil |
//! | `engine` | the zigame that wrote it |
//! | `scene`, `playtime` | as in the file |
//! | `variables` | each game variable by name: a number, a text or true/false |
//! | `entities` | each saved entity: `id`, `parent` (its id now), `key`, `name`, `components`, `state` |
//!
//! An id is the one the entity has now. A component and its fields have
//! today's names (`ecs/old_name.zig`), and a format older than today's is
//! brought forward first (`project/formats.zig`).
//!
//! A listener is one of the runtime's own (`ScriptRuntime.addListener`), under
//! a name `zigame.emit` has no use for: so its script's end, a hot reload,
//! `cancel` and a rollback's snapshot treat it as any other.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const old_names = @import("../scene/old_names.zig");
const runtime_mod = @import("runtime.zig");

const Lua = zlua.Lua;
const Allocator = std.mem.Allocator;
const Entity = core.ecs.Entity;
const EntityMapping = core.save.format.EntityMapping;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const log = @import("../util/log.zig").scoped(.script);

/// The name its listeners are kept under.
pub const event = "zigame.save.on_load";

/// A save that was just loaded, until every script it concerns has heard.
pub const Loaded = struct {
    text: []u8,
    /// The ids the load changed.
    moved: []EntityMapping,
    /// The table made of it; `no_ref` until a script listens.
    table_ref: i32 = zlua.no_ref,
    /// Its table could not be made: said once.
    failed: bool = false,

    pub fn init(allocator: Allocator, text: []const u8, moved: []const EntityMapping) error{OutOfMemory}!Loaded {
        const copy = try allocator.dupe(u8, text);
        errdefer allocator.free(copy);
        return .{ .text = copy, .moved = try allocator.dupe(EntityMapping, moved) };
    }

    pub fn deinit(self: *Loaded, runtime: *ScriptRuntime) void {
        runtime.dropRef(self.table_ref);
        runtime.allocator.free(self.text);
        runtime.allocator.free(self.moved);
        self.* = undefined;
    }

    /// The table, made on the first call; null when the text is no save.
    pub fn table(self: *Loaded, runtime: *ScriptRuntime) ?i32 {
        if (self.table_ref != zlua.no_ref) return self.table_ref;
        if (self.failed) return null;
        self.make(runtime) catch |err| {
            self.failed = true;
            log.warn("zigame.save.on_load: the save cannot be told to the scripts ({s})", .{@errorName(err)});
            return null;
        };
        return self.table_ref;
    }

    fn make(self: *Loaded, runtime: *ScriptRuntime) !void {
        var arena_state: std.heap.ArenaAllocator = .init(runtime.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const document = try core.save.format.parse(arena, try old_names.current(arena, runtime.registry, .entities, self.text));
        var live: std.AutoHashMapUnmanaged(Entity, Entity) = .empty;
        for (self.moved) |pair| {
            const slot = try live.getOrPut(arena, pair.saved);
            if (!slot.found_existing) slot.value_ptr.* = pair.live;
        }
        // Room for the deepest state a save holds, a few slots a level.
        try runtime.lua.checkStack(4 * @as(i32, runtime_mod.state_load_depth) + 16);
        push(runtime.lua, document.object, &live);
        self.table_ref = runtime.takeRef();
    }
};

/// The table `saved` of a listener, left on top of `lua`'s stack.
fn push(lua: *Lua, document: ObjectMap, live: *const std.AutoHashMapUnmanaged(Entity, Entity)) void {
    lua.newTable();
    for ([_][:0]const u8{ "version", "engine", "scene", "playtime" }) |name| {
        runtime_mod.pushJsonValue(lua, document.get(name) orelse .null, 0);
        lua.setField(-2, name);
    }

    lua.newTable();
    if (objectIn(document, "variables")) |variables| for (listIn(variables, "vars")) |row| {
        if (row != .object) continue;
        const name = textIn(row.object, "name") orelse continue;
        const kind = textIn(row.object, "kind") orelse "number";
        _ = lua.pushString(name);
        runtime_mod.pushJsonValue(lua, row.object.get(kind) orelse .null, 0);
        lua.setTable(-3);
    };
    lua.setField(-2, "variables");

    const states = objectIn(document, "script_states");
    lua.newTable();
    var place: i32 = 0;
    for (listIn(document, "entities")) |row| {
        if (row != .object) continue;
        const saved_id = idIn(row.object, "id") orelse continue;
        lua.newTable();
        lua.pushInteger(live.get(saved_id) orelse saved_id);
        lua.setField(-2, "id");
        if (idIn(row.object, "parent")) |parent| {
            lua.pushInteger(live.get(parent) orelse parent);
            lua.setField(-2, "parent");
        }
        for ([_][:0]const u8{ "key", "name", "components" }) |name| {
            runtime_mod.pushJsonValue(lua, row.object.get(name) orelse .null, 0);
            lua.setField(-2, name);
        }
        var buffer: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&buffer, "{d}", .{saved_id}) catch unreachable;
        if (if (states) |map| map.get(key) else null) |state| {
            runtime_mod.pushJsonValue(lua, state, 0);
            lua.setField(-2, "state");
        }
        place += 1;
        lua.setIndexRaw(-2, place);
    }
    lua.setField(-2, "entities");
}

fn listIn(object: ObjectMap, key: []const u8) []const Value {
    const value = object.get(key) orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

fn objectIn(object: ObjectMap, key: []const u8) ?ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn textIn(object: ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn idIn(object: ObjectMap, key: []const u8) ?Entity {
    const value = object.get(key) orelse return null;
    return if (value == .integer) std.math.cast(Entity, value.integer) else null;
}
