//! **Cloth** — real-time XPBD cloth simulation engine for any clothing or fabric
//! (tights, leggings, pants, skirts, dresses, sleeves, capes, banners, and
//! arbitrary glTF/GLB garments) with zero-interpenetration body collision,
//! self-collision, and multi-garment layering.
//!
//! Pure core tier (zero C/GPU dependencies, deterministic, `wasm32-wasi` clean).
pub const math3 = @import("math3.zig");
pub const carry = @import("carry.zig");
pub const garment = @import("garment.zig");
pub const colliders = @import("colliders.zig");
pub const spatial_hash = @import("spatial_hash.zig");
pub const solver = @import("solver.zig");
pub const system = @import("system.zig");

pub const Vec3 = math3.Vec3;
pub const Aabb = math3.Aabb;
pub const Preset = garment.Preset;
pub const PinMode = garment.PinMode;
pub const PresetSpec = garment.PresetSpec;
pub const GarmentTopology = garment.GarmentTopology;
pub const AnalyticalKind = colliders.AnalyticalKind;
pub const AnalyticalCollider = colliders.AnalyticalCollider;
pub const MeshCollider = colliders.MeshCollider;
pub const SimSettings = solver.SimSettings;
pub const Stats = solver.Stats;
pub const Simulation = solver.Simulation;
pub const Cloths = system.Cloths;
pub const Instance = system.Instance;
pub const Handle = system.Handle;
pub const ClothStat = system.ClothStat;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("carry_tests.zig");
    _ = @import("cloth_tests.zig");
    _ = @import("layer_tests.zig");
    _ = @import("review_cloth_tests.zig");
    _ = @import("turn_tests.zig");
}
