//! Regression tests for Stream 2 networking upgrades:
//! - `zigame.net.*` Lua API & reliable custom message RPCs (`send`/`broadcast`/`on("net_message")`)
//! - `state_sync` `.owned` entity non-transform replication (`Health`, `Variables`)
//! - `Variables.number` discrete stepping (never float-interpolating counters)
//! - `state_sync` `CharacterBody` reconciliation
//! - `state_sync` late join (admitting a peer after dynamic spawns)
//! - `Live.resolveAddress` (`localhost:4242` & IPv4/IPv6)
//! - `PlayerSlot` respected by `PlayerController`
const std = @import("std");
const live_mod = @import("live.zig");
const sim_network = @import("sim_network.zig");
const sync_project = @import("state_sync_test_project.zig");
const test_project = @import("test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const replication = @import("replication.zig");
const math = @import("../math/vec.zig");

const Live = live_mod.Live;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;
const allocator = std.testing.allocator;

test "Live.resolveAddress accepts localhost:port and IPv4 literals" {
    const local = try Live.resolveAddress(std.testing.io, "localhost:4242");
    try expectEqual(@as(u16, 4242), local.getPort());
    const ip4 = try Live.resolveAddress(std.testing.io, "127.0.0.1:5150");
    try expectEqual(@as(u16, 5150), ip4.getPort());
    try std.testing.expectError(error.BindFailed, Live.resolveAddress(std.testing.io, "not_a_port"));
}

test "replication.apply steps Variables cleanly without float interpolation and honors skip_transform" {
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    var registry = @import("../ecs/component_registry.zig").ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const entity = try world.createNamedEntity("Player");
    try world.setComponent(entity, components.Transform, .{ .position = math.vec3(1, 0, 0) });
    try world.setComponent(entity, components.Health, .{ .current = 100, .max = 100 });
    var vars = components.Variables{};
    const score_var = vars.declare("score") orelse return error.TestUnexpectedResult;
    score_var.kind = .number;
    score_var.number = 2;
    try world.setComponent(entity, components.Variables, vars);
    var rep = components.Replicated{};
    rep.setFields("Transform,Health,Variables");
    try world.setComponent(entity, components.Replicated, rep);

    var cache = replication.LayoutCache.init(allocator);
    defer cache.deinit();
    const layout = try cache.get(&registry, &rep);

    var rec_a = try replication.capture(allocator, layout, &world, entity, null, .{});
    defer rec_a.deinit(allocator);

    world.getComponentMut(entity, components.Transform).?.position = math.vec3(9, 0, 0);
    world.getComponentMut(entity, components.Health).?.current = 40;
    world.getComponentMut(entity, components.Variables).?.declare("score").?.number = 3;
    var rec_b = try replication.capture(allocator, layout, &world, entity, null, .{});
    defer rec_b.deinit(allocator);

    // Put entity back at x = 1, health = 100, score = 2.
    world.getComponentMut(entity, components.Transform).?.position = math.vec3(1, 0, 0);
    world.getComponentMut(entity, components.Health).?.current = 100;
    world.getComponentMut(entity, components.Variables).?.declare("score").?.number = 2;

    // 1. Blend 0.33 between rec_a (score=2) and rec_b (score=3) -> score MUST stay exact integer 2, not 2.33!
    try replication.apply(&world, layout, entity, &rec_a, .{ .toward = &rec_b, .blend = 0.33 });
    try expectApprox(@as(f64, 2.0), world.getComponent(entity, components.Variables).?.get("score").?.number, 1e-6);

    // 2. skip_transform applies Health=40 & score=3 while leaving Transform.position untouched at x = 1!
    world.getComponentMut(entity, components.Transform).?.position = math.vec3(1, 0, 0);
    try replication.apply(&world, layout, entity, &rec_b, .{ .skip_transform = true });
    try expectApprox(@as(f32, 1.0), world.getComponent(entity, components.Transform).?.position[0], 1e-4);
    try expectApprox(@as(f32, 40.0), world.getComponent(entity, components.Health).?.current, 0.5);
    try expectApprox(@as(f64, 3.0), world.getComponent(entity, components.Variables).?.get("score").?.number, 1e-6);
}

fn writeTestFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

test "zigame.net.* Lua API, custom RPC messages, and state_sync owned Health updates work live" {
    var project = try sync_project.create();
    defer project.deinit();

    // Add a script on player entities that exercises zigame.net.* queries and exchanges custom RPC messages.
    try writeTestFile(project.root, "scripts/net_probe.lua",
        \\function on_start(self)
        \\  self.state.slot = self:get("PlayerSlot").slot
        \\  self.state.sent = false
        \\  zigame.on("net_message", function(msg)
        \\    if self.state.slot == zigame.net.local_slot() then
        \\      zigame.vars.set("got_msg", msg.topic .. ":" .. msg.data .. ":" .. tostring(msg.from_slot))
        \\    end
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  if not self.state.sent and zigame.net.is_networked() and self.state.slot == zigame.net.local_slot() then
        \\    self.state.sent = true
        \\    if zigame.net.is_host() then
        \\      local ok = zigame.net.send(2, "welcome_rpc", "hello_client")
        \\      zigame.vars.set("sent_ok", tostring(ok))
        \\    else
        \\      local ok = zigame.net.broadcast("ping_rpc", "hello_host")
        \\      zigame.vars.set("sent_ok", tostring(ok))
        \\    end
        \\  end
        \\end
    );

    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 7);
    defer network.destroy();

    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    const host_probe = try host_session.world.createNamedEntity("NetVars");
    var probe_script = components.ScriptComponent{};
    probe_script.setPath("scripts/net_probe.lua");
    var probe_vars = components.Variables{};
    probe_vars.declare("got_msg").?.kind = .text;
    probe_vars.declare("sent_ok").?.kind = .text;
    try host_session.world.setComponent(host_probe, components.Variables, probe_vars);
    const host_one = host_session.findEntityByName("One").?;
    try host_session.world.setComponent(host_one, components.ScriptComponent, probe_script);
    // Give player Two a Health component and replicate it!
    const host_two = host_session.findEntityByName("Two").?;
    try host_session.world.setComponent(host_two, components.ScriptComponent, probe_script);
    try host_session.world.setComponent(host_two, components.Health, .{ .current = 100, .max = 100 });
    host_session.world.getComponentMut(host_two, components.Replicated).?.setFields("Transform,Health");
    try host_session.ops().setPlayState(.playing);

    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    const client_probe = try client_session.world.createNamedEntity("NetVars");
    try client_session.world.setComponent(client_probe, components.Variables, probe_vars);
    const client_one = client_session.findEntityByName("One").?;
    try client_session.world.setComponent(client_one, components.ScriptComponent, probe_script);
    const client_two = client_session.findEntityByName("Two").?;
    try client_session.world.setComponent(client_two, components.ScriptComponent, probe_script);
    try client_session.world.setComponent(client_two, components.Health, .{ .current = 100, .max = 100 });
    client_session.world.getComponentMut(client_two, components.Replicated).?.setFields("Transform,Health");
    try client_session.ops().setPlayState(.playing);

    const options = live_mod.Options{ .model = .state_sync, .expected_players = 2 };
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);

    for (0..120) |frame| {
        if (frame == 70) {
            // Host damages client's owned player entity Two from 100 to 55.
            host_session.world.getComponentMut(host_two, components.Health).?.current = 55;
        }
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }

    // Verify client's owned player entity received host's authoritative Health=55!
    const client_hp = client_session.world.getComponent(client_two, components.Health).?.current;
    try expectApprox(@as(f32, 55.0), client_hp, 1.0);

    // Verify Lua scripts on both sides saw accurate zigame.net.* info & exchanged custom messages!
    const host_eval = try host_session.ops().eval(allocator, .{ .source = "vars.got_msg .. '|' .. vars.sent_ok .. '|' .. tostring(net.is_host()) .. ':' .. tostring(net.local_slot())" });
    defer Session.freeEvalResult(allocator, host_eval);
    const client_eval = try client_session.ops().eval(allocator, .{ .source = "vars.got_msg .. '|' .. vars.sent_ok .. '|' .. tostring(net.is_host()) .. ':' .. tostring(net.local_slot())" });
    defer Session.freeEvalResult(allocator, client_eval);
    try std.testing.expectEqualStrings("", host_eval.err);
    try std.testing.expectEqualStrings("\"ping_rpc:hello_host:2|true|true:1\"", host_eval.value);
    try std.testing.expectEqualStrings("", client_eval.err);
    try std.testing.expectEqualStrings("\"welcome_rpc:hello_client:1|true|false:2\"", client_eval.value);
}

test "state_sync late join admits a client after the match started and replicates prior dynamic spawns" {
    var project = try sync_project.create();
    defer project.deinit();

    const network = try sim_network.SimNetwork.create(allocator, 3, .{ .latency_ms = 20 }, 11);
    defer network.destroy();

    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    try host_session.ops().setPlayState(.playing);

    // Host starts immediately with 1 player but leaves room for up to 4 late joiners!
    const host_opts = live_mod.Options{ .model = .state_sync, .expected_players = 1, .max_players = 4 };
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, host_opts);

    // Advance 30 frames alone, then dynamically spawn a new Replicated crate on the host!
    for (0..30) |_| {
        _ = host_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(host_session.net_live.?.isRunning());
    const spawned = try host_session.world.createNamedEntity("LateCrate");
    try host_session.world.setComponent(spawned, components.Transform, .{ .position = math.vec3(7, 2, 0) });
    try host_session.world.setComponent(spawned, components.Replicated, .{});

    for (0..15) |_| {
        _ = host_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }

    // Now client joins LATE!
    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    try client_session.ops().setPlayState(.playing);
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });

    for (0..90) |_| {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try expect(client_session.net_live.?.isRunning());
    const found = client_session.findEntityByName("LateCrate") orelse return error.TestUnexpectedResult;
    try expectApprox(@as(f32, 7.0), client_session.world.getComponent(found, components.Transform).?.position[0], 0.25);
}

test "PlayerController honors PlayerSlot so slot 2 moves only from player 2 input" {
    var project = try test_project.create();
    defer project.deinit();

    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const hero = try session.world.createNamedEntity("SlotTwoHero");
    try session.world.setComponent(hero, components.Transform, .{ .position = math.vec3(0, 1.5, 0) });
    try session.world.setComponent(hero, components.CharacterBody, .{});
    try session.world.setComponent(hero, components.PlayerSlot, .{ .slot = 2 });
    try session.world.setComponent(hero, components.PlayerController, .{
        .preset = .top_down,
        .speed = 6.0,
        .horizontal_action = comptime @import("../ecs/component_meta.zig").fixedString(24, "right"),
        .horizontal_action_len = 5,
    });
    try session.ops().setPlayState(.playing);

    // Holding slot 1's action must NOT move slot 2's PlayerController.
    try session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold, .player = 1 });
    try session.ops().step(20);
    const x_after_p1 = session.world.getComponent(hero, components.Transform).?.position[0];
    try expectApprox(@as(f32, 0.0), x_after_p1, 0.05);

    // Holding slot 2's action MUST move slot 2's PlayerController!
    try session.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold, .player = 2 });
    try session.ops().step(25);
    const x_after_p2 = session.world.getComponent(hero, components.Transform).?.position[0];
    try expect(x_after_p2 > 0.5);
}

test "state_sync reconciles CharacterBody owned players when host corrects position" {
    var project = try sync_project.create();
    defer project.deinit();

    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 20 }, 19);
    defer network.destroy();

    const host_session = try Session.open(allocator, std.testing.io, project.root);
    defer host_session.deinit();
    try host_session.loadDefaultScene();
    const host_two = host_session.findEntityByName("Two").?;
    host_session.world.removeComponent(host_two, components.RigidBody);
    host_session.world.removeComponent(host_two, components.ScriptComponent);
    try host_session.world.setComponent(host_two, components.CharacterBody, .{ .radius = 0.4, .height = 1.6 });
    try host_session.ops().setPlayState(.playing);

    const client_session = try Session.open(allocator, std.testing.io, project.root);
    defer client_session.deinit();
    try client_session.loadDefaultScene();
    const client_two = client_session.findEntityByName("Two").?;
    client_session.world.removeComponent(client_two, components.RigidBody);
    client_session.world.removeComponent(client_two, components.ScriptComponent);
    try client_session.world.setComponent(client_two, components.CharacterBody, .{ .radius = 0.4, .height = 1.6 });
    try client_session.ops().setPlayState(.playing);

    const options = live_mod.Options{ .model = .state_sync, .expected_players = 2 };
    host_session.net_live = try Live.host(allocator, std.testing.io, host_session, network.transport(0), null, options);
    client_session.net_live = try Live.join(allocator, std.testing.io, client_session, network.transport(1), null, .{ .hub = 0 }, options);

    for (0..30) |_| {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    // Host teleports player Two's CharacterBody to x = 6.0; client must reconcile!
    try expect(host_session.physics.?.teleport(host_two, math.vec3(6.0, 1.0, 0), null));
    for (0..180) |_| {
        _ = host_session.advance(1.0 / 60.0);
        _ = client_session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    const client_x = client_session.world.getComponent(client_two, components.Transform).?.position[0];
    try expectApprox(@as(f32, 6.0), client_x, 0.35);
}
