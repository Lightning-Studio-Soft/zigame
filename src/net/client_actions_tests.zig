//! Predicted actions as a match plays them: a host and two clients over a
//! network that delays and loses, and what every machine shows in every tick.
//! Nothing here looks inside `client_actions.zig`: a test asks what a person
//! at that screen would see, and what the host counted.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");
const input_frame_mod = @import("input_frame.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const InputFrame = input_frame_mod.InputFrame;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// 75 ms each way with bursts: a 150 ms round trip, and one packet in twenty
/// never arrives.
pub const bad_wire = @import("sim_network.zig").Conditions{ .latency_ms = 75, .jitter_ms = 25, .loss_percent = 5 };

fn byName(session: *Session, name: []const u8) ?u32 {
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

fn countNamed(session: *Session, name: []const u8) u32 {
    var count: u32 = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        count += @intFromBool(std.mem.eql(u8, found, name));
    }
    return count;
}

fn printReport(report: *const sim_harness.Report) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("{s}", .{out.written()});
}

/// A press of `jump` for one single tick, every `every` ticks: what a player
/// taps, and what one lost packet can hide from the host for good.
const Taps = struct {
    every: u64 = 17,
    /// The ticks between them, so every action is settled at the end.
    from: u64 = 60,
    until: u64,
    presses: [4]u32 = @splat(0),
    last: [4]u64 = @splat(std.math.maxInt(u64)),

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Taps = @ptrCast(@alignCast(ctx));
        if (slot < 2 or slot > 4 or tick < self.from or tick >= self.until) return .{};
        if ((tick + @as(u64, slot) * 5) % self.every != 0) return .{};
        const button = InputFrame.buttonIndex(&session.input_map, "jump") orelse return .{};
        if (self.last[slot - 1] != tick) self.presses[slot - 1] += 1;
        self.last[slot - 1] = tick;
        return .{ .buttons = @as(u64, 1) << button };
    }
};

// ─── A spell ────────────────────────────────────────────────────────────────

/// Every tap casts: one mana, one bolt that lives a second and a half. Every
/// fifth is one only the host knows to be impossible, when `doom` is set.
fn casterScript(comptime doom: []const u8) []const u8 {
    return "local doom = " ++ doom ++
        \\
        \\function on_start(self)
        \\  self.slot = self:get("PlayerSlot").slot
        \\  self.mana = zigame.world.find("Mana" .. self.slot)
        \\  self.presses, self.refusals = 0, 0
        \\  zigame.net.on_action("cast", function(action)
        \\    if action.tick < (self.ready or 0) then return false, "not ready" end
        \\    if action.data.doomed and not action.predicted then return false, "the host says no" end
        \\    self.ready = action.tick + 12
        \\    self.mana:set("Health", { current = self.mana:get("Health").current - 1 })
        \\    local at = self:get("Transform").position
        \\    local bolt = zigame.world.spawn("Bolt" .. self.slot .. "n" .. action.number)
        \\    bolt:add("Transform", { position = { x = at.x, y = at.y + 1, z = at.z - 1 } })
        \\    bolt:add("Lifetime", { seconds = 1.5 })
        \\    bolt:add("Replicated", {})
        \\  end)
        \\  zigame.on("action_refused", function(event) self.refusals = self.refusals + 1 end)
        \\end
        \\function on_update(self, dt)
        \\  if zigame.input.player(self.slot).pressed("jump") then
        \\    self.presses = self.presses + 1
        \\    zigame.net.act("cast", nil, { doomed = doom and self.presses % 5 == 0 or false })
        \\  end
        \\end
    ;
}

fn manaExtras() [3]test_project.Extra {
    var extras: [3]test_project.Extra = undefined;
    inline for (&extras, 1..) |*extra, slot| extra.* = .{
        .name = std.fmt.comptimePrint("Mana{d}", .{slot}),
        .json = "{\"Transform\":{},\"Health\":{\"current\":1000,\"max\":1000},\"Replicated\":{\"fields\":\"Health.current\"}}",
    };
    return extras;
}

/// What every screen showed of the casts.
const Casts = struct {
    /// By slot - 1. Ticks in which a client's mana was not what its own casts
    /// had made it: the counter jumped back, or counted one twice.
    wrong_mana: [4]u32 = @splat(0),
    /// The first of them, and what it showed.
    first_wrong: ?struct { slot: u8, tick: u64, shown: f32, meant: f32 } = null,
    /// Casts whose bolt was on that screen in the tick of the key.
    at_once: [4]u32 = @splat(0),
    /// Ticks with the same bolt there twice, on any machine.
    doubled: u32 = 0,
    started: [4]u64 = @splat(0),
    /// At the end: what the host has for each slot, and each client itself.
    host_mana: [4]f32 = @splat(0),
    own_mana: [4]f32 = @splat(0),
    /// Bolts still there at the end, on any machine.
    left: u32 = 0,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Casts = @ptrCast(@alignCast(ctx));
        if (slot == 1) {
            for (0..3) |index| self.host_mana[index] = mana(session, @intCast(index + 1)) orelse 0;
        } else if (driver.syncClient() != null) {
            const stats = session.actions.stats;
            const shown = mana(session, slot) orelse return;
            const meant: f32 = @floatFromInt(1000 - @as(i64, @intCast(stats.started)) + @as(i64, @intCast(stats.refused)));
            if (shown != meant) {
                self.wrong_mana[slot - 1] += 1;
                if (self.first_wrong == null) self.first_wrong = .{ .slot = slot, .tick = tick, .shown = shown, .meant = meant };
            }
            self.own_mana[slot - 1] = shown;
            if (stats.started != self.started[slot - 1]) {
                self.started[slot - 1] = stats.started;
                var buffer: [24]u8 = undefined;
                const name = std.fmt.bufPrint(&buffer, "Bolt{d}n{d}", .{ slot, stats.started }) catch return;
                self.at_once[slot - 1] += @intFromBool(byName(session, name) != null);
            }
        }
        self.left = 0;
        var entities = session.world.entityIterator();
        while (entities.next()) |entity| {
            const name = session.world.getName(entity) orelse continue;
            if (!std.mem.startsWith(u8, name, "Bolt")) continue;
            self.left += 1;
            if (countNamed(session, name) > 1) self.doubled += 1;
        }
    }

    fn mana(session: *Session, slot: u8) ?f32 {
        var buffer: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "Mana{d}", .{slot}) catch return null;
        const entity = byName(session, name) orelse return null;
        const health = session.world.getComponent(entity, components.Health) orelse return null;
        return health.current;
    }
};

fn playCasts(comptime doom: []const u8, ticks: u64) !struct { casts: Casts, taps: Taps, report: sim_harness.Report } {
    const extras = manaExtras();
    var project = try test_project.createWith(.{
        .crates = 0,
        .dropper = false,
        .extra = &extras,
        .files = &.{.{ "scripts/player.lua", comptime casterScript(doom) }},
    });
    defer project.deinit();
    var casts: Casts = .{};
    var taps = Taps{ .until = ticks - 240 };
    const report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = ticks,
        .conditions = bad_wire,
        .seed = 31,
        .verify_replay = true,
        .drive = .{ .ctx = &taps, .call = Taps.drive },
        .watch = .{ .ctx = &casts, .call = Casts.watch },
    });
    return .{ .casts = casts, .taps = taps, .report = report };
}

test "a predicted action: every tap casts at once on the player's screen and exactly once on the host" {
    var played = try playCasts("false", 1200);
    defer played.report.deinit(allocator);
    const report = &played.report;
    try printReport(report);
    std.debug.print("casts: {any}\n", .{played.casts});
    try expect(report.in_sync);
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);
    try expectEqual(report.ticks, report.replay_ticks_compared);
    var confirmed: u64 = 0;
    for (report.peers[1..]) |client| {
        const index = client.slot - 1;
        const presses = played.taps.presses[index];
        try expect(presses > 40);
        // Every key was heard, and every one of them counted once.
        try expectEqual(@as(u64, presses), client.actions_started);
        try expectEqual(@as(u64, presses), client.actions_confirmed);
        try expectEqual(@as(u64, 0), client.actions_refused);
        try expectEqual(@as(u64, 0), client.actions_open);
        try expectEqual(@as(f32, @floatFromInt(1000 - presses)), played.casts.host_mana[index]);
        // On that player's own screen it was there in the same tick, and the
        // number never jumped.
        try expectEqual(presses, played.casts.at_once[index]);
        try expectEqual(@as(u32, 0), played.casts.wrong_mana[index]);
        try expectEqual(played.casts.host_mana[index], played.casts.own_mana[index]);
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        confirmed += client.actions_confirmed;
    }
    try expectEqual(confirmed, report.peers[0].actions_confirmed);
    // Nobody ever saw one bolt twice, and none stayed behind.
    try expectEqual(@as(u32, 0), played.casts.doubled);
    try expectEqual(@as(u32, 0), played.casts.left);
}

test "a predicted action the host refuses goes back: its mana, its bolt and what its script had written down" {
    var played = try playCasts("true", 1200);
    defer played.report.deinit(allocator);
    const report = &played.report;
    try printReport(report);
    std.debug.print("casts: {any}\n", .{played.casts});
    try expect(report.in_sync);
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);
    for (report.peers[1..]) |client| {
        const index = client.slot - 1;
        const presses = played.taps.presses[index];
        const refused = presses / 5;
        try expectEqual(@as(u64, presses), client.actions_started);
        try expectEqual(@as(u64, refused), client.actions_refused);
        try expectEqual(@as(u64, presses - refused), client.actions_confirmed);
        try expectEqual(@as(f32, @floatFromInt(1000 - (presses - refused))), played.casts.host_mana[index]);
        try expectEqual(presses, played.casts.at_once[index]);
        try expectEqual(@as(u32, 0), played.casts.wrong_mana[index]);
        try expectEqual(played.casts.host_mana[index], played.casts.own_mana[index]);
    }
    try expectEqual(@as(u32, 0), played.casts.doubled);
    try expectEqual(@as(u32, 0), played.casts.left);
}

// ─── A lever far away ───────────────────────────────────────────────────────

/// One action that moves a thing out of the player's reach, takes another
/// away with what hangs under it, turns a lamp red, which nobody is sent, and
/// plays a sound. The first pull is one only the host knows to be impossible.
const lever_script =
    \\function on_start(self)
    \\  self.slot = self:get("PlayerSlot").slot
    \\  self.pulls = 0
    \\  zigame.net.on_action("raise", function(action)
    \\    if action.data.doomed and not action.predicted then return false, "the host says no" end
    \\    zigame.world.find("Bridge"):set("Transform", { position = { x = 4, y = 3, z = -30 } })
    \\    zigame.world.find("Crystal"):destroy_tree()
    \\    zigame.world.find("Lamp"):set("MeshRenderer", { material = "red" })
    \\    zigame.audio.play("blip.wav")
    \\  end)
    \\end
    \\function on_update(self, dt)
    \\  if zigame.input.player(self.slot).pressed("jump") then
    \\    self.pulls = self.pulls + 1
    \\    zigame.net.act("raise", nil, { doomed = self.pulls == 1 })
    \\  end
    \\end
;

/// The lever's match: a bridge, a crystal and what glows in it, a lamp and the
/// sound of one blip, and what a test has `more`.
pub fn leverProject(more: []const test_project.Extra) !test_project.Created {
    var extra: [5]test_project.Extra = undefined;
    extra[0..4].* = .{
        .{ .name = "Bridge", .json = "{\"Transform\":{\"position\":[4,0,-30]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Replicated\":{}}" },
        .{ .name = "Crystal", .json = "{\"Transform\":{\"position\":[-4,1,-30]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"gold\"},\"Replicated\":{}}" },
        .{ .name = "Glow", .parent = "Crystal", .json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"sphere\"}}" },
        .{ .name = "Lamp", .json = "{\"Transform\":{\"position\":[0,1,-30]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"blue\"}}" },
    };
    @memcpy(extra[4..][0..more.len], more);
    var project = try test_project.createWith(.{
        .crates = 0,
        .dropper = false,
        .extra = extra[0 .. 4 + more.len],
        .files = &.{.{ "scripts/player.lua", lever_script }},
    });
    errdefer project.deinit();
    const clip = try std.fs.path.join(allocator, &.{ project.root, "blip.wav" });
    defer allocator.free(clip);
    try @import("../audio/audio.zig").wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 1, 440);
    return project;
}

/// When each thing changed on each screen, in that machine's own ticks.
pub const Timeline = struct {
    const Part = enum { bridge, crystal, glow, lamp, sound };
    const parts = std.enums.values(Part).len;
    const pulls = [_]u64{ 90, 330 };

    state: [3][parts]bool = @splat(.{ false, true, true, false, false }),
    changes: [3][parts][6]u64 = @splat(@splat(@splat(0))),
    counts: [3][parts]u32 = @splat(@splat(0)),
    /// The puller's: when its actions began and when the refusal came.
    began: [2]u64 = @splat(0),
    refused: u64 = 0,
    seen: @import("actions.zig").Stats = .{},
    bridge: [3]f32 = @splat(0),

    pub fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        if (slot != 2 or std.mem.indexOfScalar(u64, &pulls, tick) == null) return .{};
        return .{ .buttons = @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, "jump") orelse return .{}) };
    }

    pub fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Timeline = @ptrCast(@alignCast(ctx));
        const index = slot - 1;
        if (slot != 1 and driver.syncClient() == null) return;
        if (slot == 2) {
            const stats = session.actions.stats;
            if (stats.started > self.seen.started and stats.started <= 2) self.began[@intCast(stats.started - 1)] = tick;
            if (stats.refused > self.seen.refused) self.refused = tick;
            self.seen = stats;
        }
        const bridge = session.world.getComponent(byName(session, "Bridge") orelse return, components.Transform) orelse return;
        self.bridge[index] = bridge.position[1];
        self.note(index, .bridge, tick, bridge.position[1] > 1.5);
        const crystal = byName(session, "Crystal");
        const whole = if (crystal) |entity| session.world.getComponent(entity, components.MeshRenderer) != null else false;
        self.note(index, .crystal, tick, whole);
        const glow = byName(session, "Glow");
        self.note(index, .glow, tick, if (glow) |entity| session.world.getParent(entity) == crystal and crystal != null else false);
        const lamp = session.world.getComponent(byName(session, "Lamp") orelse return, components.MeshRenderer) orelse return;
        self.note(index, .lamp, tick, std.mem.eql(u8, lamp.getMaterial(), "red"));
        self.note(index, .sound, tick, if (session.audio) |sound| sound.oneShotCount() > 0 else false);
    }

    fn note(self: *Timeline, index: usize, part: Part, tick: u64, now: bool) void {
        const place = @backingInt(part);
        if (self.state[index][place] == now) return;
        self.state[index][place] = now;
        const count = &self.counts[index][place];
        if (count.* < 6) self.changes[index][place][count.*] = tick;
        count.* += 1;
    }

    fn of(self: *const Timeline, slot: u8, part: Part) []const u64 {
        const place = @backingInt(part);
        return self.changes[slot - 1][place][0..@min(self.counts[slot - 1][place], 6)];
    }
};

test "what an action moved, took away and played comes back when the host refuses, and stays when it does not" {
    var project = try leverProject(&.{});
    defer project.deinit();
    var line: Timeline = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = 540,
        .conditions = bad_wire,
        .seed = 7,
        .verify_replay = true,
        .drive = .{ .ctx = &line, .call = Timeline.drive },
        .watch = .{ .ctx = &line, .call = Timeline.watch },
    });
    defer report.deinit(allocator);
    try printReport(&report);
    std.debug.print("lever: began {any}, refused {d}, bridge {any}\n", .{ line.began, line.refused, line.bridge });
    for (1..4) |slot| for (std.enums.values(Timeline.Part)) |part| {
        std.debug.print("  slot {d} {t}: {any}\n", .{ slot, part, line.of(@intCast(slot), part) });
    };
    try expect(report.in_sync);
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);
    // On the puller's screen: at once, back when the word comes, at once
    // again, and there it stays.
    const began = line.began;
    try expect(line.refused > began[0] and line.refused < began[0] + 60);
    for ([_]Timeline.Part{ .crystal, .glow, .lamp }) |part| {
        try std.testing.expectEqualSlices(u64, &.{ began[0], line.refused, began[1] }, line.of(2, part));
    }
    // Nothing pulls the mix here, so the second sound rings to the end.
    try std.testing.expectEqualSlices(u64, &.{ began[0], line.refused, began[1] }, line.of(2, .sound));
    // The bridge glides back.
    const bridge = line.of(2, .bridge);
    try expectEqual(@as(usize, 3), bridge.len);
    try expect(bridge[0] == began[0] and bridge[1] >= line.refused and bridge[1] <= line.refused + 12 and bridge[2] == began[1]);
    // Everybody else saw the one pull that counted.
    for ([_]u8{ 1, 3 }) |slot| for ([_]Timeline.Part{ .bridge, .crystal, .glow }) |part| {
        try expectEqual(@as(usize, 1), line.of(slot, part).len);
    };
    // Its sound is the player's own, and so is a look that no `Replicated` sends.
    for ([_]Timeline.Part{ .sound, .lamp }) |part| try expectEqual(@as(usize, 0), line.of(3, part).len);
    for (line.bridge) |height| try std.testing.expectApproxEqAbs(@as(f32, 3), height, 0.02);
}
