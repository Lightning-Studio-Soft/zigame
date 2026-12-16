//! `Replicated`: its defaults, its four described fields, where it sits among
//! the built-ins, and a scene round trip of a non-default one.
const std = @import("std");
const components = @import("mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const serialization = @import("../scene/serialization.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

test "a Replicated sends Transform and the velocity by default, at a millimetre" {
    const replicated = components.Replicated{};
    try expectEqualStrings("", replicated.getFields());
    try expect(replicated.velocity);
    try expectEqual(@as(f32, 1), replicated.priority);
    try expectEqual(@as(f32, 0.001), replicated.precision);
    // Always relevant unless a radius is given (docs/NETWORKING.md → "Relevance").
    try expectEqual(@as(f32, 0), replicated.relevance);
    try expectEqual(@as(usize, 5), components.replicated_meta.fields.len);
    try expectEqualStrings("Network", components.replicated_meta.category);
    var cut = components.Replicated{};
    cut.setFields("Transform, Rope.length, Transform.position, Variables, MeshRenderer.mesh, RigidBody, Collider.size, ImpactSound.volume");
    try expectEqual(@as(usize, components.replicated_mod.max_fields_len), cut.getFields().len);
}

test "Replicated comes after the physics kit's components" {
    const impact = indexOf("ImpactSound").?;
    try expect(impact < indexOf("Replicated").?);
}

test "a Replicated round-trips through a scene file" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Crate");
    var replicated = components.Replicated{ .velocity = false, .priority = 3, .precision = 0.005 };
    replicated.setFields("Transform.position, Rope.length");
    try world.setComponent(entity, components.Replicated, replicated);
    const json = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(json);
    var loaded = world_mod.World.init(allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(allocator, &loaded, &registry, json);
    const back = loaded.getComponent(entity, components.Replicated).?;
    try expectEqualStrings("Transform.position, Rope.length", back.getFields());
    try expect(!back.velocity);
    try expectEqual(@as(f32, 3), back.priority);
    try expectEqual(@as(f32, 0.005), back.precision);
}

fn indexOf(name: []const u8) ?usize {
    for (components.builtin_metas, 0..) |meta, index| {
        if (std.mem.eql(u8, meta.name, name)) return index;
    }
    return null;
}
