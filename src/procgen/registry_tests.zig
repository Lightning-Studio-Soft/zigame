//! The registry: one instance per entity, replaced or dropped, with its
//! material fallback (docs/PROCGEN.md).
const std = @import("std");
const registry_mod = @import("registry.zig");
const graph_mod = @import("graph.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "instances are made, found, replaced and dropped; the revision moves each time" {
    var registry = registry_mod.Registry.init(allocator);
    defer registry.deinit();
    const spec = graph_mod.Graph;
    _ = spec;
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    const first = try registry.create(7, graph, .{ .radius = 30, .detail = 2 }, .{}, 1);
    try expectEqual(@as(u64, 7), first.entity);
    try expectEqual(@as(usize, 1), registry.count());
    try expect(registry.get(7) == first);
    try expect(registry.get(8) == null);
    const revision = registry.revision;

    // Replacing hands over a new graph and frees the old instance.
    graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    const second = try registry.create(7, graph, .{ .radius = 30, .detail = 2 }, .{}, 2);
    try expectEqual(@as(usize, 1), registry.count());
    try expectEqual(@as(u64, 2), second.signature);
    try expect(registry.revision != revision);
    const serial = second.serial;

    registry.remove(7);
    try expectEqual(@as(usize, 0), registry.count());
    registry.remove(7);

    graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    const third = try registry.create(9, graph, .{}, .{}, 3);
    // Never the same twice, whatever address it is given.
    try expect(third.serial > serial);
    registry.clear();
    try expectEqual(@as(usize, 0), registry.count());
}

fn make(registry: *registry_mod.Registry, entity: registry_mod.Entity, signature: u64) !*registry_mod.Instance {
    const graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    return registry.create(entity, graph, .{ .radius = 30, .detail = 2 }, .{}, signature);
}

test "what a trial replaced or dropped is back, the very instance, once the trial is undone, and gone once it is kept" {
    var registry = registry_mod.Registry.init(allocator);
    defer registry.deinit();
    const first = try make(&registry, 7, 1);
    const second = try make(&registry, 8, 2);

    try registry.beginTrial();
    _ = try make(&registry, 7, 3);
    _ = try make(&registry, 7, 4);
    registry.remove(8);
    _ = try make(&registry, 8, 5);
    for (20..40) |entity| _ = try make(&registry, @intCast(entity), 6);
    const revision = registry.revision;
    registry.undoTrial();
    try expectEqual(@as(usize, 2), registry.count());
    try expect(registry.get(7) == first and registry.get(8) == second);
    try expect(registry.revision != revision);

    // Over: one replaced now is replaced for good, whoever undoes again.
    _ = try make(&registry, 7, 7);
    registry.undoTrial();
    try expectEqual(@as(u64, 7), registry.get(7).?.signature);

    try registry.beginTrial();
    registry.clear();
    registry.keepTrial();
    registry.undoTrial();
    try expectEqual(@as(usize, 0), registry.count());
    // One that is still open when the registry goes frees what it holds.
    _ = try make(&registry, 9, 8);
    try registry.beginTrial();
    registry.remove(9);
}

test "a biome the graph names no material for falls back to the component's" {
    var registry = registry_mod.Registry.init(allocator);
    defer registry.deinit();
    const graph = try graph_mod.Graph.parse(allocator,
        \\{"surface": "a", "materials": ["gold"], "nodes": [{"name": "a", "kind": "constant", "value": 0}]}
    );
    const instance = try registry.create(1, graph, .{ .detail = 1 }, .{}, 1);
    instance.setFallbackMaterial("ground");
    try std.testing.expectEqualStrings("gold", instance.materialFor(0));
    try std.testing.expectEqualStrings("ground", instance.materialFor(1));
    instance.setEditsPath("assets/world.edits.json");
    try std.testing.expectEqualStrings("assets/world.edits.json", instance.editsPath());
}
