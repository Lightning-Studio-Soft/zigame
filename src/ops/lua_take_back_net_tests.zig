//! **A chunk that fails in the middle of a match** (docs/SCRIPTING.md → "The
//! agent's Lua"; `lua_take_back.zig`): whatever it called, on whichever of the
//! two machines, both play on in step, in lockstep and with rollback. A match
//! forgives nothing: one number of `math.random` drawn on one machine alone
//! puts the two out of step for good.
const std = @import("std");
const live_mod = @import("../net/live.zig");
const lockstep = @import("../net/lockstep.zig");
const ops_mod = @import("ops.zig");
const sim_network = @import("../net/sim_network.zig");
const stage = @import("lua_take_back_stage.zig");
const procgen_ops = @import("procgen_ops.zig");
const Edit = @import("../procgen/edits.zig").Edit;

const Live = live_mod.Live;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// Two machines of one match over a simulated network: the host, then the one
/// that joined.
const Match = struct {
    game: stage.Game,
    network: *sim_network.SimNetwork,
    sessions: [2]*Session,
    ends: [2]*Live,

    fn init(kind: stage.Kind, model: live_mod.Model) !Match {
        var game = try stage.Game.init(kind);
        errdefer game.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 30, .jitter_ms = 5 }, 4);
        errdefer network.destroy();
        const host_session = try game.play(0);
        errdefer host_session.deinit();
        const client_session = try game.play(0);
        errdefer client_session.deinit();
        const options: live_mod.Options = .{ .model = model, .expected_players = 2, .digest_interval = 10 };
        const host = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
        errdefer host.destroy(host_session);
        const client = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);
        host_session.net_live = host;
        client_session.net_live = client;
        return .{ .game = game, .network = network, .sessions = .{ host_session, client_session }, .ends = .{ host, client } };
    }

    fn deinit(self: *Match) void {
        for (self.sessions) |session| session.deinit();
        self.network.destroy();
        self.game.deinit();
    }

    /// Frames of the display on both machines, each player pressing now one
    /// way, now the other: with rollback most turns are guessed wrong first.
    fn frames(self: *Match, random: std.Random, count: u32) !void {
        for (0..count) |_| {
            for (self.sessions) |session| {
                if (random.uintLessThan(u8, 6) == 0) {
                    const right = random.boolean();
                    try session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = if (right) .hold else .release });
                    try session.ops().injectInput(.{ .kind = .action, .name = "left", .phase = if (right) .release else .hold });
                }
                _ = session.advance(1.0 / 60.0);
            }
            self.network.advanceMicros(16_667);
        }
    }

    fn isRunning(self: *const Match) bool {
        return self.ends[0].isRunning() and self.ends[1].isRunning();
    }

    fn desync(self: *const Match) ?lockstep.Desync {
        for (self.ends) |end| if (end.driver) |*driver| if (driver.desync()) |found| return found;
        return null;
    }
};

/// One chunk that failed, and the frame it failed at.
const Round = struct { frame: u64, on_host: bool, source: []const u8 };

/// A hundred and sixty chunks of calls mixed at random, each failing on one of
/// the two machines.
fn agree(kind: stage.Kind, model: live_mod.Model, seed: u64) !void {
    var match = try Match.init(kind, model);
    defer match.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    try match.frames(random, 90);
    try expect(match.isRunning());
    try std.testing.expectEqual(null, match.desync());

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var rounds: std.ArrayList(Round) = .empty;
    for (0..160) |_| {
        const on_host = random.boolean();
        const session = match.sessions[if (on_host) 0 else 1];
        const mixed = try stage.mix(random, stage.stop);
        defer allocator.free(mixed);
        try stage.fails(session, mixed, "stop");
        try rounds.append(arena.allocator(), .{ .frame = session.frame, .on_host = on_host, .source = try arena.allocator().dupe(u8, mixed) });
        try match.frames(random, random.intRangeAtMost(u32, 1, 4));
        if (match.desync() != null) break;
    }
    try match.frames(random, 60);
    if (match.desync()) |found| {
        // The digests are compared every tenth frame, and it takes a few more
        // for them to come: it was one of the last.
        std.debug.print("{t}: out of step at tick {d}, after\n", .{ model, found.tick });
        for (rounds.items[rounds.items.len -| 12..]) |round| {
            std.debug.print("frame {d}, on the {s}\n{s}\n", .{ round.frame, if (round.on_host) "host" else "one that joined", round.source });
        }
        return error.TestUnexpectedResult;
    }
    try expect(match.isRunning());
    if (model == .rollback) for (match.ends) |end| try expect(end.driver.?.stats().rollbacks > 0);
}

test "chunks that fail on either machine of a lockstep match, bodies and all, leave the two in step" {
    try agree(.three_d, .lockstep, 5);
}

test "chunks that fail on either machine of a match with rollback leave the two in step" {
    try agree(.no_bodies, .rollback, 6);
}

test "chunks that fail in a match with rollback leave its bodies in step too" {
    // Their memory is one block that goes back whole: what a chunk that fails breaks stands in it too.
    try agree(.soft_hill, .rollback, 8);
}

test "a dig the host of a match orders stays on both machines when its chunk fails, and the answer names it" {
    var match = try Match.init(.no_bodies, .state_sync);
    defer match.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    try match.frames(prng.random(), 90);
    try expect(match.isRunning());
    for (match.sessions, 1..) |session, digs| {
        try expect(session.net_live.?.edits.items.len != 0);
        const source = "local at = zigame.planet.ground(24, 0, 0) zigame.planet.dig(24, at.y - 0.5, 0, 2) error('stop')";
        var ran = try session.agentOps().runLua(allocator, .{ .source = source });
        defer ran.deinit();
        try expect(std.mem.indexOf(u8, ran.err, "stop") != null);
        try std.testing.expectEqual(@as(usize, 1), ran.not_taken_back.len);
        try std.testing.expectEqualStrings("zigame.planet.dig", ran.not_taken_back[0]);
        try match.frames(prng.random(), 60);
        for (match.sessions) |each| {
            const hill = each.procgen.registry.get(each.findEntityByName("Hill").?).?;
            try std.testing.expectEqual(digs, hill.world.edits.count());
        }
    }
}

test "a chunk that made the ground anew, dug in it and failed leaves both machines of a match the ground they had, and its holes" {
    var match = try Match.init(.no_bodies, .state_sync);
    defer match.deinit();
    var prng = std.Random.DefaultPrng.init(9);
    try match.frames(prng.random(), 90);
    try expect(match.isRunning());
    var digs: usize = 0;
    for (match.sessions) |session| {
        const seed = hillOf(session).world.currentSpec().seed;
        // The first hole is in the ground of the match, the second in ground that nobody else has.
        var ran = try session.agentOps().runLua(allocator, .{ .source =
            \\zigame.planet.dig(24, 0, 0, 2)
            \\zigame.world.find("Hill"):set("TerrainVolume", { seed = 99 })
            \\zigame.planet.dig(30, 0, 0, 2)
            \\error("stop")
        });
        defer ran.deinit();
        try expect(std.mem.indexOf(u8, ran.err, "stop") != null);
        digs += 1;
        // The host's is there at once, and a hole asked for later is in the same ground.
        for ([_]bool{ false, true }) |digs_again| {
            if (digs_again) {
                try expect(procgen_ops.scriptEdit(session, .dig, .{ 18, 0, 0 }, 2) != null);
                digs += 1;
            }
            try match.frames(prng.random(), 60);
            for (match.sessions) |each| {
                try std.testing.expectEqual(seed, hillOf(each).world.currentSpec().seed);
                try std.testing.expectEqual(digs, hillOf(each).world.edits.count());
            }
            try std.testing.expectEqualSlices(Edit, hillOf(match.sessions[0]).world.edits.slice(), hillOf(match.sessions[1]).world.edits.slice());
        }
    }
    try expect(match.isRunning());
}

fn hillOf(session: *Session) *@import("../procgen/registry.zig").Instance {
    return session.procgen.registry.get(session.findEntityByName("Hill").?).?;
}
