//! Fuzz target: a procedural generator graph (`*.gen.json`,
//! `procgen/graph.zig`) — a project asset driving planets and terrain volumes.
//! What parses is evaluated at flat and spherical sample points (surface,
//! caves, biome) and every material and scatter rule is inspected; chained
//! erosions and malformed graphs must be refused cleanly without hanging.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const graph_mod = @import("../../procgen/graph.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const Graph = graph_mod.Graph;
const Frame = graph_mod.Frame;

/// A procedural terrain/planet generator graph (`procgen/graph.zig`).
pub const target = Target{
    .name = "procgen_graph",
    .format = .json,
    .run = runGraph,
    .dictionary = &.{
        "surface",           "caves",           "biome",           "materials",
        "scatter",           "nodes",           "name",            "kind",
        "constant",          "fbm",             "ridged",          "billow",
        "cellular",          "add",             "multiply",        "min",
        "max",               "blend",           "scale",           "clamp",
        "abs",               "curve",           "warp",            "thermal_erosion",
        "hydraulic_erosion", "value",           "frequency",       "octaves",
        "lacunarity",        "persistence",     "amplitude",       "offset",
        "seed_offset",       "input",           "inputs",          "a",
        "b",                 "mask",            "factor",          "points",
        "talus",             "step",            "strength",        "iterations",
        "threshold",         "max_depth",       "surface_fade",    "temperature",
        "moisture",          "rules",           "id",              "height_min",
        "height_max",        "temperature_min", "temperature_max", "moisture_min",
        "moisture_max",      "mesh",            "material",        "biomes",
        "density",           "slope_max",       "scale_jitter",    "sink",
        "max_level",
    },
};

fn runGraph(allocator: Allocator, input: []const u8) anyerror!void {
    var diag: graph_mod.Diag = .{};
    var graph = try Graph.parseDiagnosed(allocator, input, &diag);
    defer graph.deinit();

    if (graph.surface >= graph.nodes.len) {
        return common.oracle("procgen_graph: surface node index is out of range", input, "");
    }
    const frames = [_]Frame{
        .{ .p = .{ 0, 0, 0 } },
        .{ .p = .{ 12.5, -4.0, 31.25 } },
        .{ .p = .{ 0, 60, 0 }, .t1 = .{ 1, 0, 0 }, .t2 = .{ 0, 0, 1 }, .radius = 60 },
    };
    for (frames, 0..) |frame, index| {
        const seed: i32 = @intCast(index + 7);
        const height = graph.surfaceAt(frame, seed);
        const again = graph.surfaceAt(frame, seed);
        if (@as(u32, @bitCast(height)) != @as(u32, @bitCast(again))) {
            return common.oracle("procgen_graph: surfaceAt is not deterministic", input, "");
        }
        _ = graph.caveAt(frame.p, seed);
        _ = graph.biomeAt(frame, seed, std.math.clamp(height, -1.0, 1.0));
    }
    for (0..graph.material_count) |index| _ = graph.materialName(@intCast(index));
    for (graph.scatter[0..graph.scatter_count]) |*rule| {
        _ = rule.getName();
        _ = rule.meshName();
        _ = rule.materialName();
    }
    _ = graph.caveDepth();
    _ = graph.digest();
}
