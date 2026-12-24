//! **What a rule of the host's hands out in the middle of a match** works for
//! its player as it did before there were predicted actions: a gun picked up, a
//! lever unlocked, a seat at a turret. Nothing tells the player's own machine of
//! any of them, so nothing on it asks for a shot. And whose word counts when a
//! machine asks for what its player did not do, or has a gun a hair otherwise.
const std = @import("std");
const actions = @import("actions.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");
const Driver = @import("driver.zig").Driver;
const InputFrame = @import("input_frame.zig").InputFrame;

const Session = ops_mod.Session;
const Extra = test_project.Extra;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const score = Extra{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"pulls\",\"number\":0}]},\"Replicated\":{\"fields\":\"Variables\"}}" };
/// Slow and long-lived, so that every one ever fired is there at the end.
const bullet = Extra{ .name = "Bullet", .json = "{\"Transform\":{\"position\":[0,40,40],\"scale\":[0.1,0.1,0.1]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"gold\"},\"Projectile\":{\"speed\":5,\"lifetime\":600},\"Replicated\":{}}" };
const rule = Extra{ .name = "Rule", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/rule.lua\"}}" };
/// What a gun that stands in the scene fires.
const bullet_file = [2][]const u8{ "prefabs/bullet.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Bullet\",\"parent\":null,\"components\":" ++ bullet.json ++ "}]}" };

fn leverWith(comptime more: []const u8) Extra {
    return .{ .name = "Lever", .json = "{\"Transform\":{\"position\":[0,0.4,0]},\"Switch\":{\"trigger\":\"interact\",\"action\":\"jump\",\"size\":[1,1,1]" ++ more ++ ",\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"pulls\",\"value\":\"1\"}]},\"Replicated\":{}}" };
}

/// Every player's script: all it does is say who may pull a lever.
const tagged = "function on_start(self) self:add(\"Tag\", { value = \"player\" }) end\n";

/// What the match is played with: slot 2 taps jump ten times, a tick each, and
/// holds fire for two seconds, both from three seconds on.
const Match = struct {
    extras: []const Extra,
    player: []const u8 = tagged,
    rule: []const u8 = "\n",
    manifest: []const [2][]const u8 = &.{},
    loss: f32 = 0,
    /// **A changed client**: its machine asks for each of these, an action and
    /// what it is about, in every tick of those two seconds by itself.
    asks: []const [2][]const u8 = &.{},
    asked: u32 = 0,
    /// Coins that are left on the host.
    coins: usize = 0,
    /// Bullets on each screen at the end, and pulls on the host.
    bullets: [2]u32 = @splat(0),
    pulls: f64 = -1,
    /// How long the boss's bar is on the client's screen, when there is one.
    bar: f32 = 0,
    client: sim_harness.PeerReport = undefined,

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame = InputFrame{};
        if (slot != 2 or tick < 180 or tick >= 300) return frame;
        frame.buttons |= @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, "fire") orelse return frame);
        if (tick % 12 == 0) frame.buttons |= @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, "jump") orelse return frame);
        return frame;
    }

    /// As if its player had just done them, a third of a second ago.
    fn ask(self: *Match, tick: u64, session: *Session, client: anytype) void {
        var list: [2]actions.Incoming = undefined;
        for (self.asks, list[0..self.asks.len]) |one, *asked| {
            const about = session.findEntityByName(one[1]) orelse return;
            self.asked += 1;
            asked.* = .{ .number = self.asked, .tick = tick - 20, .phase = .behaviours, .name = actions.nameHash(one[0]), .target = client.hostOf(about) };
        }
        var buffer: [256]u8 = undefined;
        const message = actions.encode(&buffer, list[0..self.asks.len]) orelse return;
        client.net.send(client.net.hostPeer().?.id, .actions, message, false) catch {};
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Match = @ptrCast(@alignCast(ctx));
        if (slot == 1) {
            self.pulls = components.variables_mod.getNumber(&session.world, "pulls") orelse -1;
            self.coins = session.world.entitiesWith(components.Collectible).len;
        }
        if (slot == 2 and tick >= 180 and tick < 300) if (driver.syncClient()) |client| self.ask(tick, session, client);
        if (slot == 2) if (session.findEntityByName("Boss")) |boss| {
            if (session.world.getComponent(boss, components.Health)) |health| self.bar = health.max;
        };
        var count: u32 = 0;
        var entities = session.world.entityIterator();
        while (entities.next()) |entity| {
            const name = session.world.getName(entity) orelse continue;
            count += @intFromBool(std.mem.startsWith(u8, name, "Bullet"));
        }
        // All but the one they are copies of.
        self.bullets[slot - 1] = count -| 1;
    }

    fn play(self: *Match) !void {
        var project = try test_project.createWith(.{
            .players = 2,
            .crates = 0,
            .dropper = false,
            .extra = self.extras,
            .files = &.{ .{ "scripts/player.lua", self.player }, .{ "scripts/rule.lua", self.rule }, bullet_file },
            .manifest = self.manifest,
        });
        defer project.deinit();
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .state_sync,
            .peers = 2,
            .ticks = 420,
            .conditions = .{ .latency_ms = 50, .jitter_ms = 10, .loss_percent = self.loss },
            .seed = 5,
            .verify_replay = true,
            .drive = .{ .ctx = self, .call = drive },
            .watch = .{ .ctx = self, .call = watch },
        });
        defer report.deinit(allocator);
        try expect(report.in_sync);
        try expectEqual(@as(?u64, null), report.replay_first_mismatch);
        self.client = report.peers[1];
        std.debug.print("bullets {any}, pulls {d}; {d} started, {d} refused, {d} asked for beside them\n", .{ self.bullets, self.pulls, self.client.actions_started, self.client.actions_refused, self.asked });
    }
};

const armed =
    \\function on_start(self)
    \\  self:add("Shooter", { projectile = zigame.world.find("Bullet"), rate = 5, action = "fire" })
    \\end
;

test "a gun fires as often as it does for the host's own player: one from the start, one picked up, one switched on" {
    var start = Match{ .extras = &.{ score, bullet, rule }, .player = armed };
    try start.play();
    try expectEqual([2]u32{ 10, 10 }, start.bullets);
    try expectEqual(@as(u64, 10), start.client.actions_started);
    try expectEqual(@as(u64, 0), start.client.actions_refused);

    var picked_up = Match{ .extras = &.{ score, bullet, rule }, .rule =
        \\function on_start(self)
        \\  zigame.after(1, function()
        \\    zigame.world.find("Two"):add("Shooter", { projectile = zigame.world.find("Bullet"), rate = 5, action = "fire" })
        \\  end)
        \\end
    };
    try picked_up.play();
    try expectEqual([2]u32{ 10, 10 }, picked_up.bullets);

    var switched_on = Match{ .extras = &.{ score, bullet, rule }, .player =
        \\function on_start(self)
        \\  self:add("Shooter", { projectile = zigame.world.find("Bullet"), rate = 5, action = "fire", enabled = false })
        \\end
    , .rule =
        \\function on_start(self)
        \\  zigame.after(1, function() zigame.world.find("Two"):set("Shooter", { enabled = true }) end)
        \\end
    };
    try switched_on.play();
    try expectEqual([2]u32{ 10, 10 }, switched_on.bullets);
}

test "behaviour clients_act_at_once: a player's own shots and pulls start as actions, and in a game of 1.0.0 go the way they did, until that is on" {
    const both =
        \\function on_start(self)
        \\  self:add("Tag", { value = "player" })
        \\  self:add("Shooter", { projectile = zigame.world.find("Bullet"), rate = 5, action = "fire" })
        \\end
    ;
    const boss = Extra{ .name = "Boss", .json = "{\"Transform\":{\"position\":[0,1,-8]},\"Health\":{\"current\":700,\"max\":1000},\"Replicated\":{\"fields\":\"Health.current\"}}" };
    for ([_]struct { manifest: []const [2][]const u8, at_once: bool }{
        .{ .manifest = &.{}, .at_once = true },
        .{ .manifest = &.{.{ "engine", "\"1.0.0\"" }}, .at_once = false },
        .{ .manifest = &.{ .{ "engine", "\"1.0.0\"" }, .{ "behaviour", "{\"clients_act_at_once\":true}" } }, .at_once = true },
    }) |case| {
        var match = Match{ .extras = &.{ score, bullet, rule, leverWith(""), boss }, .player = both, .manifest = case.manifest };
        try match.play();
        try expectEqual(@as(u64, if (case.at_once) 20 else 0), match.client.actions_started);
        try expectEqual(@as(u64, 0), match.client.actions_refused);
        // The host does each once either way. Before, a player's gun fired
        // shots of its own on their screen beside those.
        try expectEqual(@as(f64, 10), match.pulls);
        try expectEqual([2]u32{ 10, if (case.at_once) 10 else 20 }, match.bullets);
        // What is not sent of a component was its default.
        try expectEqual(@as(f32, if (case.at_once) 1000 else 100), match.bar);
    }
}

test "in a game of 1.0.0 the rules alone decide: a changed client that asks for shots and a coin beside them gets none" {
    const greedy = &[_][2][]const u8{ .{ "@shoot", "Two" }, .{ "@collect", "Coin" } };
    // Farther from the player than its rule gives it.
    const coin = Extra{ .name = "Coin", .json = "{\"Transform\":{\"position\":[1.6,0.4,0]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"gold\"},\"Collectible\":{\"radius\":1},\"Replicated\":{}}" };
    const both = tagged[0 .. tagged.len - "end\n".len] ++ "self:add(\"Shooter\", { projectile = zigame.world.find(\"Bullet\"), rate = 5, action = \"fire\" }) end\n";
    for ([_][]const [2][]const u8{ &.{}, greedy }) |asks| {
        var match = Match{ .extras = &.{ score, bullet, rule, coin }, .player = both, .manifest = &.{.{ "engine", "\"1.0.0\"" }}, .asks = asks };
        try match.play();
        try expectEqual(@as(u32, @intCast(120 * asks.len)), match.asked);
        try expectEqual(@as(u32, 10), match.bullets[0]);
        try expectEqual(@as(usize, 1), match.coins);
    }
}

test "a gun and a lever whose settings are sent work at once, whatever the snapshots make of the numbers" {
    // Half way between two hundredths; a rate somebody worked out; things told to five centimetres.
    const Case = struct { gun: []const u8, lever: []const u8, precision: []const u8 };
    for ([_]Case{
        .{ .gun = "\"rate\":5,\"muzzle\":[0,0.345,-0.5]", .lever = "0.345", .precision = "0.001" },
        .{ .gun = "\"rate\":4.655,\"muzzle\":[0,0.3,-0.5]", .lever = "0.345", .precision = "0.001" },
        .{ .gun = "\"rate\":5,\"muzzle\":[0,0.32,-0.5]", .lever = "0.33", .precision = "0.05" },
    }) |case| {
        const gun = try std.fmt.allocPrint(allocator, "{{\"Transform\":{{\"position\":[3,1,0]}},\"PlayerSlot\":{{\"slot\":2}},\"Shooter\":{{\"prefab_path\":\"prefabs/bullet.json\",{s}}},\"Replicated\":{{\"fields\":\"Transform,Shooter\",\"precision\":{s}}}}}", .{ case.gun, case.precision });
        defer allocator.free(gun);
        const lever = try std.fmt.allocPrint(allocator, "{{\"Transform\":{{\"position\":[0,0.4,0]}},\"Switch\":{{\"trigger\":\"interact\",\"action\":\"jump\",\"size\":[{s},1,1],\"reactions\":[{{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"pulls\",\"value\":\"1\"}}]}},\"Replicated\":{{\"fields\":\"Transform,Switch\",\"precision\":{s}}}}}", .{ case.lever, case.precision });
        defer allocator.free(lever);
        var match = Match{ .extras = &.{ score, bullet, rule, .{ .name = "Gun", .json = gun }, .{ .name = "Lever", .json = lever } } };
        try match.play();
        try expectEqual([2]u32{ 10, 10 }, match.bullets);
        try expectEqual(@as(f64, 10), match.pulls);
        try expectEqual(@as(u64, 20), match.client.actions_started);
        try expectEqual(@as(u64, 0), match.client.actions_refused);
    }
}

test "a turret the host puts a player at fires by their keys" {
    var match = Match{ .extras = &.{ score, bullet, rule, .{ .name = "Turret", .json = "{\"Transform\":{\"position\":[4,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"},\"Replicated\":{}}" } }, .rule =
        \\function on_start(self)
        \\  local turret = zigame.world.find("Turret")
        \\  turret:add("Shooter", { projectile = zigame.world.find("Bullet"), rate = 5, action = "fire" })
        \\  zigame.after(1, function() turret:add("PlayerSlot", { slot = 2 }) end)
        \\end
    };
    try match.play();
    try expectEqual([2]u32{ 10, 10 }, match.bullets);
}

test "a lever is pulled once a press: one that works from the start, one unlocked later, one for whoever was given the key" {
    var start = Match{ .extras = &.{ score, leverWith(""), rule } };
    try start.play();
    try expectEqual(@as(f64, 10), start.pulls);
    try expectEqual(@as(u64, 10), start.client.actions_started);
    try expectEqual(@as(u64, 0), start.client.actions_refused);

    var unlocked = Match{ .extras = &.{ score, leverWith(",\"enabled\":false"), rule }, .rule =
        \\function on_start(self)
        \\  zigame.after(1, function() zigame.world.find("Lever"):set("Switch", { enabled = true }) end)
        \\end
    };
    try unlocked.play();
    try expectEqual(@as(f64, 10), unlocked.pulls);

    var key = Match{ .extras = &.{ score, leverWith(",\"filter_tag\":\"key\""), rule }, .player = "\n", .rule =
        \\function on_start(self)
        \\  zigame.after(1, function() zigame.world.find("Two"):add("Tag", { value = "key" }) end)
        \\end
    };
    try key.play();
    try expectEqual(@as(f64, 10), key.pulls);
}

test "a gun the host made faster fires at the host's rate, and its player's machine shows no more shots of its own" {
    var match = Match{ .extras = &.{ score, bullet, rule }, .player = armed, .rule =
        \\function on_start(self)
        \\  zigame.after(1, function() zigame.world.find("Two"):set("Shooter", { rate = 10 }) end)
        \\end
    };
    try match.play();
    // A gun of ten a second is ready again after seven ticks: its countdown is
    // a float, and a hair of it is left after six.
    try expectEqual([2]u32{ 18, 18 }, match.bullets);
    // One or two are on their way when the first is refused, then one question
    // a second.
    try expect(match.client.actions_refused >= 2 and match.client.actions_refused <= 5);
    try expectEqual(match.client.actions_started, match.client.actions_refused);
}

test "a gun both know of fires once a shot when packets are lost" {
    var match = Match{ .extras = &.{ score, bullet, rule }, .player = armed, .loss = 20 };
    try match.play();
    try expectEqual([2]u32{ 10, 10 }, match.bullets);
    try expectEqual(@as(u64, 10), match.client.actions_started);
}
