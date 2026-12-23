//! **Players made of parts** (docs/NETWORKING.md → "Who is told"): a script on a
//! root that stays where it began, and under it the body that goes about, as a
//! ragdoll's does. Two of them walk 60 m side by side into a hall, on a server
//! and when one of them hosts: who is told of what goes by where the bodies are.
const std = @import("std");
const components = @import("../components/mod.zig");
const live_mod = @import("live.zig");
const ops_mod = @import("../ops/ops.zig");
const relevance = @import("relevance.zig");
const sim_network = @import("sim_network.zig");
const test_match = @import("test_match.zig");
const test_project = @import("state_sync_test_project.zig");

const Extra = test_project.Extra;
const Live = live_mod.Live;
const Session = ops_mod.Session;
const has = test_match.has;
const placeOf = test_match.placeOf;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// Its player's key moves the body, 30 m/s, and never the root the script is on.
const doll_script = [2][]const u8{
    "scripts/doll.lua",
    \\function on_start(self) self.slot = self:get("PlayerSlot").slot end
    \\function on_update(self, dt)
    \\  if not zigame.input.player(self.slot).action("right") then return end
    \\  local body = self:find_child("Body " .. self.slot)
    \\  if not body then return end
    \\  local x, y, z = body:position()
    \\  body:set_position(x + 30 * dt, y, z)
    \\end
};

fn dollOf(comptime slot: []const u8, comptime z: []const u8) [2]Extra {
    const cube = "\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"}";
    return .{
        .{ .name = "Doll " ++ slot, .json = "{\"Transform\":{\"position\":[0,0," ++ z ++ "]},\"PlayerSlot\":{\"slot\":" ++ slot ++ "},\"Script\":{\"path\":\"scripts/doll.lua\"}}" },
        .{ .name = "Body " ++ slot, .parent = "Doll " ++ slot, .json = "{\"Transform\":{\"position\":[0,1,0]}," ++ cube ++ ",\"Replicated\":{\"relevance\":20}}" },
    };
}

/// The two of them, a post and a crate where they begin, and a hall where they
/// go, with a coin in it.
const things = dollOf("1", "0") ++ dollOf("2", "2") ++ [_]Extra{
    .{ .name = "Post", .json = "{\"Transform\":{\"position\":[0,1,4]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Replicated\":{\"relevance\":20}}" },
    .{ .name = "Crate", .json = "{\"Transform\":{\"position\":[0,0.3,-1]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"mass\":1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]},\"Replicated\":{}}" },
    .{ .name = "Hall", .json = "{\"Transform\":{\"position\":[60,1,1]},\"Room\":{\"size\":[8,4,8]}}" },
    .{ .name = "Coin", .json = "{\"Transform\":{\"position\":[60,1,4]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Replicated\":{\"relevance\":20}}" },
};

/// A match of the two: a server and both its clients, or the first player's
/// machine and the second's.
const Walk = struct {
    made: test_project.Created,
    network: *sim_network.SimNetwork,
    machines: [3]*Session = undefined,
    count: usize = 0,

    fn begin(is_served: bool) !Walk {
        var self = Walk{
            .made = try test_project.createWith(.{ .players = 0, .crates = 0, .dropper = false, .extra = &things, .files = &.{doll_script} }),
            .network = undefined,
        };
        errdefer self.made.deinit();
        self.network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 40, .jitter_ms = 0, .loss_percent = 0 }, 3);
        errdefer self.network.destroy();
        errdefer for (self.machines[0..self.count]) |machine| machine.deinit();
        const host = try self.open();
        host.net_live = try Live.host(allocator, std.testing.io, host, self.network.transport(0), null, .{ .model = .state_sync, .server = is_served, .expected_players = if (is_served) 2 else 1, .max_players = 2 });
        self.play(30);
        for (0..if (is_served) 2 else 1) |_| {
            const client = try self.open();
            client.net_live = try Live.join(allocator, std.testing.io, client, self.network.transport(@intCast(self.count - 1)), null, .{ .hub = 0 }, .{ .model = .state_sync });
            self.play(90);
        }
        return self;
    }

    fn open(self: *Walk) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        self.machines[self.count] = session;
        self.count += 1;
        return session;
    }

    fn deinit(self: *Walk) void {
        while (self.count > 0) {
            self.count -= 1;
            self.machines[self.count].deinit();
        }
        self.network.destroy();
        self.made.deinit();
    }

    fn play(self: *Walk, frames: usize) void {
        for (0..frames) |_| {
            for (self.machines[0..self.count]) |machine| {
                _ = machine.advance(1.0 / 60.0);
                if (machine.play_state != .playing) machine.resumeGameAfterLoad();
            }
            self.network.advanceMicros(16_667);
        }
    }

    fn holdRight(self: *Walk, held: bool) !void {
        for (self.machines[0..self.count]) |machine| {
            if (machine.net_live.?.net.local_slot == 0) continue;
            try machine.ops().injectInput(.{ .kind = .action, .name = "right", .phase = if (held) .hold else .release });
        }
    }

    /// How many of the named things a client has and should not, or the other
    /// way round. Says which, and what the host says of it.
    fn wrong(self: *Walk, names: []const []const u8, there: []const bool) usize {
        const host = self.machines[0];
        const sync_host = &host.net_live.?.driver.?.which.state_sync.host;
        var count: usize = 0;
        for (self.machines[1..self.count]) |client| {
            const link = sync_host.linkFor(client.net_live.?.net.local_slot).?;
            for (names, there) |name, wanted| {
                if (has(client, name) == wanted) continue;
                const why = if (sync_host.keptFrom(host, link, host.findEntityByName(name).?)) |kept| kept.words() else "told";
                std.debug.print("  {s} is there {} for slot {d}: {s}; it is at x = {d:.1}, and the player at {d:.1}\n", .{ name, !wanted, link.slot, why, placeOf(host, name).?[0], link.viewer.place.?[0] });
                count += 1;
            }
        }
        return count;
    }
};

fn walkTogether(is_served: bool) !void {
    var match = try Walk.begin(is_served);
    defer match.deinit();
    const names = [_][]const u8{ "Doll 1", "Body 1", "Doll 2", "Body 2", "Post", "Coin" };
    try expectEqual(@as(usize, 0), match.wrong(&names, &.{ true, true, true, true, true, false }));
    try match.holdRight(true);
    match.play(120);
    try match.holdRight(false);
    match.play(90);
    for ([_][]const u8{ "Body 1", "Body 2" }) |name| try expectApproxEqAbs(@as(f32, 60), placeOf(match.machines[0], name).?[0], 4);
    try expectEqual(@as(usize, 0), match.wrong(&names, &.{ true, true, true, true, false, true }));
    // The crate beside the roots is the host's again, on every client.
    for (match.machines[1..match.count]) |client| {
        const crate = test_match.clientSync(client).remoteOf(client.findEntityByName("Crate").?).?;
        try expectEqual(@TypeOf(crate.mode).proxy, crate.mode);
        const slot = client.net_live.?.net.local_slot;
        try expectApproxEqAbs(@as(f32, 60), relevance.anchorOf(&client.world, slot).?[0], 4);
    }
}

test "two players made of parts who walk off side by side have each other and what is beside them, on a server" {
    try walkTogether(true);
}

test "two players made of parts who walk off side by side have each other and what is beside them, when one of them hosts" {
    try walkTogether(false);
}
