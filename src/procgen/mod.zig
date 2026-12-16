/// Procedural generation — composable SDF framework, noise, meshing, and chunk systems.
///
/// ## Module Structure
///
/// - `sdf`: Core SDF framework (Volume, Shape, CSG, Modifier, Node, Scene, Generator interface)
/// - `generators`: Built-in generator implementations (planet, flat terrain)
/// - `meshing`: Volume-to-mesh algorithms (Surface Nets)
/// - `chunk`: Spatial management and LOD (octree, volumetric chunk manager, heightmap chunks)
/// - `noise`: Noise primitives (Perlin, FBM, Ridge — used by generators)
/// - `terrain`: Legacy heightmap terrain generation
///
/// ## Extension Points
///
/// Custom generators implement a struct with:
/// ```zig
/// pub fn generate(self: *const Self, allocator: Allocator, params: GeneratorParams) !SdfVolume
/// ```
/// Then wrap via `sdf.Generator.from(MyType, &instance)` and pass to `chunk.VolumetricConfig`.

// Core framework
pub const sdf = @import("sdf/mod.zig");

// Built-in generators
pub const generators = @import("generators/mod.zig");

// Meshing algorithms
pub const meshing = @import("meshing/mod.zig");

// Chunk management and LOD
pub const chunk = @import("chunk/mod.zig");

// Utilities (used across all subsystems)
pub const noise = @import("noise.zig");
pub const terrain = @import("terrain.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
