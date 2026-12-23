//! State sync end to end on a small physics game (`state_sync_test_project`):
//! the input message's bytes, the host's input delay, the authority rule on a
//! client's world, and whole matches through the simulated network — every
//! snapshot a client read equal to what the host sent, the host's frames
//! reproducing its digest in a fresh Session, predicted players corrected by
//! a few centimetres, entities spawned and despawned on every client.
const std = @import("std");
const state_sync = @import("state_sync.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");
const input_frame_mod = @import("input_frame.zig");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

test "an input message carries its frames and acknowledgements, and a bad one is Malformed" {
    const shape = input_frame_mod.Shape{};
    const third = input_frame_mod.InputFrame{ .buttons = 4, .axes = .{ 100, -5, 0, 0, 0, 0, 0, 0 } };
    var frames: [3 * input_frame_mod.wire_len]u8 = @splat(0);
    shape.encode(&.{.{ .buttons = 1 }}, frames[0..24]);
    shape.encode(&.{third}, frames[48..72]);
    var message = state_sync.InputMessage{ .newest_tick = 40, .ack_newest = 7, .ack_mask = 0b1011, .count = 3, .frames = &frames };
    message.view_lags[2] = 9;
    var buffer: [state_sync.inputMessageMax(.{})]u8 = undefined;
    const bytes = message.encode(&buffer);
    const back = try state_sync.InputMessage.decode(bytes, shape);
    try expectEqual(@as(u64, 40), back.newest_tick);
    try expectEqual(@as(usize, 3), back.count);
    var page: [1]input_frame_mod.InputFrame = undefined;
    try shape.decode(back.frameBytes(2), &page);
    try expect(page[0].eql(third));
    try expectEqual(@as(?u32, 7), back.ack_newest);
    try expectEqual(@as(u32, 0b1011), back.ack_mask);
    try expectEqual(@as(u8, 9), back.view_lags[2]);
    try expectError(error.Malformed, state_sync.InputMessage.decode(bytes[0 .. bytes.len - 1], shape));
    var lying = buffer;
    lying[8] = 13;
    try expectError(error.Malformed, state_sync.InputMessage.decode(lying[0..bytes.len], shape));
    // No acknowledgement yet is its own value.
    const empty: [input_frame_mod.wire_len]u8 = @splat(0);
    const none = try state_sync.InputMessage.decode((state_sync.InputMessage{ .newest_tick = 0, .count = 1, .frames = &empty }).encode(&buffer), shape);
    try expectEqual(@as(?u32, null), none.ack_newest);
}

test "a client's frames are its map's own length: another map's length, or a bit past this map's actions, is refused" {
    // 200 actions: 198 digital (the menu's eight among them) and 10 axes.
    const mine = input_frame_mod.Shape{ .buttons = 198, .axes = 10 };
    var frames: [2 * 45]u8 = @splat(0);
    var pressed: [4]input_frame_mod.InputFrame = @splat(.{});
    pressed[2].buttons = 1 << 22;
    pressed[1].axes[1] = 7;
    mine.encode(&pressed, frames[45..90]);
    var buffer: [state_sync.inputMessageMax(mine)]u8 = undefined;
    const bytes = (state_sync.InputMessage{ .newest_tick = 9, .count = 2, .frames = &frames, .shape = mine }).encode(&buffer);
    try expectEqual(state_sync.input_header_len + 2 * 46, bytes.len);
    const back = try state_sync.InputMessage.decode(bytes, mine);
    var read: [4]input_frame_mod.InputFrame = undefined;
    try mine.decode(back.frameBytes(1), &read);
    try expect(input_frame_mod.eqlPages(&pressed, &read));
    // A map of 20 actions reads another length: refused, both ways.
    const theirs = input_frame_mod.Shape{ .buttons = 24, .axes = 4 };
    try expectError(error.Malformed, state_sync.InputMessage.decode(bytes, theirs));
    var small: [2 * 11]u8 = @splat(0);
    var small_buffer: [state_sync.inputMessageMax(theirs)]u8 = undefined;
    const short = (state_sync.InputMessage{ .newest_tick = 9, .count = 2, .frames = &small, .shape = theirs }).encode(&small_buffer);
    _ = try state_sync.InputMessage.decode(short, theirs);
    try expectError(error.Malformed, state_sync.InputMessage.decode(short, mine));
    // A press of a 199th digital action this map has not got.
    var past = buffer;
    past[9 + 45 + 24] |= 0x40;
    try expectError(error.Malformed, state_sync.InputMessage.decode(past[0..bytes.len], mine));
}

test "the host's input buffer covers both ways' jitter" {
    // 20 ms of jitter either way: 40 ms is 3 ticks, plus two.
    try expectEqual(@as(u32, 5), state_sync.Host.bufferFor(20));
    try expectEqual(@as(u32, 2), state_sync.Host.bufferFor(0));
}

test "on a client, what is not its own keeps only what draws it and what it collides with" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, components.Transform, .{});
    try world.setComponent(crate, components.MeshRenderer, .{});
    try world.setComponent(crate, components.RigidBody, .{ .motion = .dynamic });
    try world.setComponent(crate, components.Collider, .{});
    try world.setComponent(crate, components.Lifetime, .{});
    try world.setComponent(crate, components.ActiveRagdoll, .{});
    try world.setComponent(crate, components.Grab, .{});
    try world.setComponent(crate, components.Breakable, .{ .threshold = 5 });
    try world.setComponent(crate, components.ScriptComponent, .{});
    try world.setComponent(crate, components.PlayerSlot, .{ .slot = 2 });
    try world.setComponent(crate, components.Replicated, .{});
    state_sync.stripForClient(&world, &registry, crate, true);
    try expect(world.getComponent(crate, components.MeshRenderer) != null);
    try expect(world.getComponent(crate, components.Collider) != null);
    try expect(world.getComponent(crate, components.Replicated) != null);
    try expect(world.getComponent(crate, components.PlayerSlot) != null);
    try expect(world.getComponent(crate, components.RigidBody).?.motion == .kinematic);
    try expect(world.getComponent(crate, components.RigidBody).?.is_trigger);
    try expect(!world.getComponent(crate, components.ScriptComponent).?.enabled);
    try expect(world.getComponent(crate, components.Lifetime) == null);
    try expect(world.getComponent(crate, components.ActiveRagdoll) == null);
    try expect(world.getComponent(crate, components.Grab) == null);
    try expect(world.getComponent(crate, components.Breakable).?.threshold > 1e8);
    // Who owns what: an entity's own slot, or its nearest ancestor's.
    const hand = try world.createNamedEntity("Hand");
    try world.setParent(hand, crate);
    try expectEqual(@as(u8, 2), state_sync.ownerSlot(&world, hand));
    try expectEqual(@as(u8, 0), state_sync.ownerSlot(&world, try world.createEntity()));
}

fn runMatch(options: sim_harness.Options) !sim_harness.Report {
    var project = try test_project.create();
    defer project.deinit();
    return sim_harness.run(allocator, std.testing.io, project.root, options);
}

fn printReport(report: *const sim_harness.Report) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("{s}", .{out.written()});
}

test "three peers at 60 ms with loss: every snapshot a client read is the host's, and the host's frames replay its digest" {
    var report = try runMatch(.{
        .model = .state_sync,
        .peers = 3,
        .ticks = 600,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 3, .duplicate_percent = 1, .reorder_percent = 2 },
        .input_rate = 0.2,
        .seed = 9,
        .verify_replay = true,
    });
    defer report.deinit(allocator);
    try printReport(&report);
    try expect(report.refusal == null);
    try expect(report.in_sync);
    try expectEqual(@as(u64, 600), report.replay_ticks_compared);
    try expect(report.replay_first_mismatch == null);
    try expect(report.peers[0].snapshots_sent > 500);
    for (report.peers[1..]) |client| {
        try expect(client.snapshots_checked > 200);
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        try expect(client.entries_decoded > 500);
        try expect(client.corrections > 100);
        try expect(client.correction_max_cm < 10);
        try expect(client.interpolation_ms > 80 and client.interpolation_ms < 160);
        // The ball the host dropped, and took away.
        try expectEqual(@as(u64, 1), client.spawns);
        try expectEqual(@as(u64, 1), client.despawns);
    }
    // The JSON says the same.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeJson(&out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    try expectEqual(@as(i64, 600), parsed.value.object.get("replay_ticks_compared").?.integer);
    try expect(parsed.value.object.get("peers").?.array.items[1].object.get("correction_max_cm") != null);
}

test "a snapshot budget too small for everything still sends the own player every time, and the rest by priority" {
    var report = try runMatch(.{
        .model = .state_sync,
        .peers = 2,
        .players = 3,
        .ticks = 300,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 5 },
        .input_rate = 0.3,
        .seed = 4,
        .sync = .{ .snapshot_budget = 60 },
    });
    defer report.deinit(allocator);
    try printReport(&report);
    try expect(report.in_sync);
    const client = report.peers[1];
    try expectEqual(@as(u64, 0), client.entries_mismatched);
    // Every snapshot carried the player, so every one could correct it…
    try expect(client.corrections + 5 >= client.snapshots_received);
    // …and the budget kept each small: fewer entries than a full snapshot.
    try expect(report.peers[0].entries_sent < report.peers[0].snapshots_sent * 6);
}

test "an entity the host sends while its clip plays backwards arrives with its clip" {
    const sim_network = @import("sim_network.zig");
    const session_mod = @import("session.zig");
    const ops_mod = @import("../ops/ops.zig");
    var project = try test_project.create();
    defer project.deinit();
    const game = try ops_mod.Session.open(allocator, std.testing.io, project.root);
    defer game.deinit();
    try game.loadDefaultScene();
    const walker = try game.world.createNamedEntity("Walker");
    try game.world.setComponent(walker, components.Replicated, .{});
    var animator = components.Animator{ .speed = -1, .time = -12.3 };
    animator.setClip("Walk");
    try game.world.setComponent(walker, components.Animator, animator);
    const message = try @import("state_sync_host.zig").spawnMessage(allocator, game, walker);
    defer allocator.free(message);
    game.world.destroyEntity(walker);

    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    var host_net = session_mod.NetSession.host(allocator, network.transport(0), 0x1234, 2);
    defer host_net.deinit();
    var client_net = try session_mod.NetSession.join(allocator, network.transport(1), 0x1234, .{ .hub = 0 });
    defer client_net.deinit();
    for (0..10) |step| {
        try host_net.update(step);
        try client_net.update(step);
        network.advance(1);
    }
    var sync_client = state_sync.Client.init(allocator, &client_net, 2, 2, .{});
    defer sync_client.deinit();
    try host_net.broadcast(.spawn, message, true);
    try host_net.update(20);
    network.advance(1);
    try client_net.update(21);
    _ = try sync_client.frame(game, &.{input_frame_mod.InputFrame{}}, false);

    const arrived = game.world.entitiesWith(components.Animator);
    try expectEqual(@as(usize, 1), arrived.len);
    const shown = game.world.getComponent(arrived[0], components.Animator).?;
    try std.testing.expectEqualStrings("Walk", shown.getClip());
    try expectEqual(@as(f32, -1), shown.speed);
}

test "adversarial: malformed or non-replicated spawn messages leave no leaked entities or id mappings" {
    const sim_network = @import("sim_network.zig");
    const session_mod = @import("session.zig");
    const ops_mod = @import("../ops/ops.zig");
    var project = try test_project.create();
    defer project.deinit();
    const game = try ops_mod.Session.open(allocator, std.testing.io, project.root);
    defer game.deinit();
    try game.loadDefaultScene();
    const before = game.world.entityCount();

    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    var host_net = session_mod.NetSession.host(allocator, network.transport(0), 0x1234, 2);
    defer host_net.deinit();
    var client_net = try session_mod.NetSession.join(allocator, network.transport(1), 0x1234, .{ .hub = 0 });
    defer client_net.deinit();
    var step: u64 = 0;
    while (step < 10) : (step += 1) {
        try host_net.update(step);
        try client_net.update(step);
        network.advance(1);
    }

    var sync_client = state_sync.Client.init(allocator, &client_net, 2, 2, .{});
    defer sync_client.deinit();

    // Host sends a spawn with host_id = 900 and broken JSON "{".
    var bad_spawn: [10]u8 = undefined;
    std.mem.writeInt(u32, bad_spawn[0..4], 900, .little);
    std.mem.writeInt(u32, bad_spawn[4..8], 0, .little);
    bad_spawn[8] = 0;
    bad_spawn[9] = '{';
    try host_net.broadcast(.spawn, &bad_spawn, true);
    try host_net.update(20);
    network.advance(1);
    try client_net.update(21);
    _ = try sync_client.frame(game, &.{input_frame_mod.InputFrame{}}, false);

    try expectEqual(before, game.world.entityCount());
    try expectEqual(@as(usize, 0), sync_client.to_local.count());

    // newest_tick == maxInt(u64) must return error.Malformed instead of overflowing newest_tick + 1.
    var overflow_in: [state_sync.input_header_len + input_frame_mod.wire_len + 1]u8 = @splat(0);
    std.mem.writeInt(u64, overflow_in[0..8], std.math.maxInt(u64), .little);
    overflow_in[8] = 1;
    try expectError(error.Malformed, state_sync.InputMessage.decode(&overflow_in, .{}));
}
