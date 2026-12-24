//! **What a player's screen shows is what the host counts** (docs/NETWORKING.md
//! → "Fair hits"): a player 150 ms away strikes three ways (a script's ray, a
//! `Shooter`'s bullet, a blade that is a `Hitbox`) at another player and at a
//! guard of the game's, some of it wide on purpose. Every blow is compared: did
//! it land on the screen of the one who struck, did the host count it. Then a
//! wall that saves whoever has been behind it for long enough, and a client that
//! says it saw everybody a second ago.
const std = @import("std");
const actions = @import("../net/actions.zig");
const components = @import("../components/mod.zig");
const input_frame_mod = @import("../net/input_frame.zig");
const lag_comp = @import("../net/lag_comp.zig");
const ops_mod = @import("ops.zig");
const sim_harness = @import("../net/sim_harness.zig");
const sim_network = @import("../net/sim_network.zig");
const test_match = @import("../net/test_match.zig");
const test_project = @import("../net/state_sync_test_project.zig");
const Driver = @import("../net/driver.zig").Driver;

const Session = ops_mod.Session;
const InputFrame = input_frame_mod.InputFrame;
const Extra = test_project.Extra;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The one who strikes plays on a client.
const gunner: u8 = 2;

// ─── The range ──────────────────────────────────────────────────────────────

/// Two of them back to back, both the same player's: one faces the runner's
/// lane, one the guard's.
const gunner_script =
    \\function on_start(self)
    \\  self.slot = self:get("PlayerSlot").slot
    \\  self.behind = self:get("Tag").value == "behind"
    \\  self.face = self.behind and 1 or -1
    \\  self:add("Shooter", { projectile = zigame.world.find("Bullet"), rate = 10, muzzle = { 0, 0, -0.6 }, action = self.behind and "up" or "fire" })
    \\  self.blade = self.behind and "slash_behind" or "slash"
    \\  zigame.net.on_action(self.blade, function(action)
    \\    local at = self:get("Transform").position
    \\    zigame.world.spawn_prefab("prefabs/slash.json", { x = at.x, y = at.y, z = at.z + self.face * 8 })
    \\  end)
    \\end
    \\function on_update(self, dt)
    \\  local keys = zigame.input.player(self.slot)
    \\  if keys.pressed(self.behind and "down" or "jump") then zigame.net.act(self.blade) end
    \\  if keys.pressed(self.behind and "right" or "left") then
    \\    local hit = zigame.physics.raycast(self:get("Transform").position, { x = 0, y = 0, z = self.face }, 50, { as_seen_by = self.slot, ignore = self.id })
    \\    if hit and hit.entity:has("Health") then hit.entity:set("Health", { current = hit.entity:get("Health").current - 1 }) end
    \\  end
    \\end
;

/// Back and forth on x at 4 m/s, three metres to each side.
const pacer_script =
    \\function on_start(self)
    \\  self.t = 0
    \\end
    \\function on_update(self, dt)
    \\  self.t = self.t + dt
    \\  zigame.physics.move(self.id, { x = (self.t % 3) < 1.5 and 4 or -4, y = 0, z = 0 })
    \\end
;

const slash_prefab =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Slash","parent":null,"components":{
    \\  "Transform":{},"Hitbox":{"size":[0.5,1.5,0.5]},"Damage":{"amount":1,"cooldown":5},"Lifetime":{"seconds":0.1},"Replicated":{}}}]}
;

/// How far the lanes are; half of the box of a bullet and a blade, and of a
/// body; the bullet's speed.
const lane: f32 = 8;
const reach: f32 = 0.5;
const body_half: f32 = 0.4;
const bullet_speed: f32 = 24;

const walks = "\"CharacterBody\":{\"radius\":0.4,\"height\":1.8},\"Health\":{\"current\":100000,\"max\":100000,\"invulnerable\":0},\"Script\":{\"path\":\"scripts/pacer.lua\"},\"Replicated\":{\"fields\":\"Transform,Health.current\"}";
const strikes = "\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/gunner.lua\"},\"Replicated\":{}";

const range = [_]Extra{
    .{ .name = "Bullet", .json = "{\"Transform\":{\"position\":[0,60,60]},\"Projectile\":{\"speed\":24,\"lifetime\":600,\"damage\":1,\"radius\":0.5},\"Replicated\":{}}" },
    .{ .name = "Front", .json = "{\"Transform\":{\"position\":[0,0.9,0]},\"Tag\":{\"value\":\"front\"}," ++ strikes ++ "}" },
    .{ .name = "Behind", .json = "{\"Transform\":{\"position\":[0,0.9,0],\"rotation\":[0,1,0,0]},\"Tag\":{\"value\":\"behind\"}," ++ strikes ++ "}" },
    .{ .name = "Runner", .json = "{\"Transform\":{\"position\":[-3,0.92,-8]},\"PlayerSlot\":{\"slot\":3}," ++ walks ++ "}" },
    .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[-3,0.92,8]}," ++ walks ++ "}" },
};

/// Hides the runner from the gunner from about a metre to the right on.
const wall = Extra{ .name = "Wall", .json = "{\"Transform\":{\"position\":[3,1.5,-6]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[2.5,1.5,0.1]}}" };

const Weapon = enum { ray, bullet, blade };
const Target = enum { runner, guard };
const Way = enum { either, left, right };

/// One blow: how it is meant, and what each side saw of it.
const Blow = struct {
    weapon: Weapon,
    target: Target = .runner,
    /// Where in the target it is aimed, metres from its middle.
    aim: f32 = 0,
    /// Which way the target has to run.
    way: Way = .either,
    /// The client's tick of the key.
    tick: u64 = 0,
    screen: bool = false,
    host: bool = false,
};

fn byName(session: *Session, name: []const u8) ?u32 {
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

fn placeOf(session: *Session, entity: u32) ?[3]f32 {
    const transform = session.world.getComponent(entity, components.Transform) orelse return null;
    return .{ transform.position[0], transform.position[1], transform.position[2] };
}

/// The finger on the trigger, and the eyes on both screens.
const Duel = struct {
    blows: []Blow,
    /// How many are struck.
    count: usize = 0,
    /// Each target's place on the client's screen, a frame ago.
    last: [2]?f32 = @splat(null),
    health: [2]f32 = @splat(100000),
    /// The bullet the client watches fly.
    bullet: ?struct { entity: u32, place: [3]f32 } = null,
    /// How late the gunner sees the others, and how far back the host looks for
    /// it, quarter ticks.
    said: Lag = .{},
    looked: Lag = .{},

    const Lag = struct {
        sum: u64 = 0,
        count: u64 = 0,
        most: u8 = 0,

        fn add(self: *Lag, lag: u8) void {
            self.sum += lag;
            self.count += 1;
            self.most = @max(self.most, lag);
        }

        fn ms(lag: f64) f64 {
            return lag / lag_comp.lag_steps_per_tick * 1000 / 60;
        }

        fn meanMs(self: *const Lag) f64 {
            return ms(@as(f64, @floatFromInt(self.sum)) / @as(f64, @floatFromInt(@max(self.count, 1))));
        }
    };

    const names = [2][]const u8{ "Runner", "Guard" };
    const keys = [2][3][]const u8{ .{ "left", "fire", "jump" }, .{ "right", "up", "down" } };
    /// Ticks between two blows, more than any of them takes.
    const gap = 60;

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Duel = @ptrCast(@alignCast(ctx));
        if (slot != gunner) return null;
        var frame = InputFrame{};
        for (names, &self.last, 0..) |name, *last, side| {
            const place = placeOf(session, byName(session, name) orelse continue) orelse continue;
            defer last.* = place[0];
            const before = last.* orelse continue;
            if (tick < 180 or self.count == self.blows.len) continue;
            if (self.count > 0 and tick < self.blows[self.count - 1].tick + gap) continue;
            const blow = &self.blows[self.count];
            if (@backingInt(blow.target) != side) continue;
            const step = place[0] - before;
            // Where it will be on this screen when the blow gets there.
            const flight: f32 = switch (blow.weapon) {
                .ray => 0,
                .bullet => (lane - 0.6 - reach) / bullet_speed * 60,
                .blade => 1,
            };
            const ahead = place[0] + step * flight - blow.aim;
            if (@abs(step) < 0.02 or (ahead - step < 0) == (ahead < 0)) continue;
            if (blow.way != .either and (blow.way == .right) != (step > 0)) continue;
            // It turns round at three metres: nobody leads across that.
            if (@abs(place[0] + step * flight) > 2 or @abs(place[0]) > 2.9) continue;
            frame.buttons |= @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, keys[side][@backingInt(blow.weapon)]) orelse continue);
            blow.tick = tick;
            blow.screen = blow.weapon == .ray and @abs(place[0]) <= body_half;
            self.count += 1;
        }
        return frame;
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Duel = @ptrCast(@alignCast(ctx));
        if (tick > 180) {
            if (driver.syncHost()) |host| self.looked.add(host.applied_lags[gunner - 1]);
            if (driver.syncClient()) |client| self.said.add(client.view_lags[@intCast((client.tick - 1) % client.view_lags.len)]);
        }
        if (slot == 1) return self.watchHost(tick, session);
        if (slot != gunner or self.count == 0) return;
        const blow = &self.blows[self.count - 1];
        const target = placeOf(session, byName(session, names[@backingInt(blow.target)]) orelse return) orelse return;
        switch (blow.weapon) {
            .ray => {},
            .bullet => self.watchBullet(tick, session, blow),
            .blade => if (byName(session, "Slash") != null and @abs(target[0]) <= reach and tick <= blow.tick + 12) {
                blow.screen = true;
            },
        }
        if (blow.weapon != .bullet) self.bullet = null;
    }

    /// Whoever lost health was met by the last blow at them.
    fn watchHost(self: *Duel, tick: u64, session: *Session) void {
        for (names, &self.health, 0..) |name, *known, side| {
            const health = session.world.getComponent(byName(session, name) orelse continue, components.Health) orelse continue;
            defer known.* = health.current;
            if (health.current >= known.*) continue;
            for (0..self.count) |back| {
                const blow = &self.blows[self.count - 1 - back];
                if (blow.tick >= tick or @backingInt(blow.target) != side) continue;
                blow.host = true;
                break;
            }
        }
    }

    /// Gone in the lane, it landed: the host's word for it comes when it would
    /// be far behind.
    fn watchBullet(self: *Duel, tick: u64, session: *Session, blow: *Blow) void {
        if (self.bullet) |*flying| {
            if (placeOf(session, flying.entity)) |place| {
                flying.place = place;
                return;
            }
            if (@abs(@abs(flying.place[2]) - lane) < 1) blow.screen = true;
            self.bullet = null;
            return;
        }
        if (tick > blow.tick + 3) return;
        var entities = session.world.entityIterator();
        while (entities.next()) |entity| {
            const projectile = session.world.getComponent(entity, components.Projectile) orelse continue;
            const place = placeOf(session, entity) orelse continue;
            if (projectile.pictured and @abs(place[2]) < 3) self.bullet = .{ .entity = entity, .place = place };
        }
    }
};

const far = sim_network.Conditions{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 };

/// Play a project with `net` for as long as it takes to strike every one of
/// `blows`; the report is the caller's.
fn strike(comptime net: []const u8, extras: []const Extra, blows: []Blow) !sim_harness.Report {
    var project = try test_project.createWith(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = extras,
        .files = &.{ .{ "scripts/gunner.lua", gunner_script }, .{ "scripts/pacer.lua", pacer_script }, .{ "prefabs/slash.json", slash_prefab } },
        .net = net,
    });
    defer project.deinit();
    var hands: Duel = .{ .blows = blows };
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .players = 3,
        .host_idle = true,
        .ticks = 300 + blows.len * 190,
        .conditions = far,
        .input_rate = 0,
        .seed = 151,
        .verify_replay = true,
        .drive = .{ .ctx = &hands, .call = Duel.drive },
        .watch = .{ .ctx = &hands, .call = Duel.watch },
    });
    errdefer report.deinit(allocator);
    try expect(report.in_sync);
    // The host's own replay judges every blow alike.
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);
    try expectEqual(report.ticks, report.replay_ticks_compared);
    try expectEqual(blows.len, hands.count);
    std.debug.print("net {s}: the gunner sees the others {d:.0} ms late, {d:.0} at most; the host looks back {d:.0} ms, {d:.0} at most\n", .{ net, hands.said.meanMs(), Duel.Lag.ms(@floatFromInt(hands.said.most)), hands.looked.meanMs(), Duel.Lag.ms(@floatFromInt(hands.looked.most)) });
    return report;
}

/// Of the blows of one kind: how many landed on the screen of the one who
/// struck, how many the host counted, and how often the two said the same.
const Score = struct { shown: u32 = 0, counted: u32 = 0, same: u32 = 0, of: u32 = 0, blade: bool = false };

fn duel(comptime net: []const u8) ![3][2]Score {
    // The outer two are misses, and have to stay it.
    const aims = [_]f32{ 0, -0.75, 0.2, 0.75, -0.2 };
    var blows: [aims.len * 6]Blow = undefined;
    for (&blows, 0..) |*blow, index| blow.* = .{
        .weapon = @fromBackingInt(@as(u2, @intCast(index % 3))),
        .target = @fromBackingInt(@as(u1, @intCast(index / 3 % 2))),
        .aim = aims[index / 6],
    };
    var report = try strike(net, &range, &blows);
    defer report.deinit(allocator);
    var scores: [3][2]Score = @splat(@splat(.{}));
    for (blows) |blow| {
        const score = &scores[@backingInt(blow.weapon)][@backingInt(blow.target)];
        score.of += 1;
        score.blade = blow.weapon == .blade;
        score.shown += @intFromBool(blow.screen);
        score.counted += @intFromBool(blow.host);
        score.same += @intFromBool(blow.screen == blow.host);
    }
    std.debug.print("fair hits, net {s}: shown on the own screen / counted by the host / the same, of all\n", .{net});
    for (scores, [_][]const u8{ "a ray", "a bullet", "a blade" }) |row, name| {
        std.debug.print("  {s}: at the other player {d} / {d} / {d} of {d}, at a guard {d} / {d} / {d} of {d}\n", .{ name, row[0].shown, row[0].counted, row[0].same, row[0].of, row[1].shown, row[1].counted, row[1].same, row[1].of });
    }
    std.debug.print("  the host: {any}, {d} actions late, {d} ticks at most; {d} ticks in {d} ms\n", .{ report.peers[0].hits, report.peers[0].actions_late, report.peers[0].actions_late_max, report.ticks, report.wall_ms });
    return scores;
}

test "fair hits: at 150 ms and 5 % loss a ray, a bullet and a blade land on the host where they landed on the screen" {
    const scores = try duel("{\"fair_hits\":true}");
    for (scores) |row| {
        for (row) |score| {
            try expectEqual(@as(u32, 5), score.of);
            // Three of the five are aimed to land; a blade stands there long
            // enough for one more to run into it.
            try expect(score.shown == 3 or row[0].blade and score.shown == 4);
            try expectEqual(score.of, score.same);
        }
    }
}

test "without fair hits only a ray at a player is judged as it was seen, as before" {
    // Far enough back for this ping, as with fair hits.
    const scores = try duel("{\"rewind_max_ms\":700}");
    try expectEqual(@as(u32, 5), scores[0][0].same);
    try expectEqual(@as(u32, 0), scores[0][1].counted);
    for (scores[1..]) |row| {
        for (row) |score| try expectEqual(@as(u32, 0), score.counted);
    }
}

/// Rays and bullets at the runner, on their way behind the wall and out of it:
/// how many of each the host counted.
fn pastTheWall(comptime net: []const u8) ![2]u32 {
    var blows: [8]Blow = undefined;
    for (&blows, 0..) |*blow, index| blow.* = .{
        .weapon = if (index % 2 == 0) .ray else .bullet,
        .way = if (index / 2 % 2 == 0) .right else .left,
    };
    var report = try strike(net, &(range ++ [_]Extra{wall}), &blows);
    defer report.deinit(allocator);
    var counted: [2]u32 = @splat(0);
    for (blows) |blow| {
        // On the screen of the one who struck each of them landed.
        try expect(blow.screen);
        counted[@intFromBool(blow.way == .left)] += @intFromBool(blow.host);
    }
    std.debug.print("a wall, net {s}: of 4 on their way behind it {d} counted, of 4 on their way out {d}; the host {any}\n", .{ net, counted[0], counted[1], report.peers[0].hits });
    return counted;
}

test "fair hits: whoever had been behind a wall for longer than the project's cover is not hit through it" {
    // Out of sight for some 290 of the 540 ms the gunner is behind.
    try expectEqual([2]u32{ 0, 4 }, try pastTheWall("{\"fair_hits\":true,\"cover_ms\":150}"));
    try expectEqual([2]u32{ 4, 4 }, try pastTheWall("{\"fair_hits\":true,\"cover_ms\":400}"));
}

/// Says it saw everybody a second ago, whatever it drew.
const Liar = struct {
    lies: bool,
    /// The furthest the host looked back for it, quarter ticks.
    most: u8 = 0,
    ping_ms: f32 = 0,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, _: *Session, driver: *Driver) void {
        const self: *Liar = @ptrCast(@alignCast(ctx));
        if (tick < 120) return;
        if (slot == gunner and self.lies) driver.syncClient().?.view_lags = @splat(255);
        if (slot != 1) return;
        const host = driver.syncHost().?;
        self.most = @max(self.most, host.applied_lags[gunner - 1]);
        for (host.net.peers.items) |peer| self.ping_ms = @max(self.ping_ms, peer.rtt_ms);
    }
};

fn lookedBack(comptime net: []const u8, lies: bool) !Liar {
    var project = try test_project.createWith(.{ .players = 2, .crates = 0, .dropper = false, .net = net });
    defer project.deinit();
    var liar = Liar{ .lies = lies };
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .ticks = 400,
        .conditions = .{ .latency_ms = 20, .jitter_ms = 5, .loss_percent = 5 },
        .seed = 9,
        .verify_replay = true,
        .watch = .{ .ctx = &liar, .call = Liar.watch },
    });
    defer report.deinit(allocator);
    try expect(report.in_sync);
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);
    std.debug.print("a client, net {s}, {s}: looked back {d:.0} ms at most, ping {d:.0} ms\n", .{ net, if (lies) "that lies" else "that does not", Duel.Lag.ms(@floatFromInt(liar.most)), liar.ping_ms });
    return liar;
}

test "fair hits: a client that says it saw the others a second ago is believed as far as its ping explains" {
    const honest = try lookedBack("{\"fair_hits\":true}", false);
    const liar = try lookedBack("{\"fair_hits\":true}", true);
    const before = try lookedBack("{}", true);
    // Half a second, whoever says so.
    try expect(before.most >= 119);
    // Its ping, three ticks of input buffer, the interpolation, and a tenth of
    // a second for what is lost on the way.
    const explained: u8 = @intFromFloat((liar.ping_ms + 50 + 100 + 100) * 60 / 1000 * lag_comp.lag_steps_per_tick + 1);
    try expect(liar.most <= explained);
    // And the honest one is never held back.
    try expect(honest.most < liar.most and honest.most > 0);
}

test "fair hits: a client that dates its shots half a second back looks back no further than its ping explains" {
    var match = try test_match.Match.begin(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = &range,
        .files = &.{ .{ "scripts/gunner.lua", gunner_script }, .{ "scripts/pacer.lua", pacer_script } },
        .net = "{\"fair_hits\":true}",
    }, .{ .latency_ms = 20, .jitter_ms = 0, .loss_percent = 0 });
    defer match.deinit();
    const client = try match.join();
    const host = match.hostSync();
    const gun = match.host.findEntityByName("Front").?;
    for (1..9) |number| {
        match.run(20);
        try test_match.claim(client, &.{.{ .number = @intCast(number), .tick = host.tick - 30, .phase = .behaviours, .name = actions.nameHash("@shoot"), .target = gun }});
    }
    match.run(60);
    try expectEqual(@as(u64, 8), match.host.actions.stats.confirmed);
    try expect(match.host.actions.stats.late_max >= 29);
    var most: u8 = 0;
    const shots = &match.host.actions.shots;
    try expect(shots.total > 0);
    for (shots.ring[0..@intCast(@min(shots.total, shots.ring.len))]) |*shot| most = @max(most, shot.lag);
    const ping = host.net.peers.items[0].rtt_ms;
    std.debug.print("a client whose shots are half a second old: looked back {d:.0} ms at most, ping {d:.0} ms\n", .{ Duel.Lag.ms(@floatFromInt(most)), ping });
    const explained: u8 = @intFromFloat((ping + 50 + 100 + 100) * 60 / 1000 * lag_comp.lag_steps_per_tick + 1);
    try expect(most > 0 and most <= explained);
}
