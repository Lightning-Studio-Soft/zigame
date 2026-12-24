//! The engine's own actions as a match plays them (`action_handlers.zig`): a
//! coin, a coin two players reach for, a gate a plate opens, a lever and a
//! gun, over a network that delays and loses. Each asks what the players see
//! and what the host counted.
const std = @import("std");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const sim_harness = @import("../net/sim_harness.zig");
const sim_network = @import("../net/sim_network.zig");
const test_project = @import("../net/state_sync_test_project.zig");
const input_frame_mod = @import("../net/input_frame.zig");
const Driver = @import("../net/driver.zig").Driver;

const Session = ops_mod.Session;
const InputFrame = input_frame_mod.InputFrame;
const Extra = test_project.Extra;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A 150 ms round trip that comes in bursts, one packet in twenty lost.
const bad_wire = sim_network.Conditions{ .latency_ms = 75, .jitter_ms = 25, .loss_percent = 5 };

/// Walks on x at 3 m/s; carries the gun when the scene has a bullet for it.
const walker_script =
    \\function on_start(self)
    \\  self.slot = self:get("PlayerSlot").slot
    \\  self:add("Tag", { value = "player" })
    \\  local bullet = zigame.world.find("Bullet")
    \\  if bullet then self:add("Shooter", { projectile = bullet, rate = 5, muzzle = { 0, 0.3, -1 } }) end
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.slot)
    \\  local x = 0
    \\  if input.action("right") then x = x + 1 end
    \\  if input.action("left") then x = x - 1 end
    \\  local v = zigame.physics.get_velocity(self.id)
    \\  if v then zigame.physics.set_velocity(self.id, { x = x * 3, y = v.y, z = 0 }) end
    \\end
;

const score = Extra{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":0},{\"name\":\"pulls\",\"number\":0}]},\"Replicated\":{\"fields\":\"Variables\"}}" };

fn coinAt(comptime x: []const u8) Extra {
    return .{ .name = "Coin", .json = "{\"Transform\":{\"position\":[" ++ x ++ ",0.4,0]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"gold\"},\"Collectible\":{\"radius\":1,\"variable\":\"coins\"},\"Replicated\":{}}" };
}

fn byName(session: *Session, name: []const u8) ?u32 {
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

fn heightOf(session: *Session, name: []const u8) ?f32 {
    const transform = session.world.getComponent(byName(session, name) orelse return null, components.Transform) orelse return null;
    return transform.position[1];
}

fn numberOf(session: *Session, name: []const u8) f64 {
    return components.variables_mod.getNumber(&session.world, name) orelse -1;
}

fn play(extras: []const Extra, ticks: u64, drive: sim_harness.Drive, watch: sim_harness.Watch) !sim_harness.Report {
    var project = try test_project.createWith(.{
        .crates = 0,
        .dropper = false,
        .extra = extras,
        .files = &.{.{ "scripts/player.lua", walker_script }},
    });
    defer project.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = ticks,
        .conditions = bad_wire,
        .seed = 53,
        .verify_replay = true,
        .drive = drive,
        .watch = watch,
    });
    errdefer report.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("{s}", .{out.written()});
    try expect(report.in_sync);
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);
    for (report.peers[1..]) |client| {
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        try expectEqual(@as(u64, 0), client.actions_open);
    }
    return report;
}

/// Keys held between two ticks, by slot.
const Hold = struct {
    const One = struct { slot: u8, key: []const u8, from: u64, until: u64 };
    keys: []const One,

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *const Hold = @ptrCast(@alignCast(ctx));
        var frame = InputFrame{};
        for (self.keys) |one| {
            if (one.slot != slot or tick < one.from or tick >= one.until) continue;
            frame.buttons |= @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, one.key) orelse continue);
        }
        return frame;
    }

    fn hook(self: *Hold) sim_harness.Drive {
        return .{ .ctx = self, .call = drive };
    }
};

// ─── A coin ─────────────────────────────────────────────────────────────────

/// When each screen lost the coin and what it said of the score, in frames of
/// the host's (the network's own clock).
const Coins = struct {
    frame: u64 = 0,
    gone: [3]?u64 = @splat(null),
    shown: [3]f64 = @splat(0),
    /// How many times the number on that screen changed.
    changes: [3]u32 = @splat(0),
    there: [3]bool = @splat(false),

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Coins = @ptrCast(@alignCast(ctx));
        if (slot == 1) self.frame += 1;
        const index = slot - 1;
        const coin = byName(session, "Coin") != null;
        if (self.there[index] and !coin) self.gone[index] = self.frame;
        self.there[index] = coin;
        const now = numberOf(session, "coins");
        if (now >= 0 and now != self.shown[index]) {
            self.changes[index] += 1;
            self.shown[index] = now;
        }
    }
};

test "a coin is gone from its player's screen in the tick they touch it, and counts once" {
    var coins: Coins = .{};
    var hold = Hold{ .keys = &.{.{ .slot = 3, .key = "right", .from = 60, .until = 160 }} };
    var report = try play(&.{ score, coinAt("6") }, 420, hold.hook(), .{ .ctx = &coins, .call = Coins.watch });
    defer report.deinit(allocator);
    std.debug.print("coin: {any}\n", .{coins});
    for (report.peers[1..]) |client| {
        try expectEqual(@as(u64, @intFromBool(client.slot == 3)), client.actions_started);
        try expectEqual(@as(u64, 0), client.actions_refused);
    }
    try expectEqual([3]f64{ 1, 1, 1 }, coins.shown);
    try expectEqual([3]u32{ 1, 1, 1 }, coins.changes);
    try expectEqual([3]bool{ false, false, false }, coins.there);
    // The player who took it saw it go before the host had even heard; the
    // one who watched, once the host's word and the interpolation were over.
    try expect(coins.gone[2].? < coins.gone[0].?);
    try expect(coins.gone[1].? >= coins.gone[2].? + 12);
}

test "a coin two players reach for at once counts for one, and the other's own count goes back" {
    var coins: Coins = .{};
    var hold = Hold{ .keys = &.{
        .{ .slot = 2, .key = "right", .from = 60, .until = 75 },
        .{ .slot = 3, .key = "left", .from = 60, .until = 75 },
    } };
    var report = try play(&.{ score, coinAt("1.5") }, 420, hold.hook(), .{ .ctx = &coins, .call = Coins.watch });
    defer report.deinit(allocator);
    std.debug.print("coin: {any}\n", .{coins});
    var refused: u64 = 0;
    for (report.peers[1..]) |client| {
        try expectEqual(@as(u64, 1), client.actions_started);
        refused += client.actions_refused;
    }
    try expectEqual(@as(u64, 1), refused);
    try expectEqual(@as(u64, 1), report.peers[0].actions_confirmed);
    try expectEqual([3]f64{ 1, 1, 1 }, coins.shown);
    try expectEqual([3]bool{ false, false, false }, coins.there);
    // Both saw it go at their own touch.
    try expect(coins.gone[1].? <= coins.gone[0].? and coins.gone[2].? <= coins.gone[0].?);
}

// ─── A gate ─────────────────────────────────────────────────────────────────

const Gates = struct {
    frame: u64 = 0,
    /// The frame each screen saw the gate begin to rise.
    began: [3]?u64 = @splat(null),
    last: [3]f32 = @splat(1),
    /// The furthest it ever went down again there, and jumped up in one frame.
    fell: [3]f32 = @splat(0),
    jumped: [3]f32 = @splat(0),

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Gates = @ptrCast(@alignCast(ctx));
        if (slot == 1) self.frame += 1;
        const index = slot - 1;
        const height = heightOf(session, "Gate") orelse return;
        if (tick < 30) {
            self.last[index] = height;
            return;
        }
        const step = height - self.last[index];
        if (step > 0.001 and self.began[index] == null) self.began[index] = self.frame;
        self.fell[index] = @max(self.fell[index], -step);
        self.jumped[index] = @max(self.jumped[index], step);
        self.last[index] = height;
    }
};

test "a gate opens for its player at once, and they walk through it as the host has them" {
    // Three metres up at two a second: it clears the player's head 24 ticks
    // after the plate, and they are at the gate 37 after it.
    const plate = Extra{ .name = "Plate", .json = "{\"Transform\":{\"position\":[5,0.4,0]},\"Switch\":{\"link\":\"gate\",\"toggle\":false},\"Replicated\":{}}" };
    const gate = Extra{ .name = "Gate", .json = "{\"Transform\":{\"position\":[6.9,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"},\"Door\":{\"link\":\"gate\",\"move\":[0,3,0],\"speed\":2},\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.1,1,1]},\"Replicated\":{}}" };
    var gates: Gates = .{};
    var hold = Hold{ .keys = &.{.{ .slot = 3, .key = "right", .from = 60, .until = 180 }} };
    var report = try play(&.{ score, plate, gate }, 480, hold.hook(), .{ .ctx = &gates, .call = Gates.watch });
    defer report.deinit(allocator);
    std.debug.print("gate: {any}\n", .{gates});
    const walker = for (report.peers[1..]) |client| {
        if (client.slot == 3) break client;
    } else unreachable;
    try expectEqual(@as(u64, 1), walker.actions_started);
    try expectEqual(@as(u64, 1), walker.actions_confirmed);
    // Nobody pushed them back: they went under it here in the tick they did
    // on the host.
    try expect(walker.correction_max_cm < 2);
    try expect(gates.began[2].? < gates.began[0].?);
    try expect(gates.began[1].? >= gates.began[2].? + 12);
    for (gates.fell, gates.jumped, gates.last) |fell, jumped, last| {
        try expect(fell < 0.002);
        // Its own speed, 3.3 cm a tick, and what a hand-back may smooth.
        try expect(jumped < 0.06);
        try expect(@abs(last - 4) < 0.02);
    }
}

// ─── A lever ────────────────────────────────────────────────────────────────

/// One tick of `jump` at a time, by slot 2.
const Pulls = struct {
    presses: u32 = 0,
    last: u64 = 0,
    host: f64 = 0,
    own: f64 = 0,
    /// Ticks in which the number on the puller's own screen was not what they
    /// had pulled.
    wrong: u32 = 0,

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Pulls = @ptrCast(@alignCast(ctx));
        if (slot != 2 or tick < 60 or tick >= 960 or tick % 13 != 0) return .{};
        const key = InputFrame.buttonIndex(&session.input_map, "jump") orelse return .{};
        if (self.last != tick) self.presses += 1;
        self.last = tick;
        return .{ .buttons = @as(u64, 1) << key };
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Pulls = @ptrCast(@alignCast(ctx));
        const pulls = numberOf(session, "pulls");
        if (slot == 1) self.host = pulls;
        if (slot != 2) return;
        self.own = pulls;
        if (pulls >= 0 and pulls != @as(f64, @floatFromInt(session.actions.stats.started))) self.wrong += 1;
    }
};

test "a lever pulled by one-tick taps is pulled exactly as often on the host" {
    const lever = Extra{ .name = "Lever", .json = "{\"Transform\":{\"position\":[0,0.4,0]},\"Switch\":{\"trigger\":\"interact\",\"action\":\"jump\",\"size\":[1,1,1],\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"pulls\",\"value\":\"1\"}]},\"Replicated\":{}}" };
    var pulls: Pulls = .{};
    var report = try play(&.{ score, lever }, 1200, .{ .ctx = &pulls, .call = Pulls.drive }, .{ .ctx = &pulls, .call = Pulls.watch });
    defer report.deinit(allocator);
    std.debug.print("lever: {any}\n", .{pulls});
    try expect(pulls.presses > 60);
    try expectEqual(@as(f64, @floatFromInt(pulls.presses)), pulls.host);
    try expectEqual(pulls.host, pulls.own);
    try expectEqual(@as(u32, 0), pulls.wrong);
}

// ─── A gun ──────────────────────────────────────────────────────────────────

const Shots = struct {
    /// Bullets on each screen at once, the template aside.
    most: [3]u32 = @splat(0),
    now: [3]u32 = @splat(0),
    /// Of the target's health.
    health: [3]f32 = @splat(0),
    /// Times that number went up again.
    healed: [3]u32 = @splat(0),

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Shots = @ptrCast(@alignCast(ctx));
        const index = slot - 1;
        var bullets: u32 = 0;
        var entities = session.world.entityIterator();
        while (entities.next()) |entity| {
            const name = session.world.getName(entity) orelse continue;
            if (std.mem.startsWith(u8, name, "Bullet")) bullets += 1;
        }
        self.now[index] = bullets -| 1;
        self.most[index] = @max(self.most[index], self.now[index]);
        const target = byName(session, "Dummy") orelse return;
        const health = session.world.getComponent(target, components.Health) orelse return;
        if (tick > 30 and health.current > self.health[index]) self.healed[index] += 1;
        self.health[index] = health.current;
    }
};

test "a shot flies at once for the one who fires it, one bullet each, and every hit counts once" {
    const bullet = Extra{ .name = "Bullet", .json = "{\"Transform\":{\"position\":[0,40,40],\"scale\":[0.1,0.1,0.1]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"gold\"},\"Projectile\":{\"speed\":20,\"lifetime\":600,\"damage\":10,\"radius\":0.8},\"Replicated\":{}}" };
    const dummy = Extra{ .name = "Dummy", .json = "{\"Transform\":{\"position\":[3,0.6,-8]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"Health\":{\"current\":1000,\"max\":1000,\"invulnerable\":0},\"Replicated\":{\"fields\":\"Transform,Health.current\"}}" };
    var shots: Shots = .{};
    var hold = Hold{ .keys = &.{.{ .slot = 3, .key = "fire", .from = 60, .until = 420 }} };
    var report = try play(&.{ score, bullet, dummy }, 660, hold.hook(), .{ .ctx = &shots, .call = Shots.watch });
    defer report.deinit(allocator);
    std.debug.print("shots: {any}\n", .{shots});
    const shooter = for (report.peers[1..]) |client| {
        if (client.slot == 3) break client;
    } else unreachable;
    // Six seconds at five a second.
    try expect(shooter.actions_started >= 28 and shooter.actions_started <= 31);
    try expectEqual(shooter.actions_started, shooter.actions_confirmed);
    try expectEqual(@as(f32, 1000) - 10 * @as(f32, @floatFromInt(shooter.actions_started)), shots.health[0]);
    try expectEqual(shots.health[0], shots.health[1]);
    try expectEqual(shots.health[0], shots.health[2]);
    try expectEqual([3]u32{ 0, 0, 0 }, shots.healed);
    // Seven metres at twenty a second: two in the air at most, on every
    // screen. Twice as many would be each bullet and its double.
    try expect(shots.most[0] <= 2 and shots.most[1] <= 2 and shots.most[2] <= 2);
    try expectEqual([3]u32{ 0, 0, 0 }, shots.now);
}
