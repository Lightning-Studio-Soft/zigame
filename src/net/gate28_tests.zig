//! **Phase 28's gate** (docs/NETWORKING.md → "Relevance", "Lag
//! compensation"): state sync at sixteen players.
//!
//! - Sixteen players — four clients and twelve bots — on a 36 m square at
//!   150 ms each way, 20 ms jitter and 5 % loss: no desync, the host's replay
//!   equal at every tick, corrections under gate 26's 10 cm, and each client's
//!   bytes a second under a pinned number with relevance on — and well under
//!   the same match with it off. A minute by default, half an hour with
//!   `ZIGAME_NET_LONG=1`.
//! - Relevance: an entity far from a client's player is never sent to it; one
//!   that comes near arrives whole, and leaves again.
//! - Lag compensation: a 150 ms client fires the moment it sees a moving
//!   target cross its sights; the host — which has the target 2 m on by then —
//!   counts the hit as that client saw it, and does not past the rewind cap.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const state_sync = @import("state_sync.zig");
const test_project = @import("state_sync_test_project.zig");
const input_frame_mod = @import("input_frame.zig");
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;
const Session = ops_mod.Session;
const InputFrame = input_frame_mod.InputFrame;
const Driver = @import("driver.zig").Driver;

fn printReport(report: *const sim_harness.Report) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("{s}", .{out.written()});
}

/// The entity called `name` in `session`'s world.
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
        if (std.mem.eql(u8, found, name)) count += 1;
    }
    return count;
}

// ─── Sixteen players ─────────────────────────────────────────────────────────

/// Sixteen, once a match takes that many (`session.max_peers`; eight before).
const gate_players: u8 = @min(16, @import("session.zig").max_peers);
/// The host and four clients; the host's own slot is a bot like the other
/// eleven past the clients'.
const gate_peers = 5;
/// The square: 4 × 4 players 12 m apart, each with a crate; each client's
/// player has its neighbours within 15 m.
const gate_grid: f32 = 12;
const gate_relevance: f32 = 15;
const short_ticks: u64 = 3600;
const long_ticks: u64 = 108_000;
/// A client's bytes a second with relevance on, at most. Measured 2026-12-06 on
/// the short run: 2494 at sixteen players (6158 without relevance), 2974 at
/// eight, where slot 5 stands in the middle of a 3 × 3 square and has all of it.
const pinned_client_bytes_per_second: f64 = 3600;

fn gateTicks() u64 {
    const long = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return short_ticks;
    defer allocator.free(long);
    return if (std.mem.eql(u8, long, "1")) long_ticks else short_ticks;
}

fn sixteen(relevance: f32, ticks: u64) !sim_harness.Report {
    var project = try test_project.createWith(.{ .players = gate_players, .grid = gate_grid, .crates = gate_players, .relevance = relevance, .homing = true });
    defer project.deinit();
    return sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = gate_peers,
        .players = gate_players,
        .host_idle = true,
        .ticks = ticks,
        .conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 },
        .input_rate = 0.1,
        .seed = 28,
        .verify_replay = true,
    });
}

fn clientBytesMax(report: *const sim_harness.Report) f64 {
    var most: f64 = 0;
    for (report.peers[1..]) |client| most = @max(most, client.bytes_received_per_second);
    return most;
}

fn clientBytesMean(report: *const sim_harness.Report) f64 {
    var sum: f64 = 0;
    for (report.peers[1..]) |client| sum += client.bytes_received_per_second;
    return sum / @as(f64, @floatFromInt(report.peers.len - 1));
}

test "gate 28: sixteen players at 150 ms, 5 % loss: in sync, corrections under 10 cm, a client's bytes pinned and cut by relevance" {
    const ticks = gateTicks();
    var near = try sixteen(gate_relevance, ticks);
    defer near.deinit(allocator);
    try printReport(&near);
    try expect(near.refusal == null);
    try expect(near.in_sync);
    try expectEqual(ticks, near.replay_ticks_compared);
    for (near.peers[1..]) |client| {
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        try expect(client.correction_max_cm <= 10);
        // It has its neighbours, not the whole square (33 replicated).
        try expect(client.relevant > 0 and client.relevant < 20);
    }
    const with = clientBytesMax(&near);
    const with_mean = clientBytesMean(&near);
    std.debug.print("gate 28: {d} players; a client receives at most {d:.0} bytes/s with relevance, {d:.0} on average ({d} relevant on average at the host, at most {d})\n", .{ gate_players, with, with_mean, near.peers[0].relevant, near.peers[0].relevant_max });
    try expect(with <= pinned_client_bytes_per_second);

    // The same match with every entity always relevant.
    if (ticks != short_ticks) return;
    var all = try sixteen(0, ticks);
    defer all.deinit(allocator);
    try expect(all.in_sync);
    const without = clientBytesMax(&all);
    const without_mean = clientBytesMean(&all);
    std.debug.print("gate 28: without relevance a client receives at most {d:.0} bytes/s, {d:.0} on average ({d:.0} % more)\n", .{ without, without_mean, (without_mean / with_mean - 1) * 100 });
    // On average a client gets at most three quarters of what it got with
    // everything relevant.
    try expect(with_mean < without_mean * 0.75);
}

// ─── Relevance ──────────────────────────────────────────────────────────────

/// The rover runs from 30 m away to the client's player and back, 10 m/s,
/// three seconds each way.
const rover_script =
    \\function on_start(self)
    \\  self.state.t = 0
    \\end
    \\function on_update(self, dt)
    \\  self.state.t = self.state.t + dt
    \\  local vx = (self.state.t % 6) < 3 and -10 or 10
    \\  local v = zigame.physics.get_velocity(self.id)
    \\  if v then zigame.physics.set_velocity(self.id, { x = vx, y = v.y, z = 0 }) end
    \\end
;

const rover_body = "\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":1,\"lock_rotation\":true},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]}";

const relevance_extras = [_]test_project.Extra{
    .{ .name = "Far", .json = "{\"Transform\":{\"position\":[200,0.3,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"Replicated\":{\"relevance\":10}}" },
    .{ .name = "Rover", .json = "{\"Transform\":{\"position\":[30,0.3,-6]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"}," ++ rover_body ++ ",\"Script\":{\"path\":\"scripts/rover.lua\"},\"Replicated\":{\"relevance\":10}}" },
    // A replicated part goes with its rover, whatever its own radius says.
    .{ .name = "Flag", .json = "{\"Transform\":{\"position\":[0,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"},\"Replicated\":{}}", .parent = "Rover" },
};

const Seen = struct {
    far: ?u32 = null,
    /// Frames the client had `Far` after its first second, and the host had
    /// it in the client's `known` (sent).
    far_on_client: u32 = 0,
    far_sent: u32 = 0,
    /// Frames the client had the rover, and those it had it without its flag
    /// or its look (not whole).
    rover_frames: u32 = 0,
    rover_broken: u32 = 0,
    /// The rover came and went on the client.
    rover_arrivals: u32 = 0,
    had_rover: bool = false,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Seen = @ptrCast(@alignCast(ctx));
        if (slot == 1) {
            const far = self.far orelse byName(session, "Far") orelse return;
            self.far = far;
            const host = driver.syncHost() orelse return;
            const link = host.linkFor(2) orelse return;
            if (tick > 60 and link.known.contains(far)) self.far_sent += 1;
            return;
        }
        if (slot != 2) return;
        if (tick > 60 and byName(session, "Far") != null) self.far_on_client += 1;
        const rover = byName(session, "Rover");
        if (rover) |found| {
            self.rover_frames += 1;
            const flag = byName(session, "Flag");
            const whole = flag != null and session.world.getParent(flag.?) == found and
                session.world.getComponent(found, components.MeshRenderer) != null and
                session.world.getComponent(found, components.Collider) != null;
            if (!whole) self.rover_broken += 1;
            if (!self.had_rover) self.rover_arrivals += 1;
        }
        self.had_rover = rover != null;
    }
};

test "relevance: a far entity is never sent to a client, and one that comes near arrives whole and leaves again" {
    var project = try test_project.createWith(.{
        .relevance = 0,
        .extra = &relevance_extras,
        .files = &.{.{ "scripts/rover.lua", rover_script }},
    });
    defer project.deinit();
    var seen: Seen = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .players = 3,
        .host_idle = true,
        .ticks = 1200,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 3 },
        .input_rate = 0,
        .seed = 7,
        .verify_replay = true,
        .watch = .{ .ctx = &seen, .call = Seen.watch },
    });
    defer report.deinit(allocator);
    try printReport(&report);
    std.debug.print("relevance: Far on the client {d} frames (sent {d}); the rover {d} frames, {d} not whole, {d} arrivals\n", .{ seen.far_on_client, seen.far_sent, seen.rover_frames, seen.rover_broken, seen.rover_arrivals });
    try expect(report.in_sync);
    const client = report.peers[1];
    try expectEqual(@as(u64, 0), client.entries_mismatched);
    // Far: loaded with the scene, gone at the first snapshot, never sent.
    try expectEqual(@as(u32, 0), seen.far_on_client);
    try expectEqual(@as(u32, 0), seen.far_sent);
    // The rover: three trips in, each time whole.
    try expect(seen.rover_arrivals >= 3);
    try expect(seen.rover_frames > 200);
    try expectEqual(@as(u32, 0), seen.rover_broken);
    // The host sent the leaves and the spawns back, and the client had them.
    try expect(report.peers[0].relevance_enters >= 4 and report.peers[0].relevance_leaves >= 4);
    try expectEqual(report.peers[0].relevance_leaves, client.relevance_leaves);
    try expectEqual(report.peers[0].relevance_enters, client.relevance_enters);
}

// ─── Lag compensation ───────────────────────────────────────────────────────

/// The target crosses the range on x, 4 m/s, from -4 to 4 and back.
const target_script =
    \\function on_start(self)
    \\  self.state.t = 0
    \\end
    \\function on_update(self, dt)
    \\  self.state.t = self.state.t + dt
    \\  local vx = (self.state.t % 4) < 2 and 4 or -4
    \\  local v = zigame.physics.get_velocity(self.id)
    \\  if v then zigame.physics.set_velocity(self.id, { x = vx, y = v.y, z = 0 }) end
    \\end
;

/// The shooter fires straight down the range (-z) when its slot presses
/// fire, as its person saw it; the host keeps a `Hit` for each hit.
const shooter_script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\end
    \\function on_update(self, dt)
    \\  local input = zigame.input.player(self.state.slot)
    \\  if input.pressed("fire") then
    \\    local at = self:get("Transform").position
    \\    zigame.world.spawn("Shot")
    \\    local hit = zigame.physics.raycast({ x = at.x, y = at.y, z = at.z - 0.5 }, { x = 0, y = 0, z = -1 }, 50, { as_seen_by = self.state.slot, ignore = self.id })
    \\    local target = zigame.world.find("Target")
    \\    if hit and target and hit.entity.id == target.id then zigame.world.spawn("Hit") end
    \\  end
    \\end
;

const player_body = "\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":2,\"friction\":0.4,\"restitution\":0.1,\"lock_rotation\":true},\"Collider\":{\"shape\":\"box\",\"size\":[0.4,0.4,0.4],\"layer\":\"players\"}";

const range_extras = [_]test_project.Extra{
    .{ .name = "Shooter", .json = "{\"Transform\":{\"position\":[0,0.4,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"}," ++ player_body ++ ",\"PlayerSlot\":{\"slot\":2},\"Script\":{\"path\":\"scripts/shooter.lua\"},\"Replicated\":{}}" },
    .{ .name = "Target", .json = "{\"Transform\":{\"position\":[-4,0.4,-8]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"}," ++ player_body ++ ",\"PlayerSlot\":{\"slot\":3},\"Script\":{\"path\":\"scripts/target.lua\"},\"Replicated\":{}}" },
};

/// The client's trigger finger: fire the frame the target it draws crosses
/// x = 0 (after two seconds of settling).
const Trigger = struct {
    last_x: ?f32 = null,
    shots: u32 = 0,
    /// The host's `Hit`s and `Shot`s, last seen.
    hits: u32 = 0,
    host_shots: u32 = 0,
    /// The client's: its own copy of the shooter fired too, and never hit.
    client_hits: u32 = 0,
    client_shots: u32 = 0,

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Trigger = @ptrCast(@alignCast(ctx));
        if (slot != 2) return null;
        const target = byName(session, "Target") orelse return .{};
        const x = session.world.getComponent(target, components.Transform).?.position[0];
        defer self.last_x = x;
        const last = self.last_x orelse return .{};
        if (tick < 120 or (last < 0) == (x < 0)) return .{};
        const bit = InputFrame.buttonIndex(&session.input_map, "fire") orelse return .{};
        self.shots += 1;
        return .{ .buttons = @as(u64, 1) << bit };
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Trigger = @ptrCast(@alignCast(ctx));
        if (slot == 2) {
            self.client_hits = countNamed(session, "Hit");
            self.client_shots = countNamed(session, "Shot");
            return;
        }
        if (slot != 1) return;
        self.hits = countNamed(session, "Hit");
        self.host_shots = countNamed(session, "Shot");
    }
};

fn range(rewind_max_ms: f32) !Trigger {
    var project = try test_project.createWith(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = &range_extras,
        .files = &.{ .{ "scripts/shooter.lua", shooter_script }, .{ "scripts/target.lua", target_script } },
    });
    defer project.deinit();
    var trigger: Trigger = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 2,
        .players = 3,
        .host_idle = true,
        .ticks = 1500,
        .conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 2 },
        .input_rate = 0,
        .seed = 280,
        .verify_replay = true,
        .sync = .{ .rewind_max_ms = rewind_max_ms },
        .drive = .{ .ctx = &trigger, .call = Trigger.drive },
        .watch = .{ .ctx = &trigger, .call = Trigger.watch },
    });
    defer report.deinit(allocator);
    try printReport(&report);
    std.debug.print("lag compensation, cap {d} ms: {d} shots fired, the host saw {d}, {d} hit ({d} rewinds)\n", .{ rewind_max_ms, trigger.shots, trigger.host_shots, trigger.hits, report.peers[0].rewinds });
    try expect(report.in_sync);
    try expectEqual(report.ticks, report.replay_ticks_compared);
    try expect(trigger.shots >= 8);
    try expectEqual(trigger.shots, trigger.host_shots);
    // The client's prediction of its shooter fired as well; `as_seen_by`
    // answered it nothing: the hit is the host's alone.
    try expect(trigger.client_shots >= trigger.shots);
    try expectEqual(@as(u32, 0), trigger.client_hits);
    return trigger;
}

test "lag compensation: a 150 ms client's shot at a crossing target hits as it saw it" {
    const trigger = try range(500);
    try expectEqual(trigger.shots, trigger.hits);
}

test "lag compensation: past the rewind cap the same shots miss" {
    // 100 ms back is 0.4 m of a 1.9 m lead: every shot behind the target.
    const capped = try range(100);
    try expectEqual(@as(u32, 0), capped.hits);
    // And no rewind at all is the host's present: a miss.
    const none = try range(0);
    try expectEqual(@as(u32, 0), none.hits);
}
