//! The Lua half of Phase 10: the game's variables, the engine's own events on
//! the `zigame.on` bus, and `self.fields` (docs/SCRIPTING.md).
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");
const event_bus = @import("../components/event_bus.zig");
const Snapshot = @import("snapshot.zig").Snapshot;

const Harness = support.Harness;
const Variables = core.components.Variables;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A `Game` entity with `coins` and `hero`, the way a scene declares them.
fn declareVariables(harness: *Harness) !void {
    const game = try harness.world.createNamedEntity("Game");
    var table = Variables{};
    table.declare("coins").?.number = 0;
    const hero = table.declare("hero").?;
    hero.kind = .text;
    hero.setText("Sunny");
    try harness.world.setComponent(game, Variables, table);
}

test "zigame.vars reads and writes the game's variables" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try declareVariables(&harness);
    try harness.write("scripts/counter.lua",
        \\function on_start(self)
        \\  self.state.before = zigame.vars.get("coins")
        \\  zigame.vars.set("coins", 4)
        \\  self.state.after = zigame.vars.add("coins", 6)
        \\  self.state.hero = zigame.vars.get("hero")
        \\  self.state.missing = zigame.vars.get("nothing")
        \\end
        \\
    );
    const entity = try harness.spawnScript("Counter", "scripts/counter.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    try expectEqual(@as(?f64, 10), core.components.variables_mod.getNumber(&harness.world, "coins"));
    // The script saw the old value, the sum, the word, and nil for a name the
    // scene does not declare.
    try expectEqual(@as(f64, 0), try stateNumber(&harness, entity, "before"));
    try expectEqual(@as(f64, 10), try stateNumber(&harness, entity, "after"));
    try expectEqualStrings("Sunny", try stateString(&harness, entity, "hero"));
    try expect(try stateIsNil(&harness, entity, "missing"));
}

test "a variable nothing declared is an error naming it, not a new variable" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try declareVariables(&harness);
    try harness.write("scripts/typo.lua",
        \\function on_start(self)
        \\  zigame.vars.set("coinz", 1)
        \\end
        \\
    );
    _ = try harness.spawnScript("Typo", "scripts/typo.lua");
    harness.runtime.update(0.016);

    const failure = harness.firstError() orelse return error.NoError;
    try expect(std.mem.indexOf(u8, failure.message, "coinz") != null);
    try expect(core.components.variables_mod.getNumber(&harness.world, "coinz") == null);
}

test "zigame.on receives the engine's own events, with both parties and the value" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var bus = event_bus.Bus.init(std.testing.allocator);
    defer bus.deinit();
    harness.runtime.bus = &bus;

    try harness.write("scripts/listener.lua",
        \\function on_start(self)
        \\  self.state.taken = 0
        \\  zigame.on("collect", function(event)
        \\    self.state.taken = self.state.taken + event.value
        \\    self.state.who = event.other and event.other.id or -1
        \\    self.state.name = event.event
        \\  end)
        \\end
        \\
    );
    const listener = try harness.spawnScript("Listener", "scripts/listener.lua");
    const player = try harness.world.createNamedEntity("Player");
    const coin = try harness.world.createNamedEntity("Coin");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    // What the Session does with every drained event.
    var event = event_bus.Event{ .kind = .collect, .source = coin, .other = player, .number = 5 };
    harness.runtime.queueGameEvent(&event);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    try expectEqual(@as(f64, 5), try stateNumber(&harness, listener, "taken"));
    try expectEqual(@as(f64, @floatFromInt(player)), try stateNumber(&harness, listener, "who"));
    try expectEqualStrings("collect", try stateString(&harness, listener, "name"));
}

test "what this machine only guesses of the host's reaches the listener that asked, and says so" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/listener.lua",
        \\local ignored = setmetatable({}, { __index = function() error("a third argument was never read") end })
        \\function on_start(self)
        \\  self.state.old, self.state.asked, self.state.said = 0, 0, 0
        \\  zigame.on("collect", function(event) self.state.old = self.state.old + 1 end)
        \\  zigame.on("collect", function(event) self.state.old = self.state.old + 1 end, ignored)
        \\  zigame.on("collect", function(event) self.state.old = self.state.old + 1 end, 7)
        \\  zigame.on("collect", function(event) self.state.old = self.state.old + 1 end, { predicted = false })
        \\  zigame.on("collect", function(event)
        \\    self.state.asked = self.state.asked + 1
        \\    if event.predicted then self.state.said = self.state.said + 1 end
        \\  end, { predicted = true })
        \\end
        \\
    );
    const listener = try harness.spawnScript("Listener", "scripts/listener.lua");
    const coin = try harness.world.createNamedEntity("Coin");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    const guessed = event_bus.Event{ .kind = .collect, .source = coin, .predicted = true };
    harness.runtime.queueGameEvent(&guessed);
    // Taken back and played again between the two frames (rollback): who asked
    // is still who asked.
    var saved = try Snapshot.capture(std.testing.allocator, harness.runtime);
    defer saved.deinit(harness.runtime);
    try saved.restore(harness.runtime);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f64, 0), try stateNumber(&harness, listener, "old"));
    try expectEqual(@as(f64, 1), try stateNumber(&harness, listener, "asked"));
    try expectEqual(@as(f64, 1), try stateNumber(&harness, listener, "said"));

    // What did happen reaches all five.
    const happened = event_bus.Event{ .kind = .collect, .source = coin };
    harness.runtime.queueGameEvent(&happened);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f64, 4), try stateNumber(&harness, listener, "old"));
    try expectEqual(@as(f64, 2), try stateNumber(&harness, listener, "asked"));
    try expectEqual(@as(f64, 1), try stateNumber(&harness, listener, "said"));
}

test "zigame.emit reaches the engine bus too, so a reaction row can answer it" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var bus = event_bus.Bus.init(std.testing.allocator);
    defer bus.deinit();
    harness.runtime.bus = &bus;

    try harness.write("scripts/shout.lua",
        \\function on_start(self)
        \\  zigame.emit("boss:down", { value = 1 })
        \\end
        \\
    );
    const shouter = try harness.spawnScript("Boss", "scripts/shout.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();

    // It waits for the next frame, like every other emit, and carries the
    // emitting entity so a row on THAT entity runs.
    bus.beginFrame();
    try expectEqual(@as(usize, 1), bus.events().len);
    const event = bus.events()[0];
    try expectEqual(event_bus.Kind.custom, event.kind);
    try expectEqualStrings("boss:down", event.name());
    try expectEqual(shouter, event.source);
    // `from_script` is what stops the forwarder handing it back to Lua twice.
    try expect(event.from_script);
}

test "self.fields reads what the script declared" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tuned.lua",
        \\zigame.fields {
        \\  speed = { 7, min = 0, max = 20, desc = "metres per second" },
        \\  title = "hello",
        \\  loud  = true,
        \\}
        \\
        \\function on_start(self)
        \\  self.state.speed = self.fields.speed
        \\  self.state.title = self.fields.title
        \\  self.state.loud = self.fields.loud
        \\end
        \\
    );
    const entity = try harness.world.createNamedEntity("Drifter");
    var script = core.components.ScriptComponent{};
    script.setPath("scripts/tuned.lua");
    harness.runtime.fields.applyDefaults("scripts/tuned.lua", &script.values);
    try harness.world.setComponent(entity, core.components.ScriptComponent, script);

    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f64, 7), try stateNumber(&harness, entity, "speed"));
    try expectEqualStrings("hello", try stateString(&harness, entity, "title"));
    try expect(try stateBool(&harness, entity, "loud"));

    // A drawer drag is a write to the component, and the script reads the new
    // value on its next frame — the value lives in the ECS, not in Lua.
    {
        const declaration = harness.runtime.fields.get("scripts/tuned.lua").?;
        const live = harness.world.getComponentMut(entity, core.components.ScriptComponent).?;
        core.ecs.field_access.writeFloat(std.mem.asBytes(live).ptr, declaration.field("speed").?, 13);
    }
    try harness.write("scripts/tuned.lua",
        \\zigame.fields { speed = { 7, min = 0, max = 20 }, title = "hello", loud = true }
        \\
        \\function on_update(self, dt)
        \\  self.state.speed = self.fields.speed
        \\end
        \\
    );
    harness.runtime.reloadPath("scripts/tuned.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f64, 13), try stateNumber(&harness, entity, "speed"));
}

test "a Script a script adds starts at its declared defaults, not at zero" {
    // What a builder does when it places a turret (Swarmfall): a new entity,
    // a Script on it naming a file that declares fields. The scene loader
    // has always filled the declared defaults; the Lua door left them at 0,
    // so the turret's range was 0 and it never fired.
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tuned.lua",
        \\zigame.fields { speed = { 7, min = 0, max = 20 }, title = "hello", loud = true }
        \\
        \\function on_start(self)
        \\  self.state.speed = self.fields.speed
        \\  self.state.title = self.fields.title
        \\  self.state.loud = self.fields.loud
        \\end
        \\
    );
    try harness.write("scripts/maker.lua",
        \\function on_start(self)
        \\  local made = zigame.world.spawn("Made")
        \\  made:add("Script", { path = "scripts/tuned.lua" })
        \\  self.state.made = made.id
        \\  -- Adding a Script that is already there changes nothing it holds.
        \\  self:add("Script", { enabled = true })
        \\end
        \\
    );
    const maker = try harness.spawnScript("Maker", "scripts/maker.lua");
    harness.runtime.update(0.016);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const made: core.ecs.Entity = @intFromFloat(try stateNumber(&harness, maker, "made"));
    try expectEqual(@as(f64, 7), try stateNumber(&harness, made, "speed"));
    try expectEqualStrings("hello", try stateString(&harness, made, "title"));
    try expect(try stateBool(&harness, made, "loud"));
}

test "a script starts from what it declares, and what it writes to its own Script it reads at once" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/tuned.lua",
        \\zigame.fields { speed = { 7, min = 0, max = 20 } }
        \\
        \\function on_start(self)
        \\  self.state.began = self.fields.speed
        \\  self:set("Script", { speed = 9 })
        \\  self.state.now = self.fields.speed
        \\end
        \\
    );
    const entity = try harness.world.createNamedEntity("Tuned");
    var script = core.components.ScriptComponent{};
    script.setPath("scripts/tuned.lua");
    harness.runtime.fields.applyDefaults("scripts/tuned.lua", &script.values);
    try harness.world.setComponent(entity, core.components.ScriptComponent, script);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f64, 7), try stateNumber(&harness, entity, "began"));
    try expectEqual(@as(f64, 9), try stateNumber(&harness, entity, "now"));
}

test "a script whose entity another script destroyed this frame gets no on_update before its on_destroy" {
    // Swarmfall's restart: the game's script, first in creation order,
    // destroys every turret; each turret's on_update then ran on an entity
    // that was gone (`self:get("Transform")` nil), a script error every time
    // a turret was due to fire.
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/clearer.lua",
        \\function on_update(self, dt)
        \\  local doomed = zigame.world.find("Doomed")
        \\  if doomed then zigame.world.destroy(doomed) end
        \\end
        \\
    );
    try harness.write("scripts/doomed.lua",
        \\function on_update(self, dt)
        \\  local position = self:get("Transform").position
        \\  self.state.x = position.x
        \\end
        \\
        \\function on_destroy(self)
        \\  zigame.emit("doomed:gone")
        \\end
        \\
    );
    _ = try harness.spawnScript("Clearer", "scripts/clearer.lua");
    const doomed = try harness.spawnScript("Doomed", "scripts/doomed.lua");
    try harness.world.setComponent(doomed, core.components.Transform, .{});
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    harness.runtime.update(0.016);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(usize, 0), harness.runtime.instanceCount() - 1);
}

test "a script with no declaration has an empty fields table, not an error" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/plain.lua",
        \\function on_start(self)
        \\  self.state.count = 0
        \\  for _ in pairs(self.fields) do self.state.count = self.state.count + 1 end
        \\end
        \\
    );
    const entity = try harness.spawnScript("Plain", "scripts/plain.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectEqual(@as(f64, 0), try stateNumber(&harness, entity, "count"));
}

// ─── Reading `self.state` back out ─────────────────────────────────────────

fn pushState(harness: *Harness, entity: core.ecs.Entity, key: [:0]const u8) !void {
    const instance = harness.runtime.find(entity) orelse return error.NoInstance;
    const lua = harness.runtime.lua;
    harness.runtime.pushRef(instance.self_ref);
    _ = lua.getField(-1, "state");
    _ = lua.getField(-1, key);
}

fn stateNumber(harness: *Harness, entity: core.ecs.Entity, key: [:0]const u8) !f64 {
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    try pushState(harness, entity, key);
    return lua.toNumber(-1) catch error.NotANumber;
}

fn stateString(harness: *Harness, entity: core.ecs.Entity, key: [:0]const u8) ![]const u8 {
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    try pushState(harness, entity, key);
    // The string is owned by Lua and stays alive in the instance's state table.
    return lua.toString(-1) catch error.NotAString;
}

fn stateIsNil(harness: *Harness, entity: core.ecs.Entity, key: [:0]const u8) !bool {
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    try pushState(harness, entity, key);
    return lua.isNil(-1);
}

fn stateBool(harness: *Harness, entity: core.ecs.Entity, key: [:0]const u8) !bool {
    const lua = harness.runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    try pushState(harness, entity, key);
    return lua.toBoolean(-1);
}
