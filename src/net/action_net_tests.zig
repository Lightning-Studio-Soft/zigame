//! **A network match sends actions, not keys** (docs/NETWORKING.md -> "Input
//! frames"): a hold, a tap, a combo and the contexts are worked out on the
//! machine whose player pressed, from that player's own keys, and every peer
//! sees the same actions whatever is bound to what on the others.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const input_ops = @import("../ops/input_ops.zig");
const pad_ops = @import("../ops/pad_ops.zig");
const haptics = @import("../runtime/haptics.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");
const components = @import("../components/mod.zig");
const live_mod = @import("live.zig");
const sim_network = @import("sim_network.zig");
const test_project = @import("test_project.zig");

const Session = ops_mod.Session;
const Live = live_mod.Live;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Each player walks by `Horizontal`, jumps on a tap of Space, which their
/// controller feels, and hits on a hold of it; E gets in, and from then on
/// Space is the horn and nothing else. A script that is told larger words
/// moves them, which no game should do.
const script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local at = self:get("Transform").position
    \\  at.x = at.x + input.axis("Horizontal") * 3 * dt
    \\  if input.pressed("jump") then at.y = at.y + 1; input.rumble("tap") end
    \\  if input.action("fire") then at.z = at.z + 0.01 end
    \\  at.z = at.z + zigame.player.option("text.size", nil, self.state.slot) - 1
    \\  if input.pressed("horn") then at.y = at.y + 100 end
    \\  if input.pressed("use") then input.enter_context("driving") end
    \\  self:set("Transform", { position = at })
    \\end
;

const input_json =
    \\{ "contexts": [{ "name": "on_foot", "on": true }, { "name": "driving", "priority": 1, "alone": true }],
    \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] },
    \\  "jump": { "keys": ["Space"], "trigger": "tap", "contexts": ["on_foot"] },
    \\  "fire": { "keys": ["Space"], "trigger": "hold", "seconds": 0.3, "contexts": ["on_foot"] },
    \\  "use":  { "keys": ["E"], "contexts": ["on_foot"] },
    \\  "horn": { "keys": ["Space"], "contexts": ["driving"] } }
;

const Match = struct {
    project: test_project.Created,
    network: *sim_network.SimNetwork,
    sessions: [2]*Session,
    /// Where `play` is, in microseconds: now, and each machine's next picture.
    now_us: f64 = 0,
    next_us: [2]f64 = @splat(0),

    fn init(model: live_mod.Model, conditions: sim_network.Conditions) !Match {
        return initWith(model, conditions, null);
    }

    fn initWith(model: live_mod.Model, conditions: sim_network.Conditions, input_delay: ?u32) !Match {
        var project = try test_project.create();
        errdefer project.deinit();
        try test_project.writeFile(project.root, "scripts/player.lua", script);
        try test_project.writeFile(project.root, "project.json", "{\"name\":\"netgame\",\"engine\":\"0.1.0\",\"default_scene\":\"scenes/main.json\",\"input\":" ++ input_json ++ "}");
        {
            // What state sync sends of a player (the other models send none of it).
            const setup = try Session.open(allocator, std.testing.io, project.root);
            defer setup.deinit();
            try setup.loadDefaultScene();
            for ([_][]const u8{ "One", "Two" }) |name| try setup.world.setComponent(setup.findEntityByName(name).?, components.Replicated, .{});
            try setup.ops().saveScene(setup.project.defaultScenePath());
        }
        const network = try sim_network.SimNetwork.create(allocator, 2, conditions, 4);
        errdefer network.destroy();
        const options = live_mod.Options{ .model = model, .expected_players = 2, .digest_interval = 30, .input_delay = input_delay };
        var sessions: [2]*Session = undefined;
        for (&sessions) |*session| {
            session.* = try Session.open(allocator, std.testing.io, project.root);
            try session.*.loadDefaultScene();
            try session.*.ops().setPlayState(.playing);
        }
        sessions[0].net_live = try Live.host(allocator, std.testing.io, sessions[0], network.transport(0), null, options);
        sessions[1].net_live = try Live.join(allocator, std.testing.io, sessions[1], network.transport(1), null, .{ .hub = 0 }, options);
        return .{ .project = project, .network = network, .sessions = sessions };
    }

    fn deinit(self: *Match) void {
        for (self.sessions) |session| session.deinit();
        self.network.destroy();
        self.project.deinit();
    }

    fn frames(self: *Match, count: u32) void {
        for (0..count) |_| {
            for (self.sessions) |session| _ = session.advance(1.0 / 60.0);
            self.network.advanceMicros(16_667);
        }
    }

    /// `seconds` of real time on two screens of their own, `rates` pictures a
    /// second, with Space down on both keyboards or up.
    fn play(self: *Match, rates: [2]f64, seconds: f64, down: bool) !void {
        const until = self.now_us + seconds * std.time.us_per_s;
        while (true) {
            const which: usize = if (self.next_us[0] <= self.next_us[1]) 0 else 1;
            if (self.next_us[which] >= until) break;
            self.moveTo(self.next_us[which]);
            try self.sessions[which].scriptInput().?.setKey("Space", down);
            _ = self.sessions[which].advance(1.0 / rates[which]);
            self.next_us[which] += std.time.us_per_s / rates[which];
        }
        self.moveTo(until);
    }

    fn moveTo(self: *Match, us: f64) void {
        self.network.advanceMicros(@as(u64, @trunc(us)) - @as(u64, @trunc(self.now_us)));
        self.now_us = us;
    }

    /// `key` on machine `which`'s own keyboard for `frames_down` frames.
    fn press(self: *Match, which: usize, key: []const u8, frames_down: u32) !void {
        try self.sessions[which].ops().injectInput(.{ .kind = .key, .name = key, .frames = frames_down });
        self.frames(frames_down + 30);
    }

    fn at(self: *Match, on: usize, name: []const u8) [4]f32 {
        const session = self.sessions[on];
        return session.world.getComponent(session.findEntityByName(name).?, Transform).?.position;
    }
};

/// Two people play for a while; what each did must be the same on both.
fn playTogether(model: live_mod.Model) !void {
    var match = try Match.init(model, .{ .latency_ms = 75, .jitter_ms = 10, .loss_percent = 5 });
    defer match.deinit();
    match.frames(90);
    for (match.sessions) |session| try expect(session.net_live.?.isRunning());
    // The host taps, holds and walks; the joiner taps twice, then gets in and honks.
    try match.press(0, "Space", 5);
    try match.press(1, "Space", 5);
    try match.press(0, "Space", 40);
    try match.press(1, "Space", 5);
    try match.press(0, "D", 60);
    try match.press(1, "A", 60);
    try match.press(1, "E", 25);
    try match.press(1, "Space", 40);
    match.frames(120);

    for (0..2) |on| {
        const one = match.at(on, "One");
        const two = match.at(on, "Two");
        // One: one tap and one hold (40 frames, past the first 18; a match
        // that waits for the other player goes on timing the finger).
        try std.testing.expectApproxEqAbs(@as(f32, 1), one[1], 2e-3);
        try expect(one[2] > 0.205 and one[2] < 0.305);
        try std.testing.expectApproxEqAbs(@as(f32, -2 + 3), one[0], 0.06);
        // Two: two taps on foot and one honk in the car, no jump and no hold.
        try std.testing.expectApproxEqAbs(@as(f32, 102), two[1], 2e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 0), two[2], 2e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 2 - 3), two[0], 0.06);
    }
    for ([_][]const u8{ "One", "Two" }) |name| {
        for (match.at(0, name), match.at(1, name)) |host, joiner| try std.testing.expectApproxEqAbs(host, joiner, 2e-3);
    }
    const last = try match.sessions[1].net_live.?.status(allocator);
    defer Session.freeNetStatus(allocator, last);
    try expect(last.desync_tick == null);
}

test "lockstep: taps, holds and contexts of two players at 150 ms and 5% loss are the same actions on both" {
    try playTogether(.lockstep);
}

test "rollback: taps, holds and contexts of two players at 150 ms and 5% loss are the same actions on both" {
    try playTogether(.rollback);
}

test "state sync: the host decides who drives, and the joiner's own taps, holds and contexts arrive as actions" {
    try playTogether(.state_sync);
}

test "state sync: controls the host alone turns on are on at that player's machine, when their Replicated names InputContext" {
    var match = try Match.init(.state_sync, .{ .latency_ms = 40 });
    defer match.deinit();
    for (match.sessions) |session| {
        var replicated: components.Replicated = .{};
        replicated.setFields("Transform, InputContext");
        try session.world.setComponent(session.findEntityByName("Two").?, components.Replicated, replicated);
    }
    match.frames(90);
    try expect(try components.input_context_mod.set(&match.sessions[0].world, 2, "driving", true, null));
    match.frames(30);
    // Space is their horn from now on, on their own keyboard, and no jump.
    try match.press(1, "Space", 5);
    for (0..2) |on| try std.testing.expectApproxEqAbs(@as(f32, 100), match.at(on, "Two")[1], 2e-3);
}

/// Six quick taps, a press too long for a tap (0.2 s) and too short for a hold
/// (0.3 s), then a hold: by the clock, on screens of `rates` pictures a second.
fn tapByTheClock(model: live_mod.Model, rates: [2]f64) !void {
    errdefer std.debug.print("{s} at {d} and {d} pictures a second\n", .{ @tagName(model), rates[0], rates[1] });
    var match = try Match.init(model, .{ .latency_ms = 20 });
    defer match.deinit();
    match.frames(90);
    for (match.sessions) |session| try expect(session.net_live.?.isRunning());
    for (0..6) |_| {
        try match.play(rates, 0.08, true);
        try match.play(rates, 0.2, false);
    }
    try match.play(rates, 0.25, true);
    try match.play(rates, 0.5, false);
    for (0..2) |on| {
        for ([_][]const u8{ "One", "Two" }) |name| {
            const at = match.at(on, name);
            errdefer std.debug.print("{s} on machine {d}: {d:.0} jumps, held for {d:.0} ticks\n", .{ name, on + 1, at[1], at[2] * 100 });
            try std.testing.expectApproxEqAbs(@as(f32, 6), at[1], 2e-3);
            try std.testing.expectApproxEqAbs(@as(f32, 0), at[2], 2e-3);
        }
    }
    // Half a second: 0.3 s until it counts, and the 12 ticks after them, a
    // picture of the slowest screen more or less.
    try match.play(rates, 0.5, true);
    try match.play(rates, 0.5, false);
    for (0..2) |on| {
        for ([_][]const u8{ "One", "Two" }) |name| {
            const at = match.at(on, name);
            errdefer std.debug.print("{s} on machine {d}: {d:.0} jumps, held for {d:.0} ticks\n", .{ name, on + 1, at[1], at[2] * 100 });
            try std.testing.expectApproxEqAbs(@as(f32, 6), at[1], 2e-3);
            try std.testing.expectApproxEqAbs(@as(f32, 0.12), at[2], 0.035);
        }
    }
    const last = try match.sessions[1].net_live.?.status(allocator);
    defer Session.freeNetStatus(allocator, last);
    try expect(last.desync_tick == null);
}

const screens = [_][2]f64{ .{ 20, 60 }, .{ 144, 20 }, .{ 240, 144 }, .{ 60, 240 } };

test "lockstep: a tap and a hold last as long at 20, 60, 144 and 240 pictures a second" {
    for (screens) |rates| try tapByTheClock(.lockstep, rates);
}

test "rollback: a tap and a hold last as long at 20, 60, 144 and 240 pictures a second" {
    for (screens) |rates| try tapByTheClock(.rollback, rates);
}

test "state sync: a tap and a hold last as long at 20, 60, 144 and 240 pictures a second" {
    for (screens) |rates| try tapByTheClock(.state_sync, rates);
}

test "a tap let go in a frame the match waits in still counts, in lockstep and in rollback" {
    for ([_]live_mod.Model{ .lockstep, .rollback }) |model| {
        errdefer std.debug.print("{s}\n", .{@tagName(model)});
        // The others' frames take ten ticks to come and the delay is one: they
        // wait again and again, in rollback once it has guessed eight ticks.
        var match = try Match.initWith(model, .{ .latency_ms = 165 }, 1);
        defer match.deinit();
        match.frames(120);
        for (match.sessions) |session| try expect(session.net_live.?.isRunning());
        for (0..30) |tap| {
            const length = 0.05 + @as(f64, @floatFromInt(tap % 4)) / 60.0;
            try match.play(.{ 60, 60 }, length, true);
            try match.play(.{ 60, 60 }, 0.3 + @as(f64, @floatFromInt(tap % 7)) / 60.0, false);
        }
        try match.play(.{ 60, 60 }, 1, false);
        for (0..2) |on| {
            for ([_][]const u8{ "One", "Two" }) |name| {
                errdefer std.debug.print("{s} on machine {d}: {d:.0} jumps of 30\n", .{ name, on + 1, match.at(on, name)[1] });
                try std.testing.expectApproxEqAbs(@as(f32, 30), match.at(on, name)[1], 2e-3);
            }
        }
    }
}

test "a component reads the stick of the player on the other machine" {
    var match = try Match.init(.lockstep, .{ .latency_ms = 20 });
    defer match.deinit();
    match.frames(90);
    // Player 1 is machine 0's; a PlayerController of theirs runs on machine 1
    // too and asks this there.
    try match.sessions[0].ops().injectInput(.{ .kind = .key, .name = "D", .frames = 60 });
    match.frames(40);
    for (match.sessions) |session| {
        try expectEqual(@as(f32, 1), input_ops.actionValueSlot(session, 1, "Horizontal"));
        try expect(input_ops.actionIsDownSlot(session, 1, "Horizontal"));
        try expectEqual(@as(f32, 0), input_ops.actionValueSlot(session, 2, "Horizontal"));
    }
}

test "rollback: a rumble comes once and its beats keep their distance, however many ticks are run again" {
    var match = try Match.init(.rollback, .{ .latency_ms = 80 });
    defer match.deinit();
    match.frames(90);
    const session = match.sessions[0];
    var pads: haptics.RecordingDevice = .{ .names = &.{"Test Pad A"} };
    session.setHaptics(pads.device());
    defer session.setHaptics(null);
    // The other one's direction changes all the time, so nobody guesses it.
    const other = struct {
        fn frame(playing: *Match, number: usize) !void {
            try playing.sessions[1].scriptInput().?.setKey("D", number % 6 < 3);
            playing.frames(1);
        }
    };

    const beat: rumble_patterns.Beat = .{ .low = 1, .seconds = 0.5 };
    _ = pad_ops.send(session, pads.device(), .{ .pad = 1 }, &.{ beat, beat, beat });
    var began: [3]u64 = @splat(0);
    began[0] = session.frame;
    var count: usize = 1;
    for (0..90) |number| {
        try other.frame(&match, number);
        while (count < @min(pads.call_count, began.len)) : (count += 1) began[count] = session.frame;
    }
    errdefer std.debug.print("{d} beats, at ticks {any}\n", .{ pads.call_count, began });
    try expectEqual(@as(usize, 3), pads.call_count);
    for (began[1..], began[0..2]) |later, earlier| try expect(later - earlier >= 29 and later - earlier <= 31);

    // Four taps of the player here: one short beat each.
    pads.clear();
    for (0..120) |number| {
        try session.scriptInput().?.setKey("Space", number % 30 < 4);
        try other.frame(&match, number);
    }
    try expectEqual(@as(usize, 4), pads.call_count);
    const told = try session.net_live.?.status(allocator);
    defer Session.freeNetStatus(allocator, told);
    try expect(told.resimulated > 100);
}

test "a script is told nobody's own options where every machine works out the match, and its player's where one does" {
    for ([_]live_mod.Model{ .lockstep, .rollback, .state_sync }) |model| {
        errdefer std.debug.print("{s}\n", .{@tagName(model)});
        var match = try Match.init(model, .{ .latency_ms = 40 });
        defer match.deinit();
        for (match.sessions, [_][]const u8{ "1.5", "2" }) |session, size| {
            const settings = try session.ops().playerSettings(allocator, .{ .option = "text.size", .value = size });
            settings.deinit();
        }
        match.frames(150);
        const last = try match.sessions[1].net_live.?.status(allocator);
        defer Session.freeNetStatus(allocator, last);
        try expect(match.sessions[1].net_live.?.isRunning() and last.desync_tick == null);
        if (model == .state_sync) {
            // The host's script knows what the person at that machine chose,
            // and nothing of anybody else.
            try expect(match.at(0, "One")[2] > 1);
            try expectEqual(@as(f32, 0), match.at(0, "Two")[2]);
        } else for (0..2) |on| for ([_][]const u8{ "One", "Two" }) |name| {
            try expectEqual(@as(f32, 0), match.at(on, name)[2]);
        };
    }
}
