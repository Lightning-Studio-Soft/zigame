//! Physics (Phase 5). Two engines, one seam:
//!
//! - **`jolt_world.JoltWorld`** — 3D, Jolt Physics 5.3.1 through the vendored
//!   `zphysics` binding. The default, and what most projects run.
//! - **`box2d_world.Box2dWorld`** — 2D, Box2D v3.2, for side-view games.
//! - **`PhysicsWorld`** — the seam: one type over either engine, chosen by
//!   `"physics": "3d" | "2d"` in `project.json`. `ops.Session` and the Lua
//!   bindings only ever see this one.
//!
//! Both engines are built from C/C++ source for whatever target Zig is building,
//! like Lua, so this module lives inside the core tree and `zig build test`
//! covers physics without a GPU or a prebuilt library.
//!
//! `docs/PHYSICS.md` is the reference: components, units, the system order
//! inside a tick, collision events, the Lua surface and what is left.
const std = @import("std");

pub const types = @import("types.zig");
pub const jolt_world = @import("jolt_world.zig");
pub const box2d_world = @import("box2d_world.zig");
pub const world = @import("world.zig");
pub const layers = @import("layers.zig");
pub const mesh_shapes = @import("mesh_shapes.zig");
pub const tile_colliders = @import("tile_colliders.zig");
pub const ragdoll = @import("ragdoll.zig");
/// The physics kit (docs/PHYSICS.md -> "The physics kit"): destruction,
/// ropes and impact audio over either engine, one `Kit` per host.
pub const kit = @import("kit.zig");
pub const active_ragdoll = @import("active_ragdoll.zig");
pub const ragdoll_pose = @import("ragdoll_pose.zig");
/// The body of a skinned character (docs/PHYSICS.md -> "A body from a
/// skeleton"): the file, that file on its model, and what fits one to any
/// skeleton.
pub const skeleton_body = @import("skeleton_body.zig");
pub const body_plan = @import("body_plan.zig");
pub const body_fit = @import("body_fit.zig");
pub const body_words = @import("body_words.zig");
/// The bodies a session's characters fall with, and how one that lies gets up.
pub const body_cache = @import("body_cache.zig");
pub const getting_up = @import("getting_up.zig");
/// How a push rocks one that stays on its feet.
pub const ragdoll_rocking = @import("ragdoll_rocking.zig");
/// What a script and the agent do to one.
pub const ragdoll_control = @import("ragdoll_control.zig");
pub const state = @import("state.zig");

/// The simulation the engine talks to, over whichever backend the project picked.
pub const PhysicsWorld = world.PhysicsWorld;
pub const HeightField = world.HeightField;
/// One chunk of voxel ground as a shape, made on any thread.
pub const GroundMesh = world.GroundMesh;
/// Which corners of such a chunk's triangles another chunk goes on from.
pub const ground_border = @import("ground_border.zig");
/// What grows, as shapes a body meets, and the shapes it is made of.
pub const growth = @import("growth.zig");
pub const GrowthForms = world.GrowthForms;
/// Who keeps ground that stands only under what moves.
pub const GroundHook = types.GroundHook;
/// What a query asks of that ground, and a piece of it to put it to.
pub const Question = world.Question;
pub const Piece = world.Piece;
/// What moves in a step, and what of it a step leaves where it is.
pub const Mover = world.Mover;
pub const Held = world.Held;
/// Where a query looks.
pub const Sweep = types.Sweep;
/// A box in the world.
pub const Box = types.Box;
/// Which engine a project runs.
pub const Engine = types.Engine;
/// One contact starting or ending between two entities.
pub const CollisionEvent = types.CollisionEvent;
/// What a ray hit.
pub const RaycastHit = types.RaycastHit;
/// What a spatial query may hit.
pub const QueryFilter = types.QueryFilter;
/// What a character is standing on.
pub const GroundInfo = types.GroundInfo;
/// What wall a character is pressing against.
pub const WallInfo = types.WallInfo;
/// How a body or a character moves at one moment.
pub const Motion = types.Motion;
pub const Push = types.Push;
pub const HeldCharacter = types.HeldCharacter;
/// The most memory a world that can go back may have.
pub const rewind_capacity = world.rewind_capacity;
/// The project's collision layers and the pairs that ignore each other.
pub const LayerMatrix = layers.Matrix;
/// The 3D simulation.
pub const JoltWorld = jolt_world.JoltWorld;
/// The 2D simulation.
pub const Box2dWorld = box2d_world.Box2dWorld;

/// The fixed timestep physics is stepped at, matching `ops.Session.fixed_dt`.
pub const fixed_dt: f32 = 1.0 / 60.0;

test {
    std.testing.refAllDecls(@This());
    _ = @import("physics_tests.zig");
    _ = @import("tile_colliders.zig");
    _ = @import("phase10_tests.zig");
    _ = @import("jolt_glue.zig");
    _ = @import("joints_tests.zig");
    _ = @import("upgrades_tests.zig");
    _ = @import("thin_box_tests.zig");
    _ = @import("water.zig");
    _ = @import("buoyancy_tests.zig");
    _ = @import("crouch_tests.zig");
    _ = @import("vehicle_tests.zig");
    _ = @import("vehicle_layout_tests.zig");
    _ = @import("ragdoll_tests.zig");
    _ = @import("cross_platform_tests.zig");
    _ = @import("reset_tests.zig");
    _ = @import("rewind_tests.zig");
    // Streamed terrain chunks as static mesh bodies (docs/PROCGEN.md).
    _ = @import("static_mesh_tests.zig");
    _ = @import("ground_border.zig");
    _ = @import("growth.zig");
    // A break or a dig of the agent's that is taken back.
    _ = @import("trial_tests.zig");
    // The ground of a height map (docs/PHYSICS.md).
    _ = @import("height_field_tests.zig");
    _ = @import("state.zig");
    _ = @import("active_ragdoll.zig");
    _ = @import("ragdoll_pose.zig");
    _ = @import("skeleton_body.zig");
    _ = @import("body_plan.zig");
    _ = @import("body_fit.zig");
    _ = @import("body_words.zig");
    _ = @import("body_cache.zig");
    _ = @import("getting_up.zig");
    _ = @import("jolt_skeletons.zig");
    _ = @import("ragdoll_rocking.zig");
    _ = @import("jolt_rocking.zig");
    _ = @import("jolt_loose.zig");
    _ = @import("jolt_standing.zig");
    _ = @import("jolt_told.zig");
    _ = @import("ragdoll_control.zig");
    _ = @import("jolt_part_queries.zig");
    _ = @import("kit.zig");
    _ = @import("gate26a_tests.zig");
    _ = @import("limits_tests.zig");
    _ = @import("shift_body_tests.zig");
    _ = @import("moving_platform_tests.zig");
    _ = @import("review_phys_tests.zig");
    _ = @import("counted_heap_tests.zig");
    _ = @import("held_shapes.zig");
}
