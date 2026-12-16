//! **The same seed makes the same planet natively and in the browser** (docs/PROCGEN.md → "Determinism"): Seedworld's planet — its streamed chunks
//! at a fixed camera, the scatter on them and the ruins placed by rule —
//! hashed to ONE number and pinned here. `zig build test` holds the native
//! build to it; `zig build web-test` compiles this file for wasm32-wasi and
//! holds the browser's build to the same number (build.zig →
//! `web_test_filters`), which is what "the same bits on every target" means.
//!
//! The spec and the files are the ones the Seedworld example ships
//! (`src/templates/seedworld/`); the example's own gate
//! (`gate27_tests.zig`) checks its scene still names this spec, so the
//! number cannot drift from the game.
const std = @import("std");
// The files themselves, not `planet.zig`: this test is compiled for
// wasm32-wasi too, and the gates `planet.zig` pulls in are native-only.
const graph_mod = @import("graph.zig");
const chunk_world = @import("chunk_world.zig");
const wfc = @import("wfc.zig");

/// The generator graph and the ruins Seedworld ships.
pub const seedworld_graph = @embedFile("../templates/seedworld/assets/seedworld.gen.json");
pub const seedworld_ruins = @embedFile("../templates/seedworld/assets/ruins.wfc.json");

/// Seedworld's `Planet` as its scene sets it.
pub const seedworld_spec = chunk_world.Spec{
    .kind = .planet,
    .radius = 240,
    .seed = 2718,
    .max_height = 20,
    .resolution = 12,
    .detail = 6,
    .lod_distance = 1.5,
};

/// Where the pinned view is taken from: just above the north pole.
pub const golden_camera = [3]f32{ 0, 262, 0 };

/// The planet as one number — measured natively (x86-64, Windows) and held
/// by the wasm32-wasi build under Node.
pub const golden_world_digest: u64 = 0x5e41516c04f244b6;

/// Build Seedworld's planet at the golden camera and hash it.
pub fn seedworldDigest(allocator: std.mem.Allocator) !u64 {
    var graph = try graph_mod.Graph.parse(allocator, seedworld_graph);
    defer graph.deinit();
    const tileset = try wfc.TileSet.parse(seedworld_ruins, allocator);
    var world = try chunk_world.ChunkWorld.init(allocator, &graph, seedworld_spec, .{});
    defer world.deinit();
    try world.placeStructures(&tileset);
    try world.update(golden_camera);
    try world.flush();
    return world.worldDigest();
}

test "Seedworld's planet lands on the golden digest on every target" {
    const digest = try seedworldDigest(std.testing.allocator);
    if (digest != golden_world_digest) std.debug.print("Seedworld's world digest: 0x{x:0>16}\n", .{digest});
    try std.testing.expectEqual(golden_world_digest, digest);
}
