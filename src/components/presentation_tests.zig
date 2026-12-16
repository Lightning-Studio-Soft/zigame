//! The presentation tick as numbers: a flash fades at its decay and stops at
//! 0, impact frames count down and stop at 0, and a world with neither is
//! left alone (no write, no revision bump).
const std = @import("std");
const components = @import("mod.zig");
const presentation = @import("presentation.zig");
const World = @import("../ecs/world.zig").World;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

test "a hit flash loses decay per second and never goes below zero" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Crate");
    try world.setComponent(entity, components.HitFlash, .{ .strength = 1.0, .decay = 4.0 });
    presentation.tick(&world, 0.1);
    try expectApproxEqAbs(@as(f32, 0.6), world.getComponent(entity, components.HitFlash).?.strength, 1e-5);
    presentation.tick(&world, 0.1);
    try expectApproxEqAbs(@as(f32, 0.2), world.getComponent(entity, components.HitFlash).?.strength, 1e-5);
    presentation.tick(&world, 0.1);
    try expectEqual(@as(f32, 0.0), world.getComponent(entity, components.HitFlash).?.strength);
    presentation.tick(&world, 1.0);
    try expectEqual(@as(f32, 0.0), world.getComponent(entity, components.HitFlash).?.strength);
}

test "a hit flash's radiance is its colour times its strength, and nothing at rest" {
    var flash = components.HitFlash{ .color = .{ 1, 0.5, 0, 1 }, .strength = 2.0 };
    const lit = flash.radiance();
    try expectApproxEqAbs(@as(f32, 2.0), lit[0], 1e-6);
    try expectApproxEqAbs(@as(f32, 1.0), lit[1], 1e-6);
    try expectApproxEqAbs(@as(f32, 0.0), lit[2], 1e-6);
    flash.strength = 0;
    const dark = flash.radiance();
    try expectEqual(@as(f32, 0.0), dark[0] + dark[1] + dark[2]);
    // A NaN strength is no flash, not a NaN pixel.
    flash.strength = std.math.nan(f32);
    try expectEqual(@as(f32, 0.0), flash.radiance()[0]);
    flash.tick(0.1);
    try expectEqual(@as(f32, 0.0), flash.strength);
}

test "impact frames count down one per tick and stop at zero" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.PostProcess, .{ .impact_frames = 3 });
    presentation.tick(&world, 1.0 / 60.0);
    try expectEqual(@as(i32, 2), world.getComponent(camera, components.PostProcess).?.impact_frames);
    presentation.tick(&world, 1.0 / 60.0);
    presentation.tick(&world, 1.0 / 60.0);
    try expectEqual(@as(i32, 0), world.getComponent(camera, components.PostProcess).?.impact_frames);
    presentation.tick(&world, 1.0 / 60.0);
    try expectEqual(@as(i32, 0), world.getComponent(camera, components.PostProcess).?.impact_frames);
}

test "a world with nothing to advance is not written to" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.PostProcess, .{});
    const before = world.write_revision;
    presentation.tick(&world, 1.0 / 60.0);
    try expectEqual(before, world.write_revision);
}
