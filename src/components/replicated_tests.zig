//! `Replicated`: its defaults, its nine described fields, where it sits among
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
    // Told to everyone, everywhere, with every snapshot, unless it says
    // otherwise (docs/NETWORKING.md → "Who is told").
    try expectEqual(@as(f32, 0), replicated.relevance);
    try expectEqual(components.Audience.everyone, replicated.audience);
    try expect(!replicated.sight and !replicated.always);
    try expectEqual(@as(f32, 0), replicated.rate);
    try expectEqual(@as(usize, 9), components.replicated_meta.fields.len);
    try expectEqualStrings("Network", components.replicated_meta.category);
    var cut = components.Replicated{};
    cut.setFields("Transform, Rope.length, Transform.position, Variables, MeshRenderer.mesh, RigidBody, Collider.size, ImpactSound.volume");
    try expectEqual(@as(usize, components.replicated_mod.max_fields_len), cut.getFields().len);
}

test "a Replicated says whether a field is sent, by its own name or by its whole component's" {
    var replicated = components.Replicated{};
    try expect(replicated.sends("Transform", "position") and replicated.sends("Transform", ""));
    try expect(!replicated.sends("Health", "current"));
    replicated.setFields(" Health.current , Variables,Rope.length");
    try expect(!replicated.sends("Transform", "position"));
    try expect(replicated.sends("Health", "current") and replicated.sends("Health", ""));
    try expect(!replicated.sends("Health", "max"));
    try expect(replicated.sends("Variables", "variables") and replicated.sends("Variables", ""));
    try expect(!replicated.sends("Variable", "") and !replicated.sends("Rope", "len"));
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
    const guard = try world.createNamedEntity("Guard");
    try world.setComponent(guard, components.Replicated, .{ .audience = .party, .sight = true, .always = true, .rate = 10 });
    const doll = try world.createNamedEntity("Doll");
    try world.setComponent(doll, components.Replicated, .{ .audience = .parts });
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
    try expectEqual(components.Audience.everyone, back.audience);
    const guarded = loaded.getComponent(guard, components.Replicated).?;
    try expectEqual(components.Audience.party, guarded.audience);
    try expect(guarded.sight and guarded.always);
    try expectEqual(@as(f32, 10), guarded.rate);
    try expectEqual(components.Audience.parts, loaded.getComponent(doll, components.Replicated).?.audience);
}

test "a Replicated that says nothing of who is told is written as it was before it could" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Crate");
    try world.setComponent(entity, components.Replicated, .{ .relevance = 40 });
    const json = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(json);
    for ([_][]const u8{ "audience", "sight", "always", "rate" }) |name| {
        var quoted: [32]u8 = undefined;
        try expect(std.mem.indexOf(u8, json, try std.fmt.bufPrint(&quoted, "\"{s}\"", .{name})) == null);
    }
    try expect(std.mem.indexOf(u8, json, "\"relevance\"") != null);
}

fn indexOf(name: []const u8) ?usize {
    for (components.builtin_metas, 0..) |meta, index| {
        if (std.mem.eql(u8, meta.name, name)) return index;
    }
    return null;
}

test "a Replicated says how much of a component it sends" {
    var replicated = components.Replicated{};
    try expectEqual(.all, replicated.howMuchOf("Transform"));
    try expectEqual(.nothing, replicated.howMuchOf("Ragdoll"));
    replicated.setFields("Animator, Ragdoll.state , RopeEnd");
    try expectEqual(.all, replicated.howMuchOf("Animator"));
    try expectEqual(.some, replicated.howMuchOf("Ragdoll"));
    try expectEqual(.nothing, replicated.howMuchOf("Rope"));
    try expectEqual(.nothing, replicated.howMuchOf("Transform"));
    replicated.setFields("Ragdoll.state,Ragdoll");
    try expectEqual(.all, replicated.howMuchOf("Ragdoll"));
}
