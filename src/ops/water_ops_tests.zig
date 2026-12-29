//! Tests for `water_ops.zig`, through a Session: whoever wades is heard, and is in
//! no digest.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const action_play_tests = @import("action_play_tests.zig");
const ops_mod = @import("ops.zig");
const water = @import("../water/water.zig");

const Session = ops_mod.Session;
const expect = std.testing.expect;

const Walk = struct { heard: usize, digest: u64, stirred: bool };

/// Somebody is moved through a lake for a second, knee deep.
fn walk(described: components.Water) !Walk {
    var game = try action_play_tests.Game.init("{}");
    defer game.deinit();
    const session = game.session;
    const world = &session.world;
    const lake = try world.createNamedEntity("Lake");
    try world.setComponent(lake, components.Transform, .{});
    try world.setComponent(lake, components.Water, described);
    const eye = try world.createNamedEntity("Eye");
    try world.setComponent(eye, components.Transform, .{ .position = math.vec3(0, 1.5, 4) });
    try world.setComponent(eye, components.CameraComponent, .{ .priority = 100 });
    try world.setComponent(eye, components.AudioListener, .{});
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, components.Transform, .{ .position = math.vec3(-1, 0, 0) });
    try world.setComponent(crate, components.RigidBody, .{ .motion = .kinematic });
    try world.setComponent(crate, components.Collider, .{ .shape = .capsule, .radius = 0.12, .height = 1 });
    var heard: usize = 0;
    for (0..60) |_| {
        world.getComponentMut(crate, components.Transform).?.position[0] += 2 * Session.fixed_dt;
        session.tick(Session.fixed_dt);
        heard += session.waters.sounds().len;
    }
    // The mixer has it, made and not read from a file.
    if (session.audio) |engine| try std.testing.expectEqual(heard > 0, engine.hasMade(water.sound.Kind.step.clip()) or engine.hasMade(water.sound.Kind.splash.clip()));
    const instance = session.waters.instances.get(lake);
    return .{ .heard = heard, .digest = session.stateDigest(), .stirred = instance != null and !instance.?.field.still };
}

test "ripples: a session stirs its water and lets it be heard, and its digest does not know" {
    const lake = components.Water{ .size = .{ 40, 40, 0, 0 }, .wave_height = 0, .clarity = 4 };
    const waded = try walk(lake);
    errdefer std.debug.print("\n[ripples] heard {d} times\n", .{waded.heard});
    try expect(waded.stirred);
    try expect(waded.heard >= 1 and waded.heard <= 5);
    var quiet = lake;
    quiet.ripples = 0;
    const left_alone = try walk(quiet);
    try expect(!left_alone.stirred and left_alone.heard == 0);
    try std.testing.expectEqual(waded.digest, left_alone.digest);
    // The flat water of 1.0 has neither.
    var flat = lake;
    flat.clarity = 0;
    const old = try walk(flat);
    try expect(!old.stirred and old.heard == 0);
    try std.testing.expectEqual(waded.digest, old.digest);
}
