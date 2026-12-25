//! A character that falls and that a client is **told of while the match runs**
//! (docs/NETWORKING.md → "Characters that fall"): one the game made after the
//! start, for a player who joins late, and one a player walked away from and
//! comes back to. All of it is told then, a body that lies too, and it lies
//! there as it does on the host.
const std = @import("std");
const channel = @import("channel.zig");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const live_mod = @import("live.zig");
const ops_mod = @import("../ops/ops.zig");
const net_session = @import("session.zig");
const Joints = @import("ragdoll_eye.zig").Joints;
const sim_network = @import("sim_network.zig");
const test_project = @import("state_sync_test_project.zig");
const transport_mod = @import("transport.zig");

const Session = ops_mod.Session;
const State = components.ragdoll_mod.State;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Makes the villain in the tenth tick.
const makes_it =
    \\  if tick == 10 then
    \\    local body = zigame.world.spawn("Villain")
    \\    body:add("Transform", { position = { x = 0, y = 0.9, z = -4 } })
    \\    body:add("CharacterBody", { height = 1.8, radius = 0.3 })
    \\    body:add("Replicated", {})
    \\    local model = zigame.world.spawn("VillainModel")
    \\    model:add("Transform", { position = { x = 0, y = -0.9, z = 0 } })
    \\    model:add("MeshRenderer", { mesh = "assets/climber.glb" })
    \\    model:add("Animator", { clip = "Idle" })
    \\    model:add("Ragdoll", {})
    \\    model:add("Replicated", { fields = "Animator, Ragdoll", velocity = false })
    \\    model:set_parent(body)
    \\  end
;

/// Takes the second player far away, and back two seconds later.
const takes_two_away =
    \\  if tick == 400 then zigame.physics.teleport(zigame.world.find("Two"), { x = 60, y = 0.4, z = 0 }) end
    \\  if tick == 520 then zigame.physics.teleport(zigame.world.find("Two"), { x = 0, y = 0.4, z = 0 }) end
;

fn judge(comptime does: []const u8) []const u8 {
    return "function on_start(self) self.state.tick = 0 end\n" ++
        "function on_update(self, dt)\n" ++
        "  self.state.tick = self.state.tick + 1\n" ++
        "  local tick = self.state.tick\n" ++
        "  if tick == 40 then zigame.ragdoll.fall(zigame.world.find(\"Villain\")) end\n" ++
        does ++ "\nend\n";
}

const far_from_all = [_]test_project.Extra{
    .{ .name = "Villain", .json = "{\"Transform\":{\"position\":[0,0.9,-4]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3},\"Replicated\":{\"relevance\":15}}" },
    .{ .name = "VillainModel", .parent = "Villain", .json = "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{\"clip\":\"Idle\"},\"Ragdoll\":{},\"Replicated\":{\"fields\":\"Animator, Ragdoll\",\"velocity\":false}}" },
};

/// A client's line on which every snapshot is lost while it is `blind`; what is
/// told of things as they come arrives.
const Line = struct {
    line: transport_mod.Transport,
    blind: bool,

    const vtable = transport_mod.Transport.VTable{ .send = send, .receive = receive, .address = address };

    fn send(ctx: *anyopaque, to: transport_mod.Address, bytes: []const u8) transport_mod.SendError!void {
        const self: *Line = @ptrCast(@alignCast(ctx));
        return self.line.send(to, bytes);
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?transport_mod.Datagram {
        const self: *Line = @ptrCast(@alignCast(ctx));
        var got = self.line.receive(buffer) orelse return null;
        if (!self.blind) return got;
        var from: usize = channel.header_len;
        var kept: usize = from;
        while (from < got.bytes.len) {
            const reliable = got.bytes[from] == @backingInt(channel.Kind.reliable);
            const head: usize = if (reliable) 8 else 4;
            const len = head + std.mem.readInt(u16, got.bytes[from + head - 2 ..][0..2], .little);
            if (reliable or got.bytes[from + 1] != @backingInt(net_session.Kind.snapshot)) {
                std.mem.copyForwards(u8, got.bytes[kept..][0..len], got.bytes[from..][0..len]);
                kept += len;
            }
            from += len;
        }
        got.bytes = got.bytes[0..kept];
        return got;
    }

    fn address(ctx: *anyopaque) transport_mod.Address {
        const self: *Line = @ptrCast(@alignCast(ctx));
        return self.line.address();
    }
};

fn openPlaying(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

/// A host whose script does `does`, and a client that joins in tick `joins`.
/// Fails unless the client has the villain at the end, lying as it does there,
/// and, if it `left`, unless it had none half way. From the first tick it has one
/// it is told of, that one falls by nobody's word but the host's; `blind`, the
/// client gets no snapshot until it has had it for a third of a second.
fn expectItLiesThere(comptime does: []const u8, extra: []const test_project.Extra, joins: usize, left: bool, blind: bool) !void {
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    var all: [3]test_project.Extra = undefined;
    @memcpy(all[0..extra.len], extra);
    all[extra.len] = .{ .name = "Judge", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/judge.lua\"}}" };
    var project = try test_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .extra = all[0 .. extra.len + 1],
        .files = &.{ .{ "assets/climber.glb", glb }, .{ "scripts/judge.lua", judge(does) } },
    });
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 30 }, 33);
    defer network.destroy();
    const host = try openPlaying(project.root);
    defer host.deinit();
    host.net_live = try live_mod.Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = if (joins == 0) 2 else 1, .max_players = 4 });
    var line = Line{ .line = network.transport(1), .blind = blind };
    var had: usize = 0;
    var client: ?*Session = null;
    defer if (client) |other| other.deinit();
    for (0..800) |tick| {
        if (tick == joins) {
            client = try openPlaying(project.root);
            client.?.net_live = try live_mod.Live.join(allocator, std.testing.io, client.?, .{ .ctx = &line, .vtable = &Line.vtable }, null, .{ .hub = 0 }, .{ .model = .state_sync });
        }
        _ = host.advance(1.0 / 60.0);
        if (client) |other| _ = other.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
        if (left and tick == 510) try expect(client.?.findEntityByName("VillainModel") == null);
        if (tick <= if (left) 510 else joins) continue;
        const told_of = client.?.findEntityByName("VillainModel") orelse continue;
        errdefer std.debug.print("\nnobody leads it here in tick {d}\n", .{tick});
        try expect(components.ragdoll_mod.isLed(&client.?.world, told_of));
        had += 1;
        if (had == 20) line.blind = false;
    }
    try expect(had > 20);
    const there = host.findEntityByName("VillainModel").?;
    const here = client.?.findEntityByName("VillainModel") orelse return error.TheClientHasNone;
    try expectEqual(State.limp, host.world.getComponent(there, components.Ragdoll).?.state);
    try expectEqual(State.limp, client.?.world.getComponent(here, components.Ragdoll).?.state);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const lies = try Joints.of(arena.allocator(), host, there);
    const seen = try Joints.of(arena.allocator(), client.?, here);
    try expect(seen.from(&lies) < 0.005);
}

test "one that joins late finds a character that the game made meanwhile and that lies" {
    try expectItLiesThere(makes_it, &.{}, 400, false, false);
}

test "one it is told of before its first snapshot waits for the host's word" {
    try expectItLiesThere(makes_it, &.{}, 400, false, true);
}

test "a player who walked away from one that lies finds it there again" {
    try expectItLiesThere(takes_two_away, &far_from_all, 0, true, false);
}
