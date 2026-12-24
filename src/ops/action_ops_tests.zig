//! Starting an action where this machine decides (`action_ops.zig`): a handler
//! did all of it or none of it, and only what was done has a number.
const std = @import("std");
const ops_mod = @import("ops.zig");
const action_ops = @import("action_ops.zig");
const audio = @import("../audio/audio.zig");
const components = @import("../components/mod.zig");
const lost_memory = @import("../scripting/lost_memory_tests.zig");
const test_project = @import("../net/state_sync_test_project.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The project of `test_project`, open and playing.
const Game = struct {
    made: test_project.Created,
    session: *Session,

    fn start(script: []const u8) !Game {
        var made = try test_project.createWith(.{
            .players = 1,
            .dropper = false,
            .extra = &.{.{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":3}]}}" }},
            .files = &.{.{ "scripts/player.lua", script }},
        });
        errdefer made.deinit();
        const clip = try std.fs.path.join(allocator, &.{ made.root, "blip.wav" });
        defer allocator.free(clip);
        try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
        const session = try Session.open(allocator, std.testing.io, made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        return .{ .made = made, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        self.made.deinit();
    }

    fn step(self: *Game) !void {
        try self.session.ops().step(1);
    }

    fn coins(self: *Game) f64 {
        return components.variables_mod.getNumber(&self.session.world, "coins") orelse -1;
    }
};

/// A handler that touches everything a handler can, and then says no. The
/// crates are set moving so there is something to disturb.
fn wrecker(comptime tries: []const u8) []const u8 {
    return "local tries = " ++ tries ++
        \\
        \\local shared = 0
        \\function on_start(self)
        \\  self.state.n, self.hits, self.t = 0, 0, 0
        \\  zigame.net.on_action("wreck", function(action)
        \\    self.state.n = self.state.n + 100
        \\    self.hits = self.hits + 1
        \\    shared = shared + 7
        \\    local junk = zigame.world.spawn("Junk")
        \\    junk:add("Transform", { position = { x = 1, y = 2, z = 3 } })
        \\    junk:add("Light", {})
        \\    zigame.world.destroy(zigame.world.find("CrateA"))
        \\    zigame.world.find("CrateB"):set("Transform", { position = { y = 9 } })
        \\    zigame.physics.set_velocity(zigame.world.find("CrateC"), { x = 30, y = 12, z = 0 })
        \\    self:remove("MeshRenderer")
        \\    self:add("Health", { current = 1 })
        \\    zigame.vars.add("coins", 5)
        \\    zigame.emit("wrecked", { by = self.id })
        \\    zigame.after(0.02, function() self.state.n = -1000 end)
        \\    zigame.audio.play("blip.wav")
        \\    return false, "not today"
        \\  end)
        \\  zigame.on("wrecked", function() self.state.n = -2000 end)
        \\end
        \\function on_update(self, dt)
        \\  self.t = self.t + 1
        \\  if self.t == 3 then
        \\    zigame.physics.set_velocity(zigame.world.find("CrateA"), { x = 2, y = 4, z = 1 })
        \\    zigame.physics.set_velocity(zigame.world.find("CrateB"), { x = -1, y = 3, z = 0 })
        \\    zigame.physics.set_velocity(zigame.world.find("CrateC"), { x = 0, y = 5, z = -2 })
        \\  end
        \\  if tries then self.last = { zigame.net.act("wreck", self, { x = 1 }) } end
        \\  self:set("Transform", { scale = { x = 1 + (self.state.n + shared + self.hits) * 0.001 } })
        \\end
    ;
}

test "an action refused again and again leaves a game bit for bit as if nobody had tried" {
    var tried = try Game.start(comptime wrecker("true"));
    defer tried.deinit();
    var quiet = try Game.start(comptime wrecker("false"));
    defer quiet.deinit();
    for (0..90) |frame| {
        try tried.step();
        try quiet.step();
        if (tried.session.stateDigest() == quiet.session.stateDigest()) continue;
        std.debug.print("the two games differ after frame {d}\n", .{frame + 1});
        return error.TestUnexpectedResult;
    }
    const state = &tried.session.actions;
    try expectEqual(@as(u64, 90), state.stats.turned_down);
    try expectEqual(@as(u64, 0), state.stats.started);
    // Nothing was done, so nothing has a number.
    try expectEqual(@as(u32, 1), state.next[1]);
    try expectEqual(@as(f64, 3), tried.coins());
    // Ninety sounds of five seconds were begun, and none is heard.
    try expect(tried.session.audio.?.next_handle > 90);
    try expectEqual(@as(usize, 0), tried.session.audio.?.oneShotCount());
    // The log says what and why.
    const last = &state.recent[@intCast((state.logged - 1) % action_ops.log_len)];
    try expectEqualStrings("wreck", last.name.slice());
    try expectEqualStrings("not today", last.reason.slice());
    try expectEqual(action_ops.Outcome.refused, last.outcome);
}

test "an action done is numbered from one, and what it did stands" {
    var game = try Game.start(
        \\function on_start(self)
        \\  self.numbers = {}
        \\  zigame.net.on_action("pay", function(action)
        \\    if zigame.vars.get("coins") < 1 then return false, "no coins" end
        \\    zigame.vars.add("coins", -1)
        \\    zigame.audio.play("blip.wav")
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  local number, why = zigame.net.act("pay")
        \\  self.numbers[#self.numbers + 1] = number or why
        \\end
    );
    defer game.deinit();
    for (0..5) |_| try game.step();
    try expectEqual(@as(f64, 0), game.coins());
    try expectEqual(@as(u64, 3), game.session.actions.stats.started);
    try expectEqual(@as(u64, 2), game.session.actions.stats.turned_down);
    try expectEqual(@as(usize, 3), game.session.audio.?.oneShotCount());
    const script = game.session.scripts.?;
    try expectEqual(@as(usize, 0), script.failures.items.len);
}

test "an action never starts inside another, and a script can't name the engine's" {
    var game = try Game.start(
        \\function on_start(self)
        \\  zigame.net.on_action("outer", function(action)
        \\    local number, why = zigame.net.act("inner")
        \\    self.inner = why
        \\  end)
        \\  zigame.net.on_action("inner", function(action) zigame.vars.add("coins", 100) end)
        \\end
        \\function on_update(self, dt)
        \\  zigame.net.act("outer")
        \\  local _, why = zigame.net.act("@collect", self)
        \\  local _, missing = zigame.net.act("nobody knows this")
        \\  if self.inner == "inside another action" and why == "a name with @ is the engine's" and missing == "nothing here handles it" then
        \\    zigame.vars.set("coins", 7)
        \\  end
        \\end
    );
    defer game.deinit();
    try game.step();
    try expectEqual(@as(f64, 7), game.coins());
}

test "an action whose script has no memory left for it is refused, and the next one is not inside it" {
    var game = try Game.start(lost_memory.fill ++
        \\function on_start(self)
        \\  zigame.net.on_action("pay", function() zigame.vars.add("coins", -1) end)
        \\end
        \\function on_update(self, dt)
        \\  if self.paid then return end
        \\  self.paid = true
        \\  starve(function() return assert(zigame.net.act("pay")) end)
        \\end
    );
    defer game.deinit();
    const session = game.session;
    const scripts = session.scripts.?;
    // Little enough that filling it takes a moment.
    scripts.limiter.limit = scripts.limiter.used + 2 * 1024 * 1024;
    try game.step();
    for (scripts.failures.items) |failure| std.debug.print("{s}: {s}\n", .{ failure.path, failure.message });
    try expectEqual(@as(usize, 0), scripts.failures.items.len);
    // The first and the last were done, the three between them refused whole.
    try expectEqual(@as(f64, 1), game.coins());
    try expectEqual(@as(u64, 2), session.actions.stats.started);
    try expectEqual(@as(u64, 3), session.actions.stats.turned_down);
    try expect(session.actions.running == null and session.world.journal == null);
}

test "an engine action needs its player, its target and the tick" {
    var game = try Game.start("function on_start(self) end");
    defer game.deinit();
    try game.step();
    const session = game.session;
    // Between ticks there is nothing for a rule to work with.
    const crate = session.findEntityByName("CrateA").?;
    const started = action_ops.start(session, .{ .name = "@collect", .slot = 1, .target = crate });
    try expectEqualStrings("no tick is running", started.refused.slice());
    const nobody = action_ops.start(session, .{ .name = "@collect", .slot = 1, .target = 4_000_000 });
    try expectEqualStrings("its target is gone", nobody.refused.slice());
    const stranger = action_ops.start(session, .{ .name = "x", .slot = 200 });
    try expectEqualStrings("no such player", stranger.refused.slice());
}

test {
    std.testing.refAllDecls(action_ops);
}
