//! `zigame.effects.*`: the ways to write a call, and what a wrong one is told.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const effects = core.effects;
const testing = std.testing;

const Rig = struct {
    harness: support.Harness = undefined,
    system: effects.System = undefined,

    fn start(self: *Rig) !void {
        try self.harness.start(.{});
        self.system = .init(testing.allocator, self.harness.root());
        self.harness.world.effects = &self.system;
        try self.harness.tmp.dir.createDirPath(testing.io, "effects");
        try self.harness.write("effects/spark.effect.json",
            \\{"length": 0.5, "settings": [{"name": "strength", "number": 1, "drives": ["bits.burst"]}, {"name": "color", "color": "#ffaa00", "drives": ["bits.color"]}],
            \\ "emitters": [{"name": "bits", "burst": 10, "life": 0.4, "color": "#ffaa00"}]}
        );
        try self.harness.write("effects/broken.effect.json", "{\"length\": ");
    }

    fn deinit(self: *Rig) void {
        self.system.deinit();
        self.harness.deinit();
    }

    /// Run `body` as the start of a script on a new entity.
    fn run(self: *Rig, comptime name: []const u8, body: []const u8) !core.ecs.Entity {
        const text = try std.fmt.allocPrint(testing.allocator, "function on_start(self)\n{s}\nend\n", .{body});
        defer testing.allocator.free(text);
        try self.harness.write("scripts/" ++ name ++ ".lua", text);
        const entity = try self.harness.spawnScript(name, "scripts/" ++ name ++ ".lua");
        self.harness.runtime.update(0.016);
        return entity;
    }

    fn expectError(self: *Rig, comptime name: []const u8, body: []const u8, words: []const u8) !void {
        _ = try self.run(name, body);
        const failure = self.harness.firstError() orelse return error.NothingWasSaid;
        errdefer std.debug.print("said: {s}\n", .{failure.message});
        try testing.expect(std.mem.find(u8, failure.message, words) != null);
        const taken = self.harness.runtime.takeErrors();
        for (taken) |item| {
            testing.allocator.free(item.path);
            testing.allocator.free(item.message);
            testing.allocator.free(item.traceback);
        }
        testing.allocator.free(taken);
    }
};

test "effects: a call names a place, an entity, or both in its options" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.deinit();
    const entity = try rig.run("forms",
        \\  zigame.effects.play("spark")
        \\  zigame.effects.play("spark", {1, 2, 3})
        \\  zigame.effects.play("spark", {x = 4, y = 5, z = 6}, {size = 3})
        \\  zigame.effects.play("spark", self, {bone = "hand.R", offset = {0, 1, 0}})
        \\  zigame.effects.play("spark", {entity = self.id, target = {7, 0, 0}, speed = 2, seed = 42, from = 0.25})
        \\  zigame.effects.play("spark", {at = {0, 0, 0}, target = self, color = {1, 0, 0}, facing = {0, 0, 1}})
    );
    try rig.harness.expectNoErrors();
    const played = rig.system.instances.items;
    try testing.expectEqual(@as(usize, 6), played.len);
    try testing.expectEqual([3]f32{ 1, 2, 3 }, played[1].on.position);
    try testing.expectEqual([3]f32{ 4, 5, 6 }, played[2].on.position);
    try testing.expectEqual(@as(f32, 3), played[2].size);
    try testing.expectEqual(entity, played[3].entity.?);
    try testing.expectEqualStrings("hand.R", played[3].bone.slice());
    try testing.expectEqual([3]f32{ 0, 1, 0 }, played[3].on.position);
    try testing.expectEqual(entity, played[4].entity.?);
    try testing.expectEqual([3]f32{ 7, 0, 0 }, played[4].target.place);
    try testing.expectEqual(@as(f32, 2), played[4].speed);
    try testing.expectEqual(@as(u32, 42), played[4].seed);
    try testing.expectEqual(@as(u32, 15), played[4].begins);
    try testing.expectEqual(entity, played[5].target.entity);
    const forward = effects.sim.rotate(played[5].on.turned, .{ 0, 0, -1, 0 });
    try testing.expectApproxEqAbs(@as(f32, 1), forward[2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), played[5].definition().emitters[0].color.sample(0)[1], 1e-3);
}

test "effects: what plays is moved, set, sought and stopped by its handle" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.deinit();
    _ = try rig.run("change",
        \\  local one = zigame.effects.play("spark", {1, 0, 0})
        \\  assert(math.type(one) == "integer" and zigame.effects.playing(one))
        \\  assert(zigame.effects.move(one, {2, 0, 0}, {normal = {0, 0, 1}}))
        \\  assert(zigame.effects.set(one, "target", {9, 9, 9}))
        \\  assert(zigame.effects.set(one, "strength", 4))
        \\  assert(zigame.effects.set(one, {size = 2, color = "#00ff00"}))
        \\  assert(zigame.effects.seek(one, 0.1))
        \\  assert(zigame.effects.count() == 1)
        \\  local two = zigame.effects.play("spark")
        \\  assert(zigame.effects.stop(two, true) and not zigame.effects.playing(two))
        \\  assert(not zigame.effects.stop(two) and not zigame.effects.set(two, "strength", 1))
        \\  assert(not zigame.effects.stop(nil) and not zigame.effects.playing(nil))
        \\  local names = zigame.effects.list()
        \\  local found = false
        \\  for _, name in ipairs(names) do found = found or name == "spark" end
        \\  assert(found, "spark is listed")
    );
    try rig.harness.expectNoErrors();
    const one = rig.system.instances.items[0];
    try testing.expectEqual([3]f32{ 2, 0, 0 }, one.on.position);
    try testing.expectEqual([3]f32{ 9, 9, 9 }, one.target.place);
    try testing.expectEqual(@as(f32, 2), one.size);
    try testing.expectEqual(@as(f32, 40), one.definition().emitters[0].burst.low);
    try testing.expectEqual(@as(u32, 6), one.steps);
}

test "effects: what it is aimed at is set as its size is, to a place, an entity or back to the file's own" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.deinit();
    const entity = try rig.run("aimed",
        \\  local place, itself, none = zigame.effects.play("spark"), zigame.effects.play("spark"), zigame.effects.play("spark", {target = {1, 2, 3}})
        \\  assert(zigame.effects.set(place, {size = 2, target = {x = 4, y = 5, z = 6}}))
        \\  assert(zigame.effects.set(itself, "target", self))
        \\  assert(zigame.effects.set(none, "target", nil))
    );
    try rig.harness.expectNoErrors();
    const playing = rig.system.instances.items;
    try testing.expectEqual([3]f32{ 4, 5, 6 }, playing[0].target.place);
    try testing.expectEqual(@as(f32, 2), playing[0].size);
    try testing.expectEqual(entity, playing[1].target.entity);
    try testing.expect(playing[2].target == .none);
    try rig.expectError("wrong", "zigame.effects.set(zigame.effects.play('spark'), 'target', {size = 2})", "target is an entity or a place {x, y, z}");
}

test "effects: a player who cannot bear shakes and flashes turns them down, and a wrong amount is refused" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.deinit();
    _ = try rig.run("calm",
        \\assert(zigame.effects.shake_share() == 1 and zigame.effects.flash_share() == 1)
        \\assert(zigame.effects.shake_share(0.5) == 0.5)
        \\assert(zigame.effects.flash_share(0) == 0)
        \\assert(zigame.effects.shake_share() == 0.5 and zigame.effects.flash_share() == 0)
    );
    try rig.harness.expectNoErrors();
    const system = effects.of(&rig.harness.world).?;
    try testing.expectEqual(@as(f32, 0.5), system.shake);
    try testing.expectEqual(@as(f32, 0), system.flash);
    try rig.expectError("much", "zigame.effects.shake_share(3)", "zigame.effects.shake_share is 0 (none) to 1 (all of it), got 3");
    try rig.expectError("word", "zigame.effects.flash_share('off')", "the share is a number, got string");
}

test "effects: a player with a small graphics card has them drawn the simple way" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.deinit();
    _ = try rig.run("small",
        \\assert(zigame.effects.simple() == false)
        \\assert(zigame.effects.simple(true) == true and zigame.effects.simple() == true)
    );
    try rig.harness.expectNoErrors();
    try testing.expectEqual(@as(?bool, true), effects.of(&rig.harness.world).?.simple);
    try rig.expectError("word", "zigame.effects.simple('low')", "zigame.effects.simple takes true or false, got string");
}

test "effects: a script reads those it will play by a name it makes up itself" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.deinit();
    _ = try rig.run("early", "zigame.effects.load('spark', 'dust')");
    try rig.harness.expectNoErrors();
    const library = &rig.system.library;
    try testing.expect(library.entries.contains("spark") and library.entries.contains("dust"));
    try testing.expectEqual(@as(u32, 0), rig.system.count());
    try rig.expectError("lost", "zigame.effects.load('sprk')", "no effect called \"sprk\" (did you mean \"spark\"?)");
}

test "effects: a wrong call is told what is right" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.deinit();
    try rig.expectError("name", "zigame.effects.play('sprk')", "no effect called \"sprk\" (did you mean \"spark\"?)");
    try rig.expectError("setting", "zigame.effects.play('spark', {power = 2})", "has no setting called \"power\" (it has: size, speed, target, seed, weather_wind, strength, color)");
    try rig.expectError("kind", "zigame.effects.play('spark', {color = 2})", "color of \"spark\" is a colour");
    try rig.expectError("text", "zigame.effects.play('spark', {strength = 'strong'})", "strength is a number or a colour (\"#rrggbb\"), got \"strong\"");
    try rig.expectError("place", "zigame.effects.play('spark', {at = 2})", "at is a place {x, y, z}, got number");
    try rig.expectError("turn", "zigame.effects.play('spark', {rotation = {0, 90, 0}})", "facing = {x, y, z} takes a direction");
    try rig.expectError("dead", "zigame.effects.play('spark', 4711)", "entity 4711 is not alive");
    // A file that is being edited and does not read fails no script.
    const told = @import("../util/log.zig");
    _ = told;
    _ = try rig.run("broken", "assert(zigame.effects.play('broken') == nil)");
    try rig.harness.expectNoErrors();
}
