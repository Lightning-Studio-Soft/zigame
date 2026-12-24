//! `zigame.cue` in Lua: what a script asks for is what is asked, a mistake is
//! told, and the `cue` event says what was played here.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");
const cue_calls = @import("cue_calls.zig");

const Harness = support.Harness;
const Entity = core.ecs.Entity;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Writes down what it is asked, and refuses a cue called "none".
const Player = struct {
    count: u32 = 0,
    name: [32]u8 = undefined,
    name_len: usize = 0,
    asked: cue_calls.Asked = .{ .name = "" },

    fn play(ctx: *anyopaque, asked: cue_calls.Asked) cue_calls.Answer {
        const self: *Player = @ptrCast(@alignCast(ctx));
        self.asked = asked;
        self.name_len = @min(asked.name.len, self.name.len);
        @memcpy(self.name[0..self.name_len], asked.name[0..self.name_len]);
        if (std.mem.eql(u8, asked.name, "none")) return .{ .refused = "no cue of that name" };
        self.count += 1;
        return .{ .number = self.count };
    }
};

/// Run `body` in a script's `on_start`, with `self.out` for what it says.
fn run(harness: *Harness, player: *Player, body: []const u8) !Entity {
    harness.runtime.cue_hook = .{ .ctx = player, .play = Player.play };
    var buffer: [2048]u8 = undefined;
    const source = try std.fmt.bufPrint(&buffer, "function on_start(self)\n{s}\nend\n", .{body});
    try harness.write("scripts/cues.lua", source);
    const entity = try harness.spawnScript("Caller", "scripts/cues.lua");
    harness.runtime.update(0.016);
    return entity;
}

test "a script plays a cue by its name, alone or about somebody" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var player = Player{};
    const entity = try run(&harness, &player,
        \\  assert(zigame.cue("ring") == 1)
        \\  assert(zigame.cue("doors/slam", self) == 2)
    );
    try harness.expectNoErrors();
    try expectEqual(@as(u32, 2), player.count);
    try expectEqualStrings("doors/slam", player.name[0..player.name_len]);
    try expectEqual(@as(?Entity, entity), player.asked.entity);
    try expect(player.asked.at == null and player.asked.seed == null and player.asked.to == 0 and player.asked.scale == 1);
}

test "a cue about nobody in particular is about the entity whose script plays it; one at a place is about the place" {
    for ([_][]const u8{ "zigame.cue('ring')", "zigame.cue('ring', { scale = 2 })" }) |line| {
        var harness: Harness = undefined;
        try harness.start(.{});
        defer harness.deinit();
        var player = Player{};
        const entity = try run(&harness, &player, line);
        try harness.expectNoErrors();
        try expectEqual(@as(?Entity, entity), player.asked.entity);
        try expect(player.asked.at == null);
    }
}

test "a script says where, which way, with which dice, how large and to whom" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var other = Player{};
    _ = try run(&harness, &other,
        \\  zigame.cue("hit", { at = { x = 1, y = 2, z = 3 }, normal = { 0, 0, -1 }, seed = 77, scale = 0.5, to = 3 })
    );
    try harness.expectNoErrors();
    const at: [4]f32 = other.asked.at.?;
    try expectEqual([4]f32{ 1, 2, 3, 0 }, [4]f32{ at[0], at[1], at[2], 0 });
    const normal: [4]f32 = other.asked.normal.?;
    try expectEqual(@as(f32, -1), normal[2]);
    try expectEqual(@as(?u32, 77), other.asked.seed);
    try expectEqual(@as(f32, 0.5), other.asked.scale);
    try expectEqual(@as(u8, 3), other.asked.to);
    try expectEqual(@as(?Entity, null), other.asked.entity);
}

test "a refused cue answers nil and why; a wrong option names the right ones" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var player = Player{};
    _ = try run(&harness, &player,
        \\  local number, why = zigame.cue("none")
        \\  assert(number == nil and why == "no cue of that name")
        \\  local ok, message = pcall(zigame.cue, "hit", { position = { x = 0 } })
        \\  assert(not ok and message:find("no option \"position\"", 1, true) and message:find("normal", 1, true), message)
        \\  ok, message = pcall(zigame.cue, "hit", { at = 5 })
        \\  assert(not ok and message:find("at is a table", 1, true), message)
        \\  ok, message = pcall(zigame.cue, "hit", { to = -1 })
        \\  assert(not ok and message:find("slot", 1, true), message)
        \\  ok = pcall(zigame.cue)
        \\  assert(not ok)
    );
    try harness.expectNoErrors();
    try expectEqual(@as(u32, 0), player.count);

    // Nothing here plays cues (a console on no session): the script goes on.
    harness.runtime.cue_hook = null;
    try harness.write("scripts/alone.lua", "function on_start(self) assert(zigame.cue(\"hit\") == nil) end");
    _ = try harness.spawnScript("Alone", "scripts/alone.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
}

test "a listener hears which cue was played here, about whom, where and with which dice" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/ears.lua",
        \\function on_start(self)
        \\  zigame.on("cue", function(ev)
        \\    local heard = string.format("%s about %s at %g %g %g, top %g, seed %d, size %g", ev.name, ev.entity and ev.entity.name or "nobody", ev.at.x, ev.at.y, ev.at.z,
        \\      ev.normal and ev.normal.y or 0, ev.seed, ev.scale)
        \\    assert(heard == "hit about Crate at 1 2 3, top 1, seed 9, size 2", heard)
        \\    self:set("Tag", { value = "heard" })
        \\  end)
        \\end
    );
    const ears = try harness.spawnScript("Ears", "scripts/ears.lua");
    try harness.world.setComponent(ears, core.components.Tag, .{});
    harness.runtime.update(0.016);
    const about = try harness.world.createNamedEntity("Crate");
    cue_calls.queueShown(harness.runtime, &.{
        .name = "hit",
        .entity = about,
        .at = core.math.vec3(1, 2, 3),
        .normal = core.math.vec3(0, 1, 0),
        .seed = 9,
        .scale = 2,
    });
    for (0..2) |_| harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const tag = harness.world.getComponent(ears, core.components.Tag).?;
    try expectEqualStrings("heard", std.mem.sliceTo(&tag.value, 0));
}
