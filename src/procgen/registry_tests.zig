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

    registry.remove(7);
    try expectEqual(@as(usize, 0), registry.count());
    registry.remove(7);

    graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    _ = try registry.create(9, graph, .{}, .{}, 3);
    registry.clear();
    try expectEqual(@as(usize, 0), registry.count());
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
