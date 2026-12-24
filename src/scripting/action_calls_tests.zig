//! Predicted actions in Lua: which handler runs, what it is told, and that a
//! refused one leaves its script as it was.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const support = @import("test_support.zig");
const action_calls = @import("action_calls.zig");
const actions = @import("../net/actions.zig");

const Harness = support.Harness;
const Entity = core.ecs.Entity;
const PlayerSlot = core.components.PlayerSlot;
const Action = actions.Action;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A runtime with one script, and Lua expressions read back from it.
const Fixture = struct {
    harness: Harness = undefined,
    player: Entity = 0,

    fn start(self: *Fixture, source: []const u8) !void {
        try self.harness.start(.{});
        errdefer self.harness.deinit();
        try self.harness.write("scripts/player.lua", source);
        self.player = try self.harness.spawnScript("Player", "scripts/player.lua");
        try self.harness.world.setComponent(self.player, PlayerSlot, .{ .slot = 2 });
        self.harness.runtime.update(0.016);
        try self.harness.expectNoErrors();
    }

    fn deinit(self: *Fixture) void {
        self.harness.deinit();
    }

    fn action(name: []const u8, data: []const u8) Action {
        return .{ .name = actions.Name.of(name), .slot = 2, .number = 1, .tick = 60, .data = actions.Data.of(data) };
    }

    /// The script's own `read()` as text.
    fn read(self: *Fixture, buffer: []u8) ![]const u8 {
        const runtime = self.harness.runtime;
        const lua = runtime.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        const instance = runtime.find(self.player).?;
        runtime.pushRef(instance.env_ref);
        try expectEqual(zlua.LuaType.function, lua.getField(-1, "read"));
        runtime.pushRef(instance.self_ref);
        lua.protectedCall(.{ .args = 1, .results = 1 }) catch {
            std.debug.print("read() raised: {s}\n", .{lua.toString(-1) catch "?"});
            return error.ScriptFailed;
        };
        const text = try lua.toString(-1);
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }

    fn expectRead(self: *Fixture, wanted: []const u8) !void {
        var buffer: [512]u8 = undefined;
        try expectEqualStrings(wanted, try self.read(&buffer));
    }
};

test "a handler is told the action: who, which, about what, its data and its seed" {
    var fixture = Fixture{};
    try fixture.start(
        \\function on_start(self)
        \\  zigame.net.on_action("throw", function(action)
        \\    self.told = string.format("%s #%d by %d (%s) at %s to %s, seed %s, tick %d, %.3f late, predicted %s", action.name, action.number, action.slot,
        \\      action.player.name, action.target.name, tostring(action.data.power), tostring(action.seed > 0), action.tick, action.late,
        \\      tostring(action.predicted))
        \\  end)
        \\end
        \\function read(self) return self.told or "nothing" end
    );
    defer fixture.deinit();
    const crate = try fixture.harness.world.createNamedEntity("Crate");
    var action = Fixture.action("throw", "{\"power\":0.5}");
    action.number = 9;
    action.target = crate;
    action.late = 3;
    const outcome = action_calls.run(fixture.harness.runtime, &action, .{}).?;
    try fixture.harness.expectNoErrors();
    try expect(outcome.verdict == .done);
    try expect(outcome.memory == null);
    try fixture.expectRead("throw #9 by 2 (Player) at Crate to 0.5, seed true, tick 60, 0.050 late, predicted false");
    // Nobody handles this one.
    try expect(action_calls.run(fixture.harness.runtime, &Fixture.action("jump", ""), .{}) == null);
}

const purse =
    \\local charges = 3
    \\local bag = { arrows = 5, worn = { "hat" } }
    \\best = 10
    \\local function spend(count) charges = charges - count end
    \\function on_start(self)
    \\  self.gold, self.state.title, self.state.marks = 50, "squire", { 1, 2 }
    \\  zigame.net.on_action("buy", function(action)
    \\    spend(1)
    \\    self.gold = self.gold - 20
    \\    self.state.title = "knight"
    \\    self.state.marks[3] = 3
    \\    self.state.seen = true
    \\    bag.arrows = bag.arrows + 10
    \\    bag.worn = { "helmet" }
    \\    best = best * 2
    \\    zigame.emit("bought")
    \\    zigame.after(0.01, function() self.gold = -1 end)
    \\    if action.data == "too dear" then return false, "too dear" end
    \\    if action.data == "broken" then error("no such shop") end
    \\  end)
    \\  zigame.on("bought", function() self.heard = (self.heard or 0) + 1 end)
    \\end
    \\function read(self)
    \\  return string.format("%d charges, %d gold, %s, %d marks, seen %s, %d arrows, %s, best %g, heard %d", charges, self.gold, self.state.title, #self.state.marks,
    \\    tostring(self.state.seen), bag.arrows, bag.worn[1], best, self.heard or 0)
    \\end
;
const purse_before = "3 charges, 50 gold, squire, 2 marks, seen nil, 5 arrows, hat, best 10, heard 0";

test "a refused handler leaves its script as it was: fields, locals, globals, events, timers" {
    var fixture = Fixture{};
    try fixture.start(purse);
    defer fixture.deinit();
    const runtime = fixture.harness.runtime;
    try fixture.expectRead(purse_before);

    var outcome = action_calls.run(runtime, &Fixture.action("buy", "\"too dear\""), .{ .predicted = true }).?;
    try expectEqualStrings("too dear", outcome.verdict.refused.slice());
    try expect(outcome.memory == null);
    try fixture.expectRead(purse_before);

    // One that raises is refused the same way; it is recorded, and the script
    // goes on (what it was sent may be another machine's).
    outcome = action_calls.run(runtime, &Fixture.action("buy", "\"broken\""), .{}).?;
    try expectEqualStrings("an error in its script", outcome.verdict.refused.slice());
    try fixture.expectRead(purse_before);
    try expectEqual(@as(usize, 1), runtime.errorCount());
    try expect(runtime.failures.items[0].phase == .event);
    try expect(!runtime.find(fixture.player).?.failed);
    runtime.freeErrors(runtime.takeErrors());

    // Neither its event nor its timer ever comes.
    for (0..4) |_| runtime.update(0.016);
    try fixture.expectRead(purse_before);

    outcome = action_calls.run(runtime, &Fixture.action("buy", ""), .{}).?;
    try expect(outcome.verdict == .done);
    try fixture.expectRead("2 charges, 30 gold, knight, 3 marks, seen true, 15 arrows, helmet, best 20, heard 0");
}

test "a prediction the host refuses later is taken back out of what the script holds by then" {
    var fixture = Fixture{};
    try fixture.start(purse);
    defer fixture.deinit();
    const runtime = fixture.harness.runtime;
    var first = action_calls.run(runtime, &Fixture.action("buy", ""), .{ .predicted = true }).?;
    var second = action_calls.run(runtime, &Fixture.action("buy", ""), .{ .predicted = true }).?;
    try fixture.expectRead("1 charges, 10 gold, knight, 3 marks, seen true, 25 arrows, helmet, best 40, heard 0");
    // The host refuses the first and confirms the second: what the second
    // did stays, and the timer the first started never runs.
    action_calls.takeBack(runtime, &first.memory.?);
    action_calls.forget(runtime, &second.memory.?);
    try fixture.expectRead("2 charges, 30 gold, squire, 2 marks, seen nil, 15 arrows, hat, best 30, heard 0");
    runtime.cancelStarted(second.memory.?.first_id, second.memory.?.past_id);

    // What the script changed itself since is its own: only the number is
    // corrected, by the difference.
    var third = action_calls.run(runtime, &Fixture.action("buy", ""), .{ .predicted = true }).?;
    const lua = runtime.lua;
    runtime.pushRef(runtime.find(fixture.player).?.self_ref);
    lua.pushInteger(500);
    lua.setField(-2, "gold");
    _ = lua.getField(-1, "state");
    _ = lua.pushString("king");
    lua.setField(-2, "title");
    lua.pop(2);
    action_calls.takeBack(runtime, &third.memory.?);
    try fixture.expectRead("2 charges, 520 gold, king, 2 marks, seen nil, 15 arrows, hat, best 30, heard 0");
}

test "a handler of another player is never run, a script no player owns stands in" {
    var fixture = Fixture{};
    try fixture.start(
        \\function on_start(self) zigame.net.on_action("wave", function() self.waved = (self.waved or 0) + 1 end) end
        \\function read(self) return tostring(self.waved or 0) end
    );
    defer fixture.deinit();
    const runtime = fixture.harness.runtime;
    var action = Fixture.action("wave", "");
    action.slot = 3;
    try expect(action_calls.run(runtime, &action, .{}) == null);
    try expect(!action_calls.handles(runtime, "wave", 3));
    try expect(action_calls.handles(runtime, "wave", 2));
    try expectEqualStrings("wave", action_calls.nameOf(runtime, actions.nameHash("wave")).?);

    const world_script = try fixture.harness.spawnScript("Rules", "scripts/player.lua");
    runtime.update(0.016);
    try expect(action_calls.run(runtime, &action, .{}).?.verdict == .done);
    try fixture.expectRead("0");
    fixture.player = world_script;
    try fixture.expectRead("1");
}

/// A stand-in for the ops layer: runs what `act` starts at once.
const Starter = struct {
    runtime: *support.ScriptRuntime,
    started: u32 = 0,

    fn hook(self: *Starter) action_calls.Hook {
        return .{ .ctx = self, .start = start, .tick = tick };
    }

    fn tick(ctx: *anyopaque) u64 {
        const self: *Starter = @ptrCast(@alignCast(ctx));
        return 600 + self.started;
    }

    fn start(ctx: *anyopaque, entity: Entity, name: []const u8, target: ?Entity, data: []const u8) action_calls.Started {
        const self: *Starter = @ptrCast(@alignCast(ctx));
        self.started += 1;
        const action = Action{ .name = actions.Name.of(name), .slot = core.components.player_slot_mod.ownerOf(self.runtime.world, entity), .number = self.started, .target = target, .data = actions.Data.of(data) };
        const outcome = action_calls.run(self.runtime, &action, .{}) orelse return action_calls.Started.refuse("no handler");
        return switch (outcome.verdict) {
            .done => .{ .number = action.number },
            .refused => |reason| .{ .refused = reason },
        };
    }
};

test "zigame.net.act answers the number, or nil and why; its data is checked before anything runs" {
    var fixture = Fixture{};
    try fixture.start(
        \\function on_start(self)
        \\  zigame.net.on_action("dash", function(action)
        \\    if self.tired then return false, "tired" end
        \\    self.tired = action.data[2]
        \\  end)
        \\end
        \\function read(self)
        \\  local first = zigame.net.act("dash", nil, { "north", true })
        \\  local second, why = zigame.net.act("dash", self)
        \\  local ok, message = pcall(zigame.net.act, "dash", nil, string.rep("x", 200))
        \\  local fine, other = pcall(zigame.net.act, "dash", nil, { run = function() end })
        \\  return string.format("%s, %s (%s), %s, %s, tick %d", tostring(first), tostring(second), tostring(why), tostring(message:match("the data is %d+ bytes")), tostring(fine), zigame.net.tick())
        \\end
    );
    defer fixture.deinit();
    const runtime = fixture.harness.runtime;
    // Without a host for them they are refused, never an error.
    const instance = runtime.find(fixture.player).?;
    runtime.current = instance;
    defer runtime.current = null;
    var starter = Starter{ .runtime = runtime };
    runtime.action_hook = starter.hook();
    try fixture.expectRead("1, nil (tired), the data is 202 bytes, false, tick 602");
    try fixture.harness.expectNoErrors();
}

test "a script that starts actions without end runs out of its budget like any other" {
    var fixture = Fixture{};
    try fixture.start(
        \\function on_start(self)
        \\  zigame.net.on_action("spin", function() self.turns = (self.turns or 0) + 1 end)
        \\end
        \\function on_update(self)
        \\  if self.go then while true do pcall(zigame.net.act, "spin") end end
        \\end
        \\function read(self) self.go = true return "going" end
    );
    defer fixture.deinit();
    const runtime = fixture.harness.runtime;
    var starter = Starter{ .runtime = runtime };
    runtime.action_hook = starter.hook();
    runtime.options.instruction_limit = 100_000;
    try fixture.expectRead("going");
    runtime.update(0.016);
    try expect(runtime.find(fixture.player).?.failed);
    try expect(starter.started > 10);
    runtime.freeErrors(runtime.takeErrors());
}
