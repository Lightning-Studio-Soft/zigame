//! The lockstep tick rate through the shared `Driver` on two real Sessions:
//! at 30 Hz the game still steps every 60 Hz frame, a tick's frames go out on
//! its first frame only, and a tap that lands between two ticks (one frame
//! long) still reaches both games, the same on each.
const std = @import("std");
const driver_mod = @import("driver.zig");
const session_mod = @import("session.zig");
const sim_network = @import("sim_network.zig");
const input_frame_mod = @import("input_frame.zig");
const game_id_mod = @import("game_id.zig");
const test_project = @import("test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Driver = driver_mod.Driver;
const InputFrame = input_frame_mod.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const Peer = struct {
    session: *Session,
    net: session_mod.NetSession,
    driver: Driver,
    /// How high player one's entity got on this machine.
    highest: f32 = 0,
};

fn pumpAll(peers: []Peer, network: *sim_network.SimNetwork, now_us: *u64, milliseconds: u32) !void {
    var left: u32 = @max(milliseconds, 1);
    while (left > 0) : (left -= 1) {
        for (peers) |*peer| try peer.net.update(now_us.* / 1000);
        if (milliseconds > 0) {
            network.advance(1);
            now_us.* += std.time.us_per_ms;
        }
    }
}

test "at 30 Hz the game steps every frame, and a one-frame tap between two ticks still reaches both games" {
    var project = try test_project.create();
    defer project.deinit();
    try test_project.setTickRate(&project, 30);
    const io = std.testing.io;
    var peers: [2]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.session.deinit();
    for (&peers) |*peer| {
        peer.* = .{ .session = try Session.open(allocator, io, project.root), .net = undefined, .driver = undefined };
        opened += 1;
        try peer.session.loadDefaultScene();
        try peer.session.ops().setPlayState(.playing);
    }
    const game_id = game_id_mod.compute(allocator, io, project.root, peers[0].session.scene_path orelse "");
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 30 }, 8);
    defer network.destroy();
    var now_us: u64 = 0;
    peers[0].net = session_mod.NetSession.host(allocator, network.transport(0), game_id, 2);
    peers[1].net = try session_mod.NetSession.join(allocator, network.transport(1), game_id, .{ .hub = 0 });
    defer for (&peers) |*peer| peer.net.deinit();
    var waited: u32 = 0;
    while (!peers[1].net.isJoined()) : (waited += 1) {
        if (waited > 5_000) return error.JoinFailed;
        try pumpAll(&peers, network, &now_us, 1);
    }
    try peers[0].net.start(now_us / 1000);
    try pumpAll(&peers, network, &now_us, 200);
    for (&peers) |*peer| {
        while (peer.net.nextEvent()) |_| {}
        peer.driver = try Driver.init(allocator, io, &peer.net, .lockstep, peer.net.local_slot, 2, null, 30, 0, 60);
    }
    defer for (&peers) |*peer| peer.driver.deinit(peer.session);

    const map = &peers[0].session.input_map;
    const jump = InputFrame.buttonIndex(map, "jump") orelse return error.NoJumpAction;
    var tapped_at: ?u64 = null;
    var frame: u32 = 0;
    while (frame < 300) : (frame += 1) {
        for (&peers, 0..) |*peer, index| {
            var local = InputFrame{};
            // Player one taps jump for ONE frame, a frame that is the second
            // step of a tick: a frame no tick sends.
            if (index == 0 and tapped_at == null and peer.driver.nextTick() >= 120 and peer.driver.step_phase == 1) {
                local.buttons = @as(u64, 1) << jump;
                tapped_at = peer.driver.nextTick();
            }
            peer.net.setTick(peer.driver.nextTick());
            const before = peer.session.frame;
            const stepped = try peer.driver.frame(peer.session, local, true);
            // A step a frame, never two: the game moves at 60 Hz.
            try expect(peer.session.frame - before <= 1);
            try expectEqual(stepped, peer.session.frame == before + 1);
            const one = peer.session.findEntityByName("One").?;
            peer.highest = @max(peer.highest, peer.session.world.getComponent(one, components.Transform).?.position[1]);
        }
        try pumpAll(&peers, network, &now_us, 0);
        network.advanceMicros(session_mod.tick_us);
        now_us += session_mod.tick_us;
    }
    try expect(tapped_at != null);
    for (&peers) |*peer| {
        const stats = peer.driver.stats();
        try expectEqual(@as(u32, 30), stats.tick_rate);
        // Two fixed steps a lockstep tick (and a step half-way through one).
        try expect(stats.ticks >= 250);
        try expect(stats.net_ticks * 2 >= stats.ticks and stats.net_ticks * 2 <= stats.ticks + 1);
        try expect(peer.driver.desync() == null);
    }
    std.debug.print("\n30 Hz tap at step {d}: player one rose to {d:.2} m on the host, {d:.2} m on the guest\n", .{ tapped_at.?, peers[0].highest, peers[1].highest });
    try expect(peers[0].highest > 0.3);
    try expectEqual(peers[0].highest, peers[1].highest);
}
