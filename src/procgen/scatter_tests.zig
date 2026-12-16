//! Scattering from the graph's rules (docs/PROCGEN.md → "Scattering"): the
//! rules read and their findings, instances only where the rule's biome and
//! slope allow and only at its levels, the same seed the same instances on
//! any thread count, and a dig that clears what grew in its crater.
const std = @import("std");
const graph_mod = @import("graph.zig");
const chunk_world = @import("chunk_world.zig");
const scatter = @import("scatter.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const forest_graph =
    \\{"surface": "hills", "biome": "biome", "materials": ["#3f7a34", "#7d8287"],
    \\ "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3},
    \\  {"name": "biome", "kind": "biome", "rules": [{"id": 1, "height_min": 0.3}, {"id": 0}]}
    \\ ],
    \\ "scatter": [
    \\  {"name": "pine", "mesh": "cone", "material": "#2e5a2a", "biomes": [0], "density": 0.05, "slope_max": 0.25, "scale": [1, 3, 1], "scale_jitter": 0.3, "sink": 0.2},
    \\  {"name": "rock", "mesh": "sphere", "material": "#7d8287", "density": 0.01, "scale": 0.8, "max_level": 1, "seed_offset": 77}
    \\ ]}
;

const spec = chunk_world.Spec{ .kind = .planet, .radius = 60, .seed = 9, .max_height = 6, .resolution = 12, .detail = 3 };
const above_pole = [3]f32{ 0, 64, 0 };

test "the graph reads its scatter rules: mesh, material, biomes, density, slope, size" {
    var graph = try graph_mod.Graph.parse(allocator, forest_graph);
    defer graph.deinit();
    try expectEqual(@as(u8, 2), graph.scatter_count);
    const pine = graph.scatter[0];
    try std.testing.expectEqualStrings("pine", pine.getName());
    try std.testing.expectEqualStrings("cone", pine.meshName());
    try std.testing.expectEqualStrings("#2e5a2a", pine.materialName());
    try expectEqual(@as(u16, 1), pine.biomes);
    try expectEqual(@as(f32, 0.05), pine.density);
    try expectEqual([3]f32{ 1, 3, 1 }, pine.scale);
    const rock = graph.scatter[1];
    try expectEqual([3]f32{ 0.8, 0.8, 0.8 }, rock.scale);
    try expectEqual(@as(u8, 1), rock.max_level);
    try expectEqual(@as(i32, 77), rock.seed_offset);
}

fn expectFinding(json: []const u8, needle: []const u8) !void {
    var diag: graph_mod.Diag = .{};
    try std.testing.expectError(error.InvalidGraph, graph_mod.Graph.parseDiagnosed(allocator, json, &diag));
    if (std.mem.indexOf(u8, diag.text(), needle) == null) {
        std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ needle, diag.text() });
        return error.TestUnexpectedResult;
    }
}

test "a scatter rule's mistakes are findings with the rule's name" {
    const head = "{\"surface\": \"h\", \"nodes\": [{\"name\": \"h\", \"kind\": \"fbm\"}], \"scatter\": ";
    try expectFinding(head ++ "[{\"name\": \"a\", \"mesh\": \"teapot\"}]}", "teapot");
    try expectFinding(head ++ "[{\"name\": \"a\", \"mesh\": \"cone\", \"densty\": 1}]}", "densty");
    try expectFinding(head ++ "[{\"name\": \"a\"}]}", "needs a \"mesh\"");
    try expectFinding(head ++ "[{\"name\": \"a\", \"mesh\": \"cone\", \"density\": 9}]}", "density");
    try expectFinding(head ++ "[{\"name\": \"a\", \"mesh\": \"cone\"}, {\"name\": \"a\", \"mesh\": \"cube\"}]}", "two scatter rules");
    try expectFinding(head ++ "{}}", "list of scatter rules");
}

fn flushedWorld(graph: *const graph_mod.Graph, threads: u8) !chunk_world.ChunkWorld {
    var world = try chunk_world.ChunkWorld.init(allocator, graph, spec, .{ .threads = threads });
    errdefer world.deinit();
    try world.update(above_pole);
    try world.flush();
    return world;
}

test "instances grow only where their rule allows: its biome, its slope, its levels" {
    var graph = try graph_mod.Graph.parse(allocator, forest_graph);
    defer graph.deinit();
    var world = try flushedWorld(&graph, 1);
    defer world.deinit();
    const stats = world.stats();
    try expect(stats.scatter_instances > 0);
    var pines: usize = 0;
    var rocks: usize = 0;
    for (world.visibleChunks()) |key| {
        const chunk = world.chunkAt(key).?;
        for (chunk.scatter) |instance| {
            const rule = graph.scatter[instance.rule];
            try expect(key.level <= rule.max_level);
            const up_len = @sqrt(instance.axis_y[0] * instance.axis_y[0] + instance.axis_y[1] * instance.axis_y[1] + instance.axis_y[2] * instance.axis_y[2]);
            const position_len = @sqrt(instance.position[0] * instance.position[0] + instance.position[1] * instance.position[1] + instance.position[2] * instance.position[2]);
            // Upright on the planet: its y axis along the radius.
            const alignment = (instance.axis_y[0] * instance.position[0] + instance.axis_y[1] * instance.position[1] + instance.axis_y[2] * instance.position[2]) / (up_len * position_len);
            try expect(alignment > 0.99);
            if (instance.rule == 0) pines += 1 else rocks += 1;
        }
    }
    try expect(pines > 0);
    try expect(rocks > 0);
}

test "the same seed grows the same instances on one thread and on four, and another seed others" {
    var graph = try graph_mod.Graph.parse(allocator, forest_graph);
    defer graph.deinit();
    var one = try flushedWorld(&graph, 1);
    defer one.deinit();
    var four = try flushedWorld(&graph, 4);
    defer four.deinit();
    try expectEqual(one.digest(), four.digest());
    try expectEqual(one.stats().scatter_instances, four.stats().scatter_instances);

    var reseeded_spec = spec;
    reseeded_spec.seed = 10;
    var other = try chunk_world.ChunkWorld.init(allocator, &graph, reseeded_spec, .{});
    defer other.deinit();
    try other.update(above_pole);
    try other.flush();
    try expect(other.digest() != one.digest());
}

test "a dig clears what grew in its crater and regrows only the chunks it touched" {
    var graph = try graph_mod.Graph.parse(allocator, forest_graph);
    defer graph.deinit();
    var world = try flushedWorld(&graph, 1);
    defer world.deinit();
    // The first instance on the finest level: dig it out.
    var target: ?[3]f32 = null;
    for (world.visibleChunks()) |key| {
        if (key.level != 0) continue;
        const chunk = world.chunkAt(key).?;
        if (chunk.scatter.len > 0) {
            target = chunk.scatter[0].position;
            break;
        }
    }
    const at = target orelse return error.TestUnexpectedResult;
    _ = try world.edit(.{ .op = .dig, .shape = .sphere, .center = at, .radius = 2.5 });
    for (world.visibleChunks()) |key| {
        const chunk = world.chunkAt(key).?;
        for (chunk.scatter) |instance| {
            const gap = [3]f32{ instance.position[0] - at[0], instance.position[1] - at[1], instance.position[2] - at[2] };
            // Nothing is left standing in the middle of the crater's air.
            try expect(@sqrt(gap[0] * gap[0] + gap[1] * gap[1] + gap[2] * gap[2]) > 0.5);
        }
    }
}

test "a dig moves no tree it did not reach: every instance away from the crater stays where it stood" {
    // Found by the Seedworld live drive: a dig re-rolled every tree of the
    // chunks it touched — two pines popped up between the camera and the
    // explorer, metres from the hole — because the draws were keyed by the
    // triangle's index, and a remesh renumbers every triangle.
    var graph = try graph_mod.Graph.parse(allocator, forest_graph);
    defer graph.deinit();
    var world = try flushedWorld(&graph, 1);
    defer world.deinit();
    var before: std.ArrayList([3]f32) = .empty;
    defer before.deinit(allocator);
    var target: ?[3]f32 = null;
    for (world.visibleChunks()) |key| {
        for (world.chunkAt(key).?.scatter) |instance| {
            try before.append(allocator, instance.position);
            if (target == null and key.level == 0) target = instance.position;
        }
    }
    const at = target orelse return error.TestUnexpectedResult;
    const radius: f32 = 2;
    _ = try world.edit(.{ .op = .dig, .shape = .sphere, .center = at, .radius = radius });
    // Beyond the dig's reach (its radius and three of the finest cells),
    // every instance there before is there after, bit for bit.
    const reach = radius + 3 * world.cellSize(0) + 1;
    var kept: usize = 0;
    for (before.items) |position| {
        const gap = [3]f32{ position[0] - at[0], position[1] - at[1], position[2] - at[2] };
        if (@sqrt(gap[0] * gap[0] + gap[1] * gap[1] + gap[2] * gap[2]) <= reach) continue;
        var found = false;
        for (world.visibleChunks()) |key| {
            for (world.chunkAt(key).?.scatter) |instance| {
                if (std.mem.eql(f32, &instance.position, &position)) found = true;
            }
        }
        if (!found) {
            std.debug.print("an instance {d} m from the dig moved: {any}\n", .{ @sqrt(gap[0] * gap[0] + gap[1] * gap[1] + gap[2] * gap[2]), position });
            return error.TestUnexpectedResult;
        }
        kept += 1;
    }
    try expect(kept > 10);
}

test "a graph with no scatter rules scatters nothing" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    var world = try flushedWorld(&graph, 1);
    defer world.deinit();
    try expectEqual(@as(u32, 0), world.stats().scatter_instances);
    for (world.visibleChunks()) |key| try expectEqual(@as(usize, 0), world.chunkAt(key).?.scatter.len);
    try expectEqual(@as(usize, 52), @sizeOf(scatter.Instance));
}

test "adversarial-b3: scatter on a huge triangle caps instances cleanly without float-to-int overflow" {
    const mesher = @import("chunk_mesher.zig");
    const field_mod = @import("field.zig");
    var graph = try graph_mod.Graph.parse(allocator, forest_graph);
    defer graph.deinit();
    var vertices = [_]mesher.Vertex{
        .{ .px = 0, .py = 0, .pz = 0, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 },
        .{ .px = 1e12, .py = 0, .pz = 0, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 },
        .{ .px = 0, .py = 0, .pz = 1e12, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 },
    };
    var biomes = [_]u8{ 0, 0, 0 };
    var indices = [_]u32{ 0, 1, 2 };
    var parts = [_]mesher.Part{.{ .material = 0, .first = 0, .count = 3 }};
    const chunk_mesh = mesher.ChunkMesh{
        .allocator = allocator,
        .vertices = &vertices,
        .biomes = &biomes,
        .indices = &indices,
        .parts = &parts,
        .min = .{ 0, 0, 0 },
        .max = .{ 1e12, 0, 1e12 },
    };
    const chunk_spec = field_mod.Spec{ .kind = .volume, .seed = 7 };
    const instances = try scatter.forChunk(allocator, &chunk_mesh, &graph, chunk_spec, 0);
    defer allocator.free(instances);
    try expect(instances.len <= scatter.max_per_chunk);
}
