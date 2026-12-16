//! The scripts' state, captured and put back: `self.state`, a chunk's globals
//! and upvalues, timers, listeners, queued events, `math.random`'s next
//! numbers, and the instances themselves — so a re-simulation from the
//! capture is the same game as the first run.
const std = @import("std");
const zlua = @import("zlua");
const support = @import("test_support.zig");
const snapshot_mod = @import("snapshot.zig");

const Harness = support.Harness;
const Entity = support.Entity;
const Snapshot = snapshot_mod.Snapshot;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const counter_script =
    \\local ticks = 0
    \\local history = {}
    \\function on_start(self)
    \\  self.state.count = 0
    \\  self.state.name = "start"
    \\  self.state.nested = { a = 1, list = { 1, 2, 3 } }
    \\  self.state.fired = 0
    \\  self.state.pings = 0
    \\  self.state.other = zigame.world.find("Other")
    \\  zigame.every(0.1, function() self.state.fired = self.state.fired + 1 end)
    \\  zigame.on("ping", function(event) self.state.pings = self.state.pings + 1 end)
    \\end
    \\function on_update(self, dt)
    \\  ticks = ticks + 1
    \\  history[#history + 1] = ticks
    \\  self.state.count = self.state.count + 1
    \\  self.state.history_len = #history
    \\  self.state.ticks = ticks
    \\  self.state.roll = math.random(1, 1000000)
    \\  self.state.nested.list[#self.state.nested.list + 1] = ticks
    \\  global_count = (global_count or 0) + 1
    \\  self.state.global_count = global_count
    \\  if self.state.count % 3 == 0 then zigame.emit("ping") end
    \\end
;

/// `self.state[key]` of the script on `entity`, as a number.
fn stateNumber(harness: *Harness, entity: Entity, key: [:0]const u8) !f64 {
    const runtime = harness.runtime;
    const lua = runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    const instance = runtime.find(entity) orelse return error.NoInstance;
    runtime.pushRef(instance.self_ref);
    if (lua.getField(-1, "state") != .table) return error.NoState;
    _ = lua.getField(-1, key);
    return lua.toNumber(-1) catch error.NotANumber;
}

fn stateString(harness: *Harness, entity: Entity, key: [:0]const u8) ![]const u8 {
    const runtime = harness.runtime;
    const lua = runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    const instance = runtime.find(entity) orelse return error.NoInstance;
    runtime.pushRef(instance.self_ref);
    if (lua.getField(-1, "state") != .table) return error.NoState;
    _ = lua.getField(-1, key);
    const text = lua.toString(-1) catch return error.NotAString;
    // Copied out: the stack is unwound on return.
    return std.testing.allocator.dupe(u8, text);
}

/// `self.state.other.id`: the entity a handle in the state points at.
fn stateEntityId(harness: *Harness, entity: Entity) !u32 {
    const runtime = harness.runtime;
    const lua = runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    const instance = runtime.find(entity) orelse return error.NoInstance;
    runtime.pushRef(instance.self_ref);
    _ = lua.getField(-1, "state");
    if (lua.getField(-1, "other") != .table) return error.NotAHandle;
    _ = lua.getField(-1, "id");
    return @intCast(lua.toInteger(-1) catch return error.NotANumber);
}

const Rolls = std.ArrayList(f64);

fn run(harness: *Harness, entity: Entity, frames: u32, rolls: ?*Rolls) !void {
    var index: u32 = 0;
    while (index < frames) : (index += 1) {
        harness.runtime.update(0.05);
        try harness.expectNoErrors();
        if (rolls) |list| try list.append(allocator, try stateNumber(harness, entity, "roll"));
    }
}

test "a restored script continues exactly as the first run did: state, upvalues, globals, timers, listeners, random" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/counter.lua", counter_script);
    _ = try harness.world.createNamedEntity("Other");
    const counter = try harness.spawnScript("Counter", "scripts/counter.lua");

    try run(&harness, counter, 10, null);
    var snapshot = try Snapshot.capture(allocator, harness.runtime);
    defer snapshot.deinit(harness.runtime);
    try expectEqual(@as(usize, 0), snapshot.warnings.len);
    try expect(snapshot.len() > 0);
    try expectEqual(@as(f64, 10), try stateNumber(&harness, counter, "count"));

    // The first timeline: ten more frames.
    var first: Rolls = .empty;
    defer first.deinit(allocator);
    try run(&harness, counter, 10, &first);
    const count_after = try stateNumber(&harness, counter, "count");
    const ticks_after = try stateNumber(&harness, counter, "ticks");
    const history_after = try stateNumber(&harness, counter, "history_len");
    const fired_after = try stateNumber(&harness, counter, "fired");
    const pings_after = try stateNumber(&harness, counter, "pings");
    const global_after = try stateNumber(&harness, counter, "global_count");
    try expectEqual(@as(f64, 20), count_after);
    try expectEqual(@as(f64, 20), ticks_after);
    try expect(fired_after >= 8);
    try expect(pings_after >= 5);

    // Back to frame ten, then the same ten frames again.
    try snapshot.restore(harness.runtime);
    try expectEqual(@as(f64, 10), try stateNumber(&harness, counter, "count"));
    try expectEqual(@as(f64, 10), try stateNumber(&harness, counter, "ticks"));
    try expectEqual(@as(f64, 10), try stateNumber(&harness, counter, "history_len"));
    try expectEqual(@as(f64, 10), try stateNumber(&harness, counter, "global_count"));
    const name = try stateString(&harness, counter, "name");
    defer allocator.free(name);
    try std.testing.expectEqualStrings("start", name);
    try expectEqual(harness.runtime.find(counter).?.entity, counter);
    try expectEqual(@as(u32, 0), try stateEntityId(&harness, counter));

    var second: Rolls = .empty;
    defer second.deinit(allocator);
    try run(&harness, counter, 10, &second);
    try expectEqual(count_after, try stateNumber(&harness, counter, "count"));
    try expectEqual(ticks_after, try stateNumber(&harness, counter, "ticks"));
    try expectEqual(history_after, try stateNumber(&harness, counter, "history_len"));
    try expectEqual(fired_after, try stateNumber(&harness, counter, "fired"));
    try expectEqual(pings_after, try stateNumber(&harness, counter, "pings"));
    try expectEqual(global_after, try stateNumber(&harness, counter, "global_count"));
    // `math.random` drew the very same numbers the second time.
    try std.testing.expectEqualSlices(f64, first.items, second.items);
    // The capture can be restored more than once.
    try snapshot.restore(harness.runtime);
    try expectEqual(@as(f64, 10), try stateNumber(&harness, counter, "count"));
}

test "an instance made after the capture is dropped on restore, and one destroyed after it comes back" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/counter.lua", counter_script);
    try harness.write("scripts/marker.lua",
        \\function on_start(self) self.state.born = true end
        \\function on_destroy(self) destroyed_ran = true end
    );
    _ = try harness.world.createNamedEntity("Other");
    const counter = try harness.spawnScript("Counter", "scripts/counter.lua");
    try run(&harness, counter, 3, null);
    var snapshot = try Snapshot.capture(allocator, harness.runtime);
    defer snapshot.deinit(harness.runtime);

    // A new scripted entity appears, and the counter's entity dies.
    const late = try harness.spawnScript("Late", "scripts/marker.lua");
    harness.world.destroyEntity(counter);
    try run(&harness, late, 2, null);
    try expect(harness.runtime.find(late) != null);
    try expect(harness.runtime.find(counter) == null);

    // Restore: the world is the snapshot's business; here the counter's
    // entity is made alive again first, as the world restore would do.
    try harness.world.createEntityWithId(counter);
    try snapshot.restore(harness.runtime);
    try expect(harness.runtime.find(late) == null);
    const back = harness.runtime.find(counter) orelse return error.InstanceMissing;
    try expect(back.started);
    try expectEqual(@as(f64, 3), try stateNumber(&harness, counter, "count"));
    // `on_destroy` did not run for the dropped instance: it never existed here.
    const lua = harness.runtime.lua;
    try expectEqual(zlua.LuaType.nil, lua.getGlobal("destroyed_ran"));
    lua.pop(1);
    // Its world entity is still there for the world snapshot to settle;
    // the runtime simply has no instance for it until the next sync.
    try expect(harness.world.isAlive(late));
}

test "a coroutine cannot be rolled back: the capture says so, naming the script" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/waiter.lua",
        \\function on_start(self)
        \\  zigame.spawn(function() zigame.wait(5) self.state.done = true end)
        \\end
    );
    const waiter = try harness.spawnScript("Waiter", "scripts/waiter.lua");
    try run(&harness, waiter, 2, null);
    var snapshot = try Snapshot.capture(allocator, harness.runtime);
    defer snapshot.deinit(harness.runtime);
    try expectEqual(@as(usize, 1), snapshot.warnings.len);
    try std.testing.expectEqualStrings("scripts/waiter.lua", snapshot.warnings[0].path);
    try expect(std.mem.indexOf(u8, snapshot.warnings[0].text, "coroutine") != null);
    try snapshot.restore(harness.runtime);
    try expectEqual(@as(usize, 0), harness.runtime.coroutines.items.len);
}

test "bytes that are not a capture are refused" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var snapshot = try Snapshot.capture(allocator, harness.runtime);
    defer snapshot.deinit(harness.runtime);
    const cut = Snapshot{ .allocator = allocator, .bytes = snapshot.bytes[0..3], .refs_ref = snapshot.refs_ref, .ref_count = 0, .warnings = &.{} };
    try std.testing.expectError(error.Malformed, cut.restore(harness.runtime));
}
