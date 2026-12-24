//! `harness/street_scene.zig`: the street is as many objects as it was asked
//! for, it loads, and nearly all of it is behind a wall.
const std = @import("std");
const street_scene = @import("street_scene.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const footprint = @import("../scene/footprint.zig");
const math = @import("../math/vec.zig");
const serialization = @import("../scene/serialization.zig");
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the street holds the objects it was asked for, loads, and is the same every time" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const spec = street_scene.Spec{ .objects = 2_300 };
    const json = try street_scene.sceneJson(allocator, spec);
    defer allocator.free(json);
    const again = try street_scene.sceneJson(allocator, spec);
    defer allocator.free(again);
    try std.testing.expectEqualStrings(json, again);

    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try serialization.worldFromJson(allocator, &world, &registry, json);
    try expectEqual(street_scene.entityCount(spec), @as(u32, @intCast(world.entityCount())));
    try expectEqual(2_301, world.entitiesWith(components.MeshRenderer).len);
    try expectEqual(1, world.entitiesWith(components.CameraComponent).len);
    const camera = world.entitiesWith(components.ScriptComponent)[0];
    try std.testing.expectEqualStrings(street_scene.script_path, world.getComponent(camera, components.ScriptComponent).?.getPath());
}

test "the town is the street with a turning sun, forty lamps and a crowd" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    for ([_]bool{ true, false }) |walks| {
        const spec = street_scene.Spec{ .objects = 300, .town = .{ .walks = walks } };
        const json = try street_scene.sceneJson(allocator, spec);
        defer allocator.free(json);
        var world = world_mod.World.init(allocator);
        defer world.deinit();
        try serialization.worldFromJson(allocator, &world, &registry, json);
        try expectEqual(street_scene.entityCount(spec), @as(u32, @intCast(world.entityCount())));
        try expectEqual(41, world.entitiesWith(components.LightComponent).len);
        try expectEqual(1, world.entitiesWith(components.Crowd).len);
        // The sun's, and the walking camera's.
        try expectEqual(@as(usize, if (walks) 2 else 1), world.entitiesWith(components.ScriptComponent).len);
    }
}

test "the ground lies under every house of the street and under the camera" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const json = try street_scene.sceneJson(allocator, .{ .objects = 6_000 });
    defer allocator.free(json);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try serialization.worldFromJson(allocator, &world, &registry, json);
    const ground = for (world.entitiesWith(components.MeshRenderer)) |entity| {
        if (std.mem.eql(u8, world.getComponent(entity, components.MeshRenderer).?.getMesh(), "plane")) break entity;
    } else return error.NoGround;
    const lies = world.getComponent(ground, Transform).?;
    const half = footprint.primitiveHalfExtent("plane").? * lies.scale;
    for ([_][]const world_mod.Entity{ world.entitiesWith(components.MeshRenderer), world.entitiesWith(components.CameraComponent) }) |standing| {
        for (standing) |entity| {
            if (entity == ground) continue;
            const stands = world.getComponent(entity, Transform).?;
            const beyond: [4]f32 = @abs(stands.position - lies.position) + stands.scale / @as(math.Vec, @splat(2)) - half;
            try expect(beyond[0] <= 0 and beyond[2] <= 0);
        }
    }
}

test "every thing of the street stands between the walls of its house" {
    for (0..100_000) |index| {
        const item = street_scene.object(@intCast(index));
        if (index % street_scene.per_house < 5) continue;
        const house: u32 = @intCast(index / street_scene.per_house * street_scene.per_house);
        const half = @max(item.scale[0], item.scale[2]);
        const west = street_scene.object(house);
        const east = street_scene.object(house + 1);
        const north = street_scene.object(house + 2);
        const south = street_scene.object(house + 3);
        const roof = street_scene.object(house + 4);
        try expect(item.position[0] - half > west.position[0] and item.position[0] + half < east.position[0]);
        try expect(item.position[2] - half > north.position[2] and item.position[2] + half < south.position[2]);
        try expect(item.position[1] + item.scale[1] < roof.position[1]);
        // And no house stands in the street.
        try expect(@abs(west.position[0]) > 4.9 and @abs(east.position[0]) > 4.9);
    }
}

test "the street is written into a project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const bytes = try street_scene.writeProject(std.testing.io, allocator, root, .{ .objects = 100 });
    const scene = try tmp.dir.readFileAlloc(std.testing.io, street_scene.scene_path, allocator, .limited(1 << 20));
    defer allocator.free(scene);
    const script = try tmp.dir.readFileAlloc(std.testing.io, street_scene.script_path, allocator, .limited(1 << 16));
    defer allocator.free(script);
    try expectEqual(bytes, scene.len + script.len);
}
