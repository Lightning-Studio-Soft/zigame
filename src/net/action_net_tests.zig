//! **A network match sends actions, not keys** (docs/NETWORKING.md -> "Input
//! frames"): a hold, a tap, a combo and the contexts are worked out on the
//! machine whose player pressed, from that player's own keys, and every peer
//! sees the same actions whatever is bound to what on the others.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const input_ops = @import("../ops/input_ops.zig");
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

/// Each player walks by `Horizontal`, jumps on a tap of Space and hits on a
/// hold of it; E gets in, and from then on Space is the horn and nothing else.
const script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  local at = self:get("Transform").position
    \\  at.x = at.x + input.axis("Horizontal") * 3 * dt
    \\  if input.pressed("jump") then at.y = at.y + 1 end
    \\  if input.action("fire") then at.z = at.z + 0.01 end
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

    fn init(model: live_mod.Model, conditions: sim_network.Conditions) !Match {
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
        const options = live_mod.Options{ .model = model, .expected_players = 2, .digest_interval = 30 };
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
