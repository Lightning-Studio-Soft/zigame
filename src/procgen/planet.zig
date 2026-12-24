//! **Procedural worlds as components** (Phase 27 part 1, docs/PROCGEN.md):
//! the generator graph, the density field over it, the edit log, the chunk
//! mesher, the streaming chunk world and the per-entity registry — the
//! CPU-only, deterministic half a `Planet` or `TerrainVolume` stands on.
//! Core tier: no C, no GPU, no I/O.
//!
//! - `graph.zig` — the `.gen.json` graph: reader, `check` diagnostics, evaluator.
//! - `field.zig` — a planet or a volume as one density function, biomes, the shell.
//! - `edits.zig` — the ordered edit log (dig, fill, smooth) and its JSON.
//! - `chunk_mesher.zig` — one chunk sampled with an apron and meshed by surface nets.
//! - `chunk_world.zig` — the octree LOD, the cache, the scheduler, the digest.
//! - `registry.zig` — the Session's side table: one instance per entity.
//!
//! The doors are `ops/procgen_ops.zig` (the ops, the CLI, the MCP tools, Lua)
//! and `gpu/world_renderer.zig`'s chunk pass; the gate is `gate27a_tests.zig`.
pub const graph = @import("graph.zig");
pub const field = @import("field.zig");
pub const edits = @import("edits.zig");
pub const mesher = @import("chunk_mesher.zig");
pub const chunk_world = @import("chunk_world.zig");
pub const registry = @import("registry.zig");
pub const floating_origin = @import("floating_origin.zig");
pub const wfc = @import("wfc.zig");
pub const structures = @import("structures.zig");
pub const scatter = @import("scatter.zig");
pub const edit_sync = @import("edit_sync.zig");

pub const Graph = graph.Graph;
pub const Diag = graph.Diag;
pub const Field = field.Field;
pub const Spec = field.Spec;
pub const Kind = field.Kind;
pub const Edit = edits.Edit;
pub const EditLog = edits.EditLog;
pub const ChunkMesh = mesher.ChunkMesh;
pub const ChunkWorld = chunk_world.ChunkWorld;
pub const ChunkKey = chunk_world.ChunkKey;
pub const Options = chunk_world.Options;
pub const Stats = chunk_world.Stats;
pub const Registry = registry.Registry;
pub const Instance = registry.Instance;

/// The graph a component with no `graph` file uses.
pub const default_graph_json = graph.default_json;

test {
    _ = graph;
    _ = field;
    _ = edits;
    _ = mesher;
    _ = chunk_world;
    _ = registry;
    _ = floating_origin;
    _ = wfc;
    _ = structures;
    _ = scatter;
    _ = edit_sync;
    _ = @import("golden_tests.zig");
    _ = @import("gate27_tests.zig");
    _ = @import("gate27a_tests.zig");
    _ = @import("flight_tests.zig");
}
