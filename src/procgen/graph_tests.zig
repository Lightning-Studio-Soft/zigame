//! The generator graph: what the reader accepts and refuses (with the node
//! named), and what the nodes compute (docs/PROCGEN.md → "The generator graph").
const std = @import("std");
const graph_mod = @import("graph.zig");
const noise = @import("noise.zig");

const Graph = graph_mod.Graph;
const Frame = graph_mod.Frame;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

fn parseFailing(json: []const u8) !graph_mod.Diag {
    var diag: graph_mod.Diag = .{};
    try expectError(error.InvalidGraph, Graph.parseDiagnosed(allocator, json, &diag));
    return diag;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "the default graph parses: surface, caves and biome resolved, five materials" {
    var graph = try Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    try expectEqual(@as(usize, 8), graph.nodes.len);
    try expect(graph.surface != graph_mod.none);
    try expect(graph.caves != graph_mod.none);
    try expect(graph.biome != graph_mod.none);
    try std.testing.expectEqualStrings("relief", graph.nodes[graph.surface].getName());
    try expectEqual(@as(u8, 5), graph.material_count);
    try std.testing.expectEqualStrings("#3f7a34", graph.materialName(0).?);
    try expect(graph.materialName(5) == null);
    try expectEqual(@as(f32, 30), graph.caveDepth());
    try expect(graph.digest() != 0);
}

test "the reader refuses an unknown node kind and names the node" {
    const diag = try parseFailing(
        \\{"surface": "a", "nodes": [{"name": "a", "kind": "perlin_ish"}]}
    );
    try std.testing.expectEqualStrings("a", diag.nodeName());
    try expect(contains(diag.text(), "unknown node kind \"perlin_ish\""));
}

test "the reader refuses a reference to a node that is not there" {
    const diag = try parseFailing(
        \\{"surface": "sum", "nodes": [
        \\  {"name": "a", "kind": "fbm"},
        \\  {"name": "sum", "kind": "add", "inputs": ["a", "ghost"]}
        \\]}
    );
    try std.testing.expectEqualStrings("sum", diag.nodeName());
    try expect(contains(diag.text(), "\"ghost\" is not a node"));
}

test "the reader refuses a cycle and names where it closes" {
    const diag = try parseFailing(
        \\{"surface": "a", "nodes": [
        \\  {"name": "a", "kind": "scale", "input": "b"},
        \\  {"name": "b", "kind": "abs", "input": "c"},
        \\  {"name": "c", "kind": "scale", "input": "a"}
        \\]}
    );
    try expect(contains(diag.text(), "a cycle"));
    try expect(diag.nodeName().len == 1);
}

test "the reader refuses a parameter out of range, an unknown parameter and a missing input" {
    const range = try parseFailing(
        \\{"surface": "a", "nodes": [{"name": "a", "kind": "fbm", "octaves": 12}]}
    );
    try std.testing.expectEqualStrings("a", range.nodeName());
    try expect(contains(range.text(), "\"octaves\" is 12"));

    const typo = try parseFailing(
        \\{"surface": "a", "nodes": [{"name": "a", "kind": "fbm", "frequancy": 0.1}]}
    );
    try expect(contains(typo.text(), "no parameter \"frequancy\""));

    const missing = try parseFailing(
        \\{"surface": "a", "nodes": [{"name": "a", "kind": "scale"}]}
    );
    try expect(contains(missing.text(), "needs an \"input\""));

    const no_surface = try parseFailing(
        \\{"nodes": [{"name": "a", "kind": "fbm"}]}
    );
    try expect(contains(no_surface.text(), "names no \"surface\""));
    try expectEqual(@as(usize, 0), no_surface.nodeName().len);

    const not_json = try parseFailing("{ this is not json");
    try expect(contains(not_json.text(), "not valid JSON"));
}

test "an output node (caves, biome) is nobody's input, and surface cannot be one" {
    const as_input = try parseFailing(
        \\{"surface": "s", "nodes": [
        \\  {"name": "c", "kind": "caves"},
        \\  {"name": "s", "kind": "abs", "input": "c"}
        \\]}
    );
    try expect(contains(as_input.text(), "an output"));
    const as_surface = try parseFailing(
        \\{"surface": "b", "nodes": [{"name": "b", "kind": "biome", "rules": [{"id": 0}]}]}
    );
    try expect(contains(as_surface.text(), "cannot be a biome node"));
    const wrong_kind = try parseFailing(
        \\{"surface": "a", "caves": "a", "nodes": [{"name": "a", "kind": "fbm"}]}
    );
    try expect(contains(wrong_kind.text(), "must name a caves node"));
}

test "constant, add, multiply, scale, clamp, abs, blend and curve compute what they say" {
    var graph = try Graph.parse(allocator,
        \\{"surface": "out", "nodes": [
        \\  {"name": "two", "kind": "constant", "value": 2},
        \\  {"name": "three", "kind": "constant", "value": 3},
        \\  {"name": "minus", "kind": "constant", "value": -0.5},
        \\  {"name": "sum", "kind": "add", "inputs": ["two", "three"]},
        \\  {"name": "product", "kind": "multiply", "inputs": ["two", "three"]},
        \\  {"name": "scaled", "kind": "scale", "input": "sum", "factor": 2, "offset": 1},
        \\  {"name": "clamped", "kind": "clamp", "input": "scaled", "min": 0, "max": 4},
        \\  {"name": "absolute", "kind": "abs", "input": "minus"},
        \\  {"name": "mixed", "kind": "blend", "a": "two", "b": "three", "mask": "absolute"},
        \\  {"name": "curved", "kind": "curve", "input": "absolute", "points": [[0, 0], [1, 10]]},
        \\  {"name": "lowest", "kind": "min", "inputs": ["two", "three", "minus"]},
        \\  {"name": "highest", "kind": "max", "inputs": ["two", "three", "minus"]},
        \\  {"name": "out", "kind": "add", "inputs": ["sum", "product"]}
        \\]}
    );
    defer graph.deinit();
    const frame = Frame{ .p = .{ 1, 2, 3 } };
    try expectEqual(@as(f32, 5), graph.evalNode(graph.find("sum").?, frame, 1));
    try expectEqual(@as(f32, 6), graph.evalNode(graph.find("product").?, frame, 1));
    try expectEqual(@as(f32, 11), graph.evalNode(graph.find("scaled").?, frame, 1));
    try expectEqual(@as(f32, 4), graph.evalNode(graph.find("clamped").?, frame, 1));
    try expectEqual(@as(f32, 0.5), graph.evalNode(graph.find("absolute").?, frame, 1));
    try expectEqual(@as(f32, 2.5), graph.evalNode(graph.find("mixed").?, frame, 1));
    try expectEqual(@as(f32, 5), graph.evalNode(graph.find("curved").?, frame, 1));
    try expectEqual(@as(f32, -0.5), graph.evalNode(graph.find("lowest").?, frame, 1));
    try expectEqual(@as(f32, 3), graph.evalNode(graph.find("highest").?, frame, 1));
    try expectEqual(@as(f32, 11), graph.surfaceAt(frame, 1));
}

test "a curve is flat past its ends and linear between points" {
    var graph = try Graph.parse(allocator,
        \\{"surface": "c", "nodes": [
        \\  {"name": "x", "kind": "fbm", "frequency": 0.5},
        \\  {"name": "c", "kind": "curve", "input": "x", "points": [[-1, 0], [0, 0], [0.5, 1], [1, 1]]}
        \\]}
    );
    defer graph.deinit();
    var seen_between = false;
    for (0..200) |step| {
        const frame = Frame{ .p = .{ @as(f32, @floatFromInt(step)) * 0.37, 1.5, -2.25 } };
        const raw = graph.evalNode(graph.find("x").?, frame, 3);
        const curved = graph.evalNode(graph.find("c").?, frame, 3);
        try expect(curved >= 0 and curved <= 1);
        if (raw <= 0) try expectEqual(@as(f32, 0), curved);
        if (raw >= 0.5) try expectEqual(@as(f32, 1), curved);
        if (raw > 0 and raw < 0.5) {
            try std.testing.expectApproxEqAbs(raw * 2, curved, 1e-5);
            seen_between = true;
        }
    }
    try expect(seen_between);
}

test "the same graph, seed and point give the same bits; another seed differs" {
    var graph = try Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const frame = Frame{ .p = .{ 12.5, 40.25, -7.75 }, .radius = 60 };
    const first = graph.surfaceAt(frame, 7);
    const second = graph.surfaceAt(frame, 7);
    try expectEqual(@as(u32, @bitCast(first)), @as(u32, @bitCast(second)));
    try expect(graph.surfaceAt(frame, 8) != first);
    try expect(std.math.isFinite(first));
    try expect(graph.caveAt(.{ 1, 2, 3 }, 7) != null);
    const biome = graph.biomeAt(frame, 7, -0.5);
    try expectEqual(@as(u8, 4), biome);
    try expectEqual(@as(u8, 3), graph.biomeAt(frame, 7, 0.9));
}

test "thermal erosion lowers a peak and raises a pit; hydraulic pulls a slope towards its neighbours" {
    var graph = try Graph.parse(allocator,
        \\{"surface": "raw", "nodes": [
        \\  {"name": "raw", "kind": "fbm", "frequency": 0.2, "octaves": 2},
        \\  {"name": "thermal", "kind": "thermal_erosion", "input": "raw", "talus": 0.0, "step": 1, "strength": 1, "iterations": 1},
        \\  {"name": "twice", "kind": "thermal_erosion", "input": "raw", "talus": 0.0, "step": 1, "strength": 1, "iterations": 2},
        \\  {"name": "hydraulic", "kind": "hydraulic_erosion", "input": "raw", "talus": 0.01, "step": 1, "strength": 1}
        \\]}
    );
    defer graph.deinit();
    const raw = graph.find("raw").?;
    const thermal = graph.find("thermal").?;
    const twice = graph.find("twice").?;
    const hydraulic = graph.find("hydraulic").?;
    var peaks: u32 = 0;
    var pits: u32 = 0;
    for (0..40) |xi| {
        for (0..40) |zi| {
            const frame = Frame{ .p = .{ @as(f32, @floatFromInt(xi)) * 0.9, 0, @as(f32, @floatFromInt(zi)) * 0.9 } };
            const here = graph.evalNode(raw, frame, 5);
            var mean: f32 = 0;
            var highest_neighbour: f32 = -10;
            var lowest_neighbour: f32 = 10;
            const offsets = [4][2]f32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
            for (offsets) |offset| {
                const there = graph.evalNode(raw, frame.shifted(offset[0], offset[1]), 5);
                mean += there * 0.25;
                highest_neighbour = @max(highest_neighbour, there);
                lowest_neighbour = @min(lowest_neighbour, there);
            }
            const eroded = graph.evalNode(thermal, frame, 5);
            // With talus 0 and strength 1 one pass is exactly the neighbours' mean.
            try std.testing.expectApproxEqAbs(mean, eroded, 1e-4);
            if (here > highest_neighbour) {
                try expect(eroded < here);
                peaks += 1;
            }
            if (here < lowest_neighbour) {
                try expect(eroded > here);
                pits += 1;
            }
            // A second pass is a mean of means: smoother still, and finite.
            try expect(std.math.isFinite(graph.evalNode(twice, frame, 5)));
            // Hydraulic: between the point and its neighbours' mean.
            const carved = graph.evalNode(hydraulic, frame, 5);
            try expect(carved >= @min(here, mean) - 1e-5 and carved <= @max(here, mean) + 1e-5);
        }
    }
    try expect(peaks > 0 and pits > 0);
}

test "a domain warp moves the sample and stays bounded; cellular and billow span about -1..1" {
    var graph = try Graph.parse(allocator,
        \\{"surface": "warped", "nodes": [
        \\  {"name": "base", "kind": "fbm", "frequency": 0.3, "octaves": 3},
        \\  {"name": "warped", "kind": "warp", "input": "base", "frequency": 0.1, "amplitude": 4, "seed_offset": 77},
        \\  {"name": "cells", "kind": "cellular", "frequency": 0.4},
        \\  {"name": "puffs", "kind": "billow", "frequency": 0.3, "octaves": 3}
        \\]}
    );
    defer graph.deinit();
    var differs: u32 = 0;
    for (0..100) |step| {
        const frame = Frame{ .p = .{ @as(f32, @floatFromInt(step)) * 1.1, 2, 3 } };
        const base = graph.evalNode(graph.find("base").?, frame, 2);
        const warped = graph.evalNode(graph.find("warped").?, frame, 2);
        if (warped != base) differs += 1;
        try expect(warped >= -1.01 and warped <= 1.01);
        const cells = graph.evalNode(graph.find("cells").?, frame, 2);
        try expect(cells >= -1.0 and cells <= 1.0);
        const puffs = graph.evalNode(graph.find("puffs").?, frame, 2);
        try expect(puffs >= -1.01 and puffs <= 1.01);
    }
    try expect(differs > 90);
}

test "a shifted frame on a sphere is put back on the sphere" {
    const frame = Frame{ .p = .{ 0, 60, 0 }, .t1 = .{ 1, 0, 0 }, .t2 = .{ 0, 0, 1 }, .radius = 60 };
    const moved = frame.shifted(10, -5);
    const len = @sqrt(moved.p[0] * moved.p[0] + moved.p[1] * moved.p[1] + moved.p[2] * moved.p[2]);
    try std.testing.expectApproxEqAbs(@as(f32, 60), len, 1e-3);
    try expect(moved.p[0] > 0 and moved.p[2] < 0);
    const flat = (Frame{ .p = .{ 0, 0, 0 } }).shifted(10, -5);
    try expectEqual(@as(f32, 10), flat.p[0]);
    try expectEqual(@as(f32, -5), flat.p[2]);
}

test "billow and cellular noise are deterministic and finite over a volume" {
    var previous: f32 = 0;
    var changed = false;
    for (0..64) |step| {
        const x = @as(f32, @floatFromInt(step)) * 0.73;
        const billow = noise.billow3d(11, x, 0.5, -0.25, 3, 2, 0.5);
        const cells = noise.cellular3d(11, x, 0.5, -0.25);
        try expectEqual(@as(u32, @bitCast(billow)), @as(u32, @bitCast(noise.billow3d(11, x, 0.5, -0.25, 3, 2, 0.5))));
        try expectEqual(@as(u32, @bitCast(cells)), @as(u32, @bitCast(noise.cellular3d(11, x, 0.5, -0.25))));
        try expect(std.math.isFinite(billow) and std.math.isFinite(cells));
        if (step > 0 and cells != previous) changed = true;
        previous = cells;
    }
    try expect(changed);
}

test "chained erosion is refused before it can hang a sample: 25^N evaluations from a 2 KB file" {
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(allocator);
    try json.appendSlice(allocator, "{\"surface\": \"e14\", \"nodes\": [{\"name\": \"base\", \"kind\": \"fbm\"}");
    var index: usize = 0;
    while (index < 15) : (index += 1) {
        var buffer: [160]u8 = undefined;
        const input_name = if (index == 0) "base" else try std.fmt.bufPrint(buffer[100..], "e{d}", .{index - 1});
        try json.appendSlice(allocator, try std.fmt.bufPrint(buffer[0..100], ",{{\"name\": \"e{d}\", \"kind\": \"thermal_erosion\", \"input\": \"{s}\", \"iterations\": 2}}", .{ index, input_name }));
    }
    try json.appendSlice(allocator, "]}");
    const diag = try parseFailing(json.items);
    try expect(contains(diag.text(), "erosion chained on erosion"));

    // One erosion node of the most iterations still reads.
    var one = try Graph.parse(allocator,
        \\{"surface": "e", "nodes": [{"name": "base", "kind": "fbm"},
        \\  {"name": "e", "kind": "thermal_erosion", "input": "base", "iterations": 2}]}
    );
    one.deinit();
}
