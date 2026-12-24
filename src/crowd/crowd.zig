//! **The crowd** (docs/SCALE.md): many units as rows outside
//! the ECS, steered by a flow field, kept apart by a spatial hash, ticked on
//! the deterministic job system (`util/jobs.zig`) — the simulation half of
//! Swarmfall. Core tier: no C, no GPU, so `zig build test` covers all of it.
//!
//! | file | what |
//! | --- | --- |
//! | `units.zig` | the SoA rows: positions, velocities, facing, health, phase, climb, stable ids |
//! | `flow_field.zig` | cost, distance (fast marching) and a continuous direction per cell; rebuilt on change |
//! | `footprint.zig` | a collider's shape on the ground: an obstacle's cells, a target's area, an attackable's reach |
//! | `spatial_hash.zig` | the per-tick counting sort of rows into cells |
//! | `simulation.zig` | one crowd: `Region`, `Settings`, the four-phase `tick`, digest, serialize/restore |
//! | `queries.zig` | units in a sphere, cone, box or along a ray; damage, kill |
//! | `system.zig` | the Session's side table over the World: the `Crowd` component's instances, obstacles from colliders and terrain, targets by tag, the hidden `Handle` the renderer and the debug draw read |
//! | `trial.zig` | every crowd as it was before a chunk of the agent's Lua, which may fail |
//! | `gate25a_tests.zig` | the Phase 25 part 1 gate |
//! | `gate25c_tests.zig` | the Phase 25 gate: two lockstep peers playing Swarmfall at 150 ms / 5 % loss |
const std = @import("std");

pub const units = @import("units.zig");
pub const flow_field = @import("flow_field.zig");
pub const spatial_hash = @import("spatial_hash.zig");
pub const simulation = @import("simulation.zig");
pub const queries = @import("queries.zig");
pub const footprint = @import("footprint.zig");
pub const system = @import("system.zig");
/// The 100,000-unit demo scene the live drive opens.
pub const demo = @import("demo.zig");

pub const Units = units.Units;
pub const FlowField = flow_field.FlowField;
pub const SpatialHash = spatial_hash.SpatialHash;
pub const Simulation = simulation.Simulation;
pub const Region = simulation.Region;
pub const Settings = simulation.Settings;
pub const Stats = simulation.Stats;
pub const Phase = simulation.Phase;
pub const Death = simulation.Death;
pub const Shape = queries.Shape;
pub const Crowds = system.Crowds;
pub const Instance = system.Instance;
pub const Handle = system.Handle;
pub const CrowdStat = system.CrowdStat;

/// Most `crowd_death` trace rows one crowd writes per tick; the rest of a
/// wave's deaths are counted in the last row's `more`.
pub const max_death_rows = system.max_death_rows;

test {
    std.testing.refAllDecls(@This());
    _ = units;
    _ = flow_field;
    _ = spatial_hash;
    _ = simulation;
    _ = queries;
    _ = footprint;
    _ = system;
    _ = demo;
    _ = @import("gate25a_tests.zig");
    _ = @import("gate25c_tests.zig");
    _ = @import("golden_tests.zig");
}
