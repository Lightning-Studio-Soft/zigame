//! A script that says old names (docs/PROJECT_FORMAT.md -> "When a name
//! changes") does what one with today's does. The renames are made up: of the
//! API in `rows`, and of the component `Grip`, which was `Clasp`
//! (`ecs/renamed_fixture.zig`).
const std = @import("std");
const core = @import("../core.zig");
const old_name = @import("../ecs/old_name.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const old_lua = @import("old_lua.zig");
const old_lua_names = @import("old_lua_names.zig");
const run_lua = @import("run_lua.zig");
const support = @import("test_support.zig");

const Harness = support.Harness;
const Grip = renamed_fixture.Grip;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

pub const rows = [_]old_lua_names.OldLua{
    .{ .name = "zigame.world.locate", .now = "zigame.world.find", .since = "1.2.0" },
    // Moved to another table, and a table with another name.
    .{ .name = "zigame.locate", .now = "zigame.world.find", .since = "1.1.0" },
    .{ .name = "zigame.scenery", .now = "zigame.world", .since = "1.2.0" },
    .{ .name = "say", .now = "print", .since = "1.2.0" },
    .{ .name = "entity:shift", .now = "entity:set_position", .since = "1.2.0" },
    .{ .name = "handle:stop", .now = "handle:cancel", .since = "1.2.0" },
    .{ .name = "script:on_frame", .now = "script:on_update", .since = "1.2.0" },
};

/// A runtime with the made-up names, whose world has `Grip`.
const Old = struct {
    harness: Harness = undefined,
    pretended: []const old_lua_names.OldLua = &.{},

    fn start(self: *Old) !void {
        self.pretended = old_lua_names.pretend(&rows);
        errdefer _ = old_lua_names.pretend(self.pretended);
        try self.harness.start(.{});
        try renamed_fixture.register(&self.harness.registry);
    }

    fn deinit(self: *Old) void {
        self.harness.deinit();
        _ = old_lua_names.pretend(self.pretended);
    }

    /// Run `source` for one frame as the script of an entity called Hand.
    fn run(self: *Old, source: []const u8) !support.Entity {
        try self.harness.write("scripts/hand.lua", source);
        const entity = try self.harness.world.createNamedEntity("Hand");
        try self.harness.world.setComponent(entity, core.Transform, .{});
        try self.harness.world.setComponent(entity, Grip, .{});
        try self.harness.attach(entity, "scripts/hand.lua");
        self.harness.runtime.update(0.016);
        try self.harness.expectNoErrors();
        return entity;
    }

    fn grip(self: *Old, entity: support.Entity) *const Grip {
        return self.harness.world.getComponent(entity, Grip).?;
    }

    fn said(self: *Old, arena: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.harness.runtime.old_names.uses()) |use| try out.print(arena, "{s} > {s}\n", .{ use.was, use.now });
        return out.items;
    }
};

test "old_lua: an old function, a table, a method, a handle's and a callback are the ones of today, each said once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    const entity = try old.run(
        \\local fired = 0
        \\function on_frame(self, dt)
        \\  local timer = zigame.after(0, function() fired = fired + 1 end)
        \\  timer:stop()
        \\  for _ = 1, 3 do
        \\    assert(zigame.world.locate("Hand").id == self.id)
        \\    assert(zigame.locate("Hand") == zigame.world.find("Hand"))
        \\    assert(zigame.scenery.get == zigame.world.get)
        \\  end
        \\  say("moving")
        \\  self:shift(1, 2, 3)
        \\  assert(self.nothing == nil and zigame.nothing == nil and zigame.world.nothing == nil)
        \\end
    );
    try expectEqual(@as(f32, 2), old.harness.world.getComponent(entity, core.Transform).?.position[1]);
    old.harness.runtime.update(0.016);
    try old.harness.expectNoErrors();
    try expectEqualStrings(
        \\script:on_frame > script:on_update
        \\handle:stop > handle:cancel
        \\zigame.world.locate > zigame.world.find
        \\zigame.locate > zigame.world.find
        \\zigame.scenery > zigame.world
        \\say > print
        \\entity:shift > entity:set_position
        \\
    , try old.said(arena_state.allocator()));
    // With the line that said it.
    try expectEqualStrings("scripts/hand.lua:11: entity:shift is called entity:set_position since zigame 1.2.0", old_lua.lastSaid());
}

test "old_lua: an old component, its fields, its rows and its words work both ways" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    const entity = try old.run(
        \\function on_start(self)
        \\  assert(self:has("Clasp"))
        \\  self:set("Clasp", { range = 3 })
        \\  self:set("Clasp", { shape = "cube" })
        \\  local grip = self:get("Clasp")
        \\  -- Read by the old name and by the new one; the word is today's.
        \\  assert(grip.range == 3 and grip.reach == 3 and grip.distance == 3)
        \\  assert(grip.shape == "box")
        \\  assert(grip.digits == grip.fingers)
        \\  -- Written by the old name, the table has no second field.
        \\  grip.range = grip.range + 4
        \\  local names = 0
        \\  for name in pairs(grip) do assert(name ~= "range") names = names + 1 end
        \\  assert(grip.reach == 7)
        \\  grip.digits = nil
        \\  self:set("Grip", { reach = grip.range })
        \\  -- A name nobody had is nil, and may be set as in any table.
        \\  assert(grip.nothing == nil)
        \\  grip.nothing = 1
        \\  assert(rawget(grip, "nothing") == 1)
        \\end
    );
    try expectEqual(@as(f32, 7), old.grip(entity).reach);
    try expectEqual(renamed_fixture.Shape.box, old.grip(entity).shape);
    try expectEqualStrings(
        \\Clasp > Grip
        \\range > reach
        \\cube > box
        \\distance > reach
        \\digits > fingers
        \\
    , try old.said(arena_state.allocator()));
}

test "old_lua: of two names of one field in a table the new one is written, and a newer old one before an older" {
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    const entity = try old.run(
        \\function on_start(self)
        \\  self:set("Grip", { distance = 5, range = 3 })
        \\  assert(self:get("Grip").reach == 3)
        \\  self:set("Grip", { range = 6, distance = 5 })
        \\  assert(self:get("Grip").reach == 6)
        \\  self:set("Grip", { range = 7, reach = 4, distance = 5 })
        \\end
    );
    try expectEqual(@as(f32, 4), old.grip(entity).reach);
}

test "old_lua: a Script's table says an old name beside the fields the script's file declares" {
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    // As if `Script.enabled` had been called `active` before 1.2.0.
    const today = core.components.script_meta;
    var fields = today.fields[0..today.fields.len].*;
    for (&fields) |*field| if (std.mem.eql(u8, field.name, "enabled")) {
        field.was = &.{.{ .name = "active", .since = "1.2.0" }};
    };
    const registry = &old.harness.registry;
    const meta = &registry.metas[registry.id_to_index.get(today.type_id).?];
    meta.fields = &fields;
    meta.renamed_inside = true;

    try old.harness.write("scripts/tuned.lua", "zigame.fields { speed = { 5 } }\n");
    _ = try old.run(
        \\function on_start(self)
        \\  local one = zigame.world.spawn("One")
        \\  local function is(enabled) assert(one:get("Script").enabled == enabled) end
        \\  one:add("Script", { path = "scripts/tuned.lua", active = false, speed = 7 })
        \\  is(false)
        \\  one:set("Script", { speed = 8, active = true })
        \\  is(true)
        \\  -- Said by both names, today's counts.
        \\  one:set("Script", { active = true, speed = 9, enabled = false })
        \\  is(false)
        \\  -- A name neither the engine nor the file has is still refused.
        \\  local done, why = pcall(one.set, one, "Script", { actives = true, speed = 1 })
        \\  assert(not done and why:find("actives", 1, true), why)
        \\end
    );
    try expectEqual(@as(usize, 1), old.harness.runtime.old_names.len);
}

test "old_lua: a row of a component's table answers to its old names" {
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    try old.harness.write("scripts/hand.lua",
        \\function on_start(self)
        \\  local finger = self:get("Grip").fingers[1]
        \\  assert(finger.width == 0.5 and finger.size == 0.5)
        \\  finger.width = 2
        \\  assert(finger.size == 2)
        \\end
    );
    const entity = try old.harness.spawnScript("Hand", "scripts/hand.lua");
    var grip: Grip = .{ .finger_count = 1 };
    grip.fingers[0].size = 0.5;
    try old.harness.world.setComponent(entity, Grip, grip);
    old.harness.runtime.update(0.016);
    try old.harness.expectNoErrors();
    try expectEqual(@as(usize, 1), old.harness.runtime.old_names.len);
}

test "old_lua: a script with a callback's old name keeps it, whatever it calls by the new one" {
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    // To the zigame it was written for, `on_update` was a name like any.
    const entity = try old.run(
        \\function on_frame(self) on_update(self, 5) end
        \\function on_update(self, metres) self:set_position(metres, 0, 0) end
    );
    try expectEqual(@as(f32, 5), old.harness.world.getComponent(entity, core.Transform).?.position[0]);
    try expectEqual(@as(usize, 1), old.harness.runtime.old_names.len);
}

test "old_lua: in a coroutine the line is the coroutine's" {
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    _ = try old.run(
        \\function on_start(self)
        \\  zigame.spawn(function()
        \\    zigame.world.locate("Hand")
        \\  end)
        \\end
    );
    old.harness.runtime.update(0.016);
    try old.harness.expectNoErrors();
    try expectEqualStrings("scripts/hand.lua:3: zigame.world.locate is called zigame.world.find since zigame 1.2.0", old_lua.lastSaid());
}

test "old_lua: with nothing renamed no table of the API looks for a key it has not" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const lua = harness.runtime.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    harness.runtime.pushRef(harness.runtime.base_ref);
    if (lua.getMetatable(-1)) |_| return error.TableLooksFurther else |_| {}
    try expect(old_lua_names.all().len == 0);
}

test "old_lua: a chunk somebody sent is answered with it, not logged" {
    var old: Old = .{};
    try old.start();
    defer old.deinit();
    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    defer _ = old_name.listen(before);
    const outcome = try run_lua.run(old.harness.runtime, "return zigame.world.locate(\"nobody\") == nil", std.testing.allocator);
    defer switch (outcome) {
        inline else => |text| std.testing.allocator.free(text),
    };
    try expectEqualStrings("true", outcome.ok);
    try expectEqual(@as(usize, 1), heard.len);
    try expectEqualStrings("zigame.world.find", heard.uses()[0].now);
    try expectEqual(@as(usize, 0), old.harness.runtime.old_names.len);
}
