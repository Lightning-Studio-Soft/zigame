//! **A character that fell and is put elsewhere** by the host's script, as a
//! respawn does, over a real match (docs/NETWORKING.md → "Characters that
//! fall"): another machine draws it there at once and whole, never on the way.
const std = @import("std");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const live_mod = @import("live.zig");
const ops_mod = @import("../ops/ops.zig");
const Joints = @import("ragdoll_eye.zig").Joints;
const sim_network = @import("sim_network.zig");
const test_project = @import("state_sync_test_project.zig");

const Session = ops_mod.Session;
const State = components.ragdoll_mod.State;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Ticks a client may draw the character where it was after the host has it
/// elsewhere: the way of a packet and what is drawn behind (`Interpolation`).
const late = 14;

const villain = [_]test_project.Extra{
    .{ .name = "Villain", .json = "{\"Transform\":{\"position\":[0,0.9,-4]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3},\"Replicated\":{}}" },
    .{ .name = "VillainModel", .parent = "Villain", .json = "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{},\"Ragdoll\":{},\"Replicated\":{\"fields\":\"Animator, Ragdoll\",\"velocity\":false}}" },
    .{ .name = "Judge", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/judge.lua\"}}" },
};

const Case = struct {
    what: []const u8,
    /// The tick it is put elsewhere in; it falls in the sixtieth, or never.
    at: usize = 400,
    falls: bool = true,
    /// The tick a script has it get up in.
    rises: usize = 0,
    does: []const u8 = "",
    ends: State,
};

const cases = [_]Case{
    .{ .what = "one that stands", .falls = false, .ends = .animated },
    .{ .what = "one that lies, and lies on", .ends = .limp },
    .{ .what = "one that lies, and gets up", .does = "zigame.ragdoll.get_up(villain)", .ends = .animated },
    .{ .what = "one that lies, and stands at once", .does = "model:set(\"Ragdoll\", { state = \"animated\" })", .ends = .animated },
    .{ .what = "one that falls, and falls on", .at = 80, .ends = .limp },
    .{ .what = "one that falls, and stands at once", .at = 80, .does = "model:set(\"Ragdoll\", { state = \"animated\" })", .ends = .animated },
    .{ .what = "one that stands, and falls there", .falls = false, .at = 80, .does = "zigame.ragdoll.fall(villain)", .ends = .limp },
    .{ .what = "one that gets up", .at = 420, .rises = 400, .ends = .animated },
};

fn openPlaying(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

/// What the host drew in its last ticks.
const Before = struct {
    drawn: [30]Joints = undefined,
    count: usize = 0,

    fn add(self: *Before, joints: Joints) void {
        self.drawn[self.count % self.drawn.len] = joints;
        self.count += 1;
    }

    /// How far `joints` are from the nearest of those.
    fn from(self: *const Before, joints: *const Joints) f32 {
        var least: f32 = std.math.inf(f32);
        for (self.drawn[0..@min(self.count, self.drawn.len)]) |*one| least = @min(least, joints.from(one));
        return least;
    }
};

test "a respawn of one who fell is seen at once, whole and nowhere between, on another machine" {
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    var wrong: usize = 0;
    for (cases) |case| {
        errdefer std.debug.print("\n[{s}]\n", .{case.what});
        const script = try std.fmt.allocPrint(allocator,
            \\function on_start(self) self.state.tick = 0 end
            \\function on_update(self, dt)
            \\  self.state.tick = self.state.tick + 1
            \\  local tick, villain, model = self.state.tick, zigame.world.find("Villain"), zigame.world.find("VillainModel")
            \\  if tick == 60 and {} then zigame.ragdoll.fall(villain, {{ x = 0, y = 10, z = -40 }}, "chest") end
            \\  if tick == {d} then zigame.ragdoll.get_up(villain) end
            \\  if tick == {d} then
            \\    zigame.physics.teleport(villain, {{ x = 15, y = 1.2, z = -4 }})
            \\    {s}
            \\  end
            \\end
        , .{ case.falls, case.rises, case.at, case.does });
        defer allocator.free(script);
        var project = try test_project.createWith(.{
            .players = 2,
            .crates = 0,
            .dropper = false,
            .extra = &villain,
            .files = &.{ .{ "assets/climber.glb", glb }, .{ "scripts/judge.lua", script } },
        });
        defer project.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 40, .jitter_ms = 5 }, 33);
        defer network.destroy();
        const host = try openPlaying(project.root);
        defer host.deinit();
        host.net_live = try live_mod.Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 2, .max_players = 4 });
        const client = try openPlaying(project.root);
        defer client.deinit();
        client.net_live = try live_mod.Live.join(allocator, std.testing.io, client, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var before = Before{};
        var there: ?usize = null;
        var here: ?usize = null;
        var between: usize = 0;
        // Arms and shins are each machine's own while it falls: how far off they are,
        // before it is put elsewhere and after.
        var off = [2]f32{ 0, 0 };
        var ends = [2]State{ .animated, .animated };
        // The match begins some ticks in: the script's own count is behind.
        for (0..case.at + 260) |tick| {
            _ = host.advance(1.0 / 60.0);
            _ = client.advance(1.0 / 60.0);
            network.advanceMicros(16_667);
            _ = scratch.reset(.retain_capacity);
            var drawn: [2]Joints = undefined;
            for ([_]*Session{ host, client }, &drawn, &ends) |session, *joints, *end| {
                const model = session.findEntityByName("VillainModel").?;
                joints.* = try Joints.of(scratch.allocator(), session, model);
                end.* = session.world.getComponent(model, components.Ragdoll).?.state;
            }
            before.add(drawn[0]);
            const at = [2]f32{ drawn[0].at[0][0], drawn[1].at[0][0] };
            if (there == null and at[0] > 12) there = tick;
            if (here == null and at[1] > 12) here = tick;
            const how = &off[@intFromBool(here != null)];
            if (here != null or at[1] < 3) how.* = @max(how.*, before.from(&drawn[1]));
            if (there == null) continue;
            if (at[1] > 3 and at[1] < 12) between += 1;
        }
        try expect(there != null);
        const waits = if (here) |tick| tick - there.? else 9999;
        std.debug.print("\n[respawn] {s}: drawn there {d} ticks later, {d} pictures between, {d:.3} m off at most before and {d:.3} after, {t} there and {t} here", .{ case.what, waits, between, off[0], off[1], ends[0], ends[1] });
        try expectEqual(case.ends, ends[0]);
        if (between > 0 or waits > late or off[1] > @max(off[0], 0.1) + 0.15 or ends[1] != case.ends) {
            std.debug.print("   <<< wrong", .{});
            wrong += 1;
        }
    }
    std.debug.print("\n", .{});
    try expectEqual(@as(usize, 0), wrong);
}
