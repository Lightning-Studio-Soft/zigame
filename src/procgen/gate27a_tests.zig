//! **Phase 27, part 1, as a headless scenario** (docs/PROCGEN.md): a planet from a seed, on the CPU, through
//! the `ChunkWorld` every door (the `Planet` component, the ops, the CLI, the
//! MCP tools and Lua) drives.
//!
//! 1. The chunk digest is identical across two runs and two thread counts —
//!    generation is a pure function of (seed, graph, chunk key, edits) and the
//!    scheduler only decides WHEN a chunk is built, never WHAT.
//! 2. A dig remeshes only the chunks it touches, and a 2 m sphere remeshes
//!    within 16 ms in a release build (printed always; asserted in release on a
//!    trusted clock).
//! 3. Seed + the edit log replayed in a fresh world gives the same digest as
//!    the world the edit was made in — a remesh is a fresh generation.
//! 4. A camera walked from orbit (5 radii out) to the surface streams the
//!    octree LOD with no chunk-generation stall over 33 ms on any frame
//!    (headless timing; asserted as above), and lands on the same chunks a
//!    fresh world at the final camera generates.
//!
//! The live half — a planet in the editor, captured from orbit, from the
//! surface and at a dug crater — confirms real DPI and GPU and records
//! captures; every finding it makes becomes a test here.
const std = @import("std");
const builtin = @import("builtin");
const planet = @import("planet.zig");
const bench = @import("../harness/bench.zig");

const ChunkWorld = planet.ChunkWorld;
const Graph = planet.Graph;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A small planet: enough chunks to stream through four levels, few enough
/// that a Debug build runs it in seconds.
const spec = planet.Spec{
    .kind = .planet,
    .radius = 60,
    .seed = 7,
    .max_height = 6,
    .resolution = 12,
    .detail = 3,
    .lod_distance = 1.5,
};

/// The timing lines are held only in a release build on a clock
/// `bench.clockVerdict` trusts (not in CI, not beside another build); they
/// are printed everywhere.
fn timingAsserted() bool {
    return builtin.mode != .debug and bench.clockVerdict().trusted;
}

fn orbit(radius_fraction: f32) [3]f32 {
    return .{ 0, spec.radius * radius_fraction, 0 };
}

/// Nanoseconds on the one monotonic clock this toolchain has.
fn nowNs() i96 {
    return std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
}

/// Every world in this file is timed on the test's clock.
const timed = planet.Options{ .io = std.testing.io };

test "gate 27a: the same seed makes the same chunks in two runs and on two thread counts" {
    var graph = try Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();

    var first = try ChunkWorld.init(allocator, &graph, spec, .{ .threads = 1, .io = std.testing.io });
    defer first.deinit();
    var second = try ChunkWorld.init(allocator, &graph, spec, .{ .threads = 4, .io = std.testing.io });
    defer second.deinit();

    const camera = orbit(1.05);
    try first.update(camera);
    try first.flush();
    try second.update(camera);
    try second.flush();

    const stats = first.stats();
    try expect(stats.visible > 0);
    try expect(stats.triangles > 0);
    try expect(stats.pending == 0);
    try expectEqual(first.digest(), second.digest());
    try expect(first.digest() != 0);

    // Another seed is another planet.
    var other_spec = spec;
    other_spec.seed = 8;
    var third = try ChunkWorld.init(allocator, &graph, other_spec, timed);
    defer third.deinit();
    try third.update(camera);
    try third.flush();
    try expect(third.digest() != first.digest());
}

test "gate 27a: a dig remeshes only the chunks it touches, within 16 ms for a 2 m sphere in release" {
    var graph = try Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, spec, timed);
    defer world.deinit();

    const camera = orbit(1.05);
    try world.update(camera);
    try world.flush();
    const before = world.stats();
    const digest_before = world.digest();

    const surface = world.surfacePoint(.{ 0, 1, 0 });
    const result = try world.edit(.{ .op = .dig, .shape = .sphere, .center = surface, .radius = 2 });
    std.debug.print("gate 27a: dig of a 2 m sphere remeshed {d} chunk(s) in {d:.2} ms\n", .{ result.chunks, @as(f64, @floatFromInt(result.ns)) / 1e6 });
    try expect(result.chunks >= 1);
    // A 2 m sphere at the finest level (a 60 m planet, 3 levels, 12 cells a
    // chunk: 15 m chunks) touches at most the eight chunks around a corner.
    try expect(result.chunks <= 8);
    const after = world.stats();
    try expectEqual(before.visible, after.visible);
    try expectEqual(before.chunk_builds + result.chunks, after.chunk_builds);
    try expect(world.digest() != digest_before);
    try expectEqual(@as(u32, 1), after.edits);
    if (timingAsserted()) try expect(result.ns < 16 * std.time.ns_per_ms);

    // The crater is there: the density at the dig's centre is air now.
    try expect(world.density(surface) > 0);
}

test "gate 27a: seed + the edit log replayed gives the same digest" {
    var graph = try Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();
    var original = try ChunkWorld.init(allocator, &graph, spec, timed);
    defer original.deinit();

    const camera = orbit(1.05);
    try original.update(camera);
    try original.flush();
    const surface = original.surfacePoint(.{ 0, 1, 0 });
    _ = try original.edit(.{ .op = .dig, .shape = .sphere, .center = surface, .radius = 2 });
    _ = try original.edit(.{ .op = .fill, .shape = .box, .center = .{ surface[0] + 4, surface[1], surface[2] }, .half_extents = .{ 1, 1, 1 } });
    _ = try original.edit(.{ .op = .smooth, .shape = .sphere, .center = surface, .radius = 3 });

    const log_json = try original.edits.toJson(allocator);
    defer allocator.free(log_json);

    var replayed = try ChunkWorld.init(allocator, &graph, spec, timed);
    defer replayed.deinit();
    try replayed.edits.loadJson(log_json);
    try expectEqual(@as(usize, 3), replayed.edits.items.items.len);
    try replayed.update(camera);
    try replayed.flush();
    try expectEqual(original.digest(), replayed.digest());

    // The log round-trips byte for byte.
    const again = try replayed.edits.toJson(allocator);
    defer allocator.free(again);
    try std.testing.expectEqualStrings(log_json, again);
}

test "gate 27a: orbit to surface streams LOD with no generation stall over 33 ms on a frame" {
    var graph = try Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();
    var world = try ChunkWorld.init(allocator, &graph, spec, .{ .frame_budget_ms = 8, .io = std.testing.io });
    defer world.deinit();

    const frames: usize = 120;
    var worst_ns: u64 = 0;
    var generated_frames: usize = 0;
    var camera: [3]f32 = orbit(5);
    for (0..frames) |frame| {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(frames - 1));
        // 5 radii out down to 2 m above the nominal surface.
        const height = spec.radius * 5 * (1 - t) + (spec.radius + 2) * t;
        camera = .{ 0, height, 0 };
        const started = nowNs();
        try world.update(camera);
        const ns: u64 = @intCast(@max(nowNs() - started, 0));
        worst_ns = @max(worst_ns, ns);
        if (world.stats().builds_this_update > 0) generated_frames += 1;
        // Something is always drawable once the first chunks landed.
        if (frame > 2) try expect(world.stats().visible > 0);
    }
    std.debug.print("gate 27a: orbit -> surface over {d} frames: worst update {d:.2} ms, chunks built on {d} frames, {d} visible at the end\n", .{
        frames, @as(f64, @floatFromInt(worst_ns)) / 1e6, generated_frames, world.stats().visible,
    });
    try expect(generated_frames > 1);
    if (timingAsserted()) try expect(worst_ns < 33 * std.time.ns_per_ms);

    // Near the surface the finest level is in use, and a coarse one still
    // covers the far side.
    try world.flush();
    const stats = world.stats();
    try expect(stats.per_level[0] > 0);
    var coarse: u32 = 0;
    for (stats.per_level[1..]) |count| coarse += count;
    try expect(coarse > 0);

    // Streaming ends where a fresh world at the same camera begins.
    var fresh = try ChunkWorld.init(allocator, &graph, spec, timed);
    defer fresh.deinit();
    try fresh.update(camera);
    try fresh.flush();
    try expectEqual(fresh.digest(), world.digest());
}
