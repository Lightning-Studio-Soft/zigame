//! A client that joins a state-sync match already running (drop-in, and every
//! join to a dedicated server): its input reaches the host however long the
//! host has run, and it never keeps a scene entity the host has destroyed.
const std = @import("std");
const live_mod = @import("live.zig");
const sim_network = @import("sim_network.zig");
const sync_project = @import("state_sync_test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const Live = live_mod.Live;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;
const allocator = std.testing.allocator;

fn frames(network: *sim_network.SimNetwork, sessions: []const *Session, count: usize) void {
    for (0..count) |_| {
        for (sessions) |session| _ = session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
}

fn hostAlone(network: *sim_network.SimNetwork, root: []const u8) !*Session {
    const host = try Session.open(allocator, std.testing.io, root);
    errdefer host.deinit();
    try host.loadDefaultScene();
    try host.ops().setPlayState(.playing);
    host.net_live = try Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
    return host;
}

fn lateClient(network: *sim_network.SimNetwork, root: []const u8) !*Session {
    const client = try Session.open(allocator, std.testing.io, root);
    errdefer client.deinit();
    try client.loadDefaultScene();
    try client.ops().setPlayState(.playing);
    client.net_live = try Live.join(allocator, std.testing.io, client, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
    return client;
}

test "late_join_input: a client joining a host that has run past its 256-tick input ring moves its own player" {
    var project = try sync_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 40 }, 21);
    defer network.destroy();

    const host = try hostAlone(network, project.root);
    defer host.deinit();
    // Past the host's ring of client frames (`state_sync.frame_ring`).
    frames(network, &.{host}, 320);
    try expect(host.net_live.?.isRunning());

    const client = try lateClient(network, project.root);
    defer client.deinit();
    frames(network, &.{ host, client }, 120);
    try expect(client.net_live.?.isRunning());

    const two = host.findEntityByName("Two") orelse return error.TestUnexpectedResult;
    const before = host.world.getComponent(two, components.Transform).?.position;
    try client.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    frames(network, &.{ host, client }, 120);
    const after = host.world.getComponent(two, components.Transform).?.position;
    // Two seconds of `right` at 3 m/s; nobody pressing walks a circle of
    // radius 1.5 m, which never carries a body 4 m along x.
    try expect(after[0] - before[0] > 4.0);
}

test "late_join_scene: a client joining late drops the scene entity the host destroyed and gets the one reusing its id" {
    var project = try sync_project.create();
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 22);
    defer network.destroy();

    const host = try hostAlone(network, project.root);
    defer host.deinit();
    frames(network, &.{host}, 20);
    const crate_c = host.findEntityByName("CrateC") orelse return error.TestUnexpectedResult;
    try host.ops().destroy(crate_c);
    frames(network, &.{host}, 5);
    // The world hands the freed id out again (newest freed first).
    const fresh = try host.world.createNamedEntity("NewCrate");
    try std.testing.expectEqual(crate_c, fresh);
    try host.world.setComponent(fresh, components.Transform, .{ .position = math.vec3(5, 2, 1) });
    try host.world.setComponent(fresh, components.Replicated, .{});
    frames(network, &.{host}, 20);

    const client = try lateClient(network, project.root);
    defer client.deinit();
    frames(network, &.{ host, client }, 90);
    try expect(client.net_live.?.isRunning());
    try expect(client.findEntityByName("CrateC") == null);
    const found = client.findEntityByName("NewCrate") orelse return error.TestUnexpectedResult;
    try expectApprox(@as(f32, 5.0), client.world.getComponent(found, components.Transform).?.position[0], 0.25);
}

/// The seconds `session` has waited for the thunder of one strike.
fn waited(session: *Session, number: u32) ?f32 {
    const state = &session.audio.?.weather;
    for (state.coming[0..state.len]) |one| if (one.strike.number == number) return one.waited;
    return null;
}

test "late_join_storm: a client has the host's weather, and its thunder takes no longer" {
    var project = try sync_project.createWith(.{ .dropper = false, .extra = &.{.{
        .name = "Weather",
        .json = "{\"Weather\":{\"kind\":\"storm\",\"seed\":4,\"blend_seconds\":4},\"Replicated\":{\"fields\":\"Weather\"}}",
    }} });
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 40 }, 23);
    defer network.destroy();
    const host = try hostAlone(network, project.root);
    defer host.deinit();
    frames(network, &.{host}, 320);
    const client = try lateClient(network, project.root);
    defer client.deinit();
    frames(network, &.{ host, client }, 120);
    try expect(client.net_live.?.isRunning());
    const here = components.weather_mod.owner(&host.world).?;
    const there = components.weather_mod.owner(&client.world).?;
    const ages = [2]u32{ host.world.getComponent(here, components.Weather).?.age, client.world.getComponent(there, components.Weather).?.age };
    errdefer std.debug.print("the host's weather is {d} ticks old, the late client's {d}\n", .{ ages[0], ages[1] });
    try expect(ages[1] < ages[0] and ages[0] - ages[1] < 30);

    var nearer = [2]f32{ 0, 0 };
    var checked: f32 = 0;
    for (0..80) |_| {
        frames(network, &.{ host, client }, 20);
        const state = &client.audio.?.weather;
        if (state.len == 0) continue;
        const number = state.coming[state.len - 1].strike.number;
        const before = [2]f32{ waited(host, number) orelse continue, waited(client, number) orelse continue };
        frames(network, &.{ host, client }, 60);
        const after = [2]f32{ waited(host, number) orelse continue, waited(client, number) orelse continue };
        for (&nearer, before, after) |*sum, from, to| sum.* += to - from;
        checked += 1;
    }
    try expect(checked > 0);
    for (&nearer) |*sum| sum.* /= checked;
    errdefer std.debug.print("in a second the host's thunder is {d:.2} s nearer and the client's {d:.2} s, over {d} strikes\n", .{ nearer[0], nearer[1], checked });

    // What the host does to it is the client's too.
    host.world.getComponentMut(here, components.Weather).?.kind = .rain;
    frames(network, &.{ host, client }, 400);
    const rain = host.world.getComponent(here, components.Weather).?;
    const seen = client.world.getComponent(there, components.Weather).?;
    try expect(seen.kind == .rain and seen.change == 1);
    for (0..4) |lane| {
        const theirs: [4]f32 = rain.now_fall;
        const own: [4]f32 = seen.now_fall;
        try expectApprox(theirs[lane], own[lane], 1e-3);
    }
    try expectApprox(rain.wetness, seen.wetness, 0.02);

    try expectApprox(@as(f32, 1), nearer[0], 0.05);
    try expectApprox(@as(f32, 1), nearer[1], 0.1);
}
