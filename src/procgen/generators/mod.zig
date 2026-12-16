/// Built-in SDF generators shipped with the engine.
///
/// These serve as both useful defaults and reference implementations
/// for building custom generators. Each generator implements the
/// `sdf.Generator` interface and can be passed directly to
/// `VolumetricChunkManager`.
///
/// ## Available Generators
///
/// - `planet`: Spherical terrain with FBM displacement, ridge mountains, and cave carving
/// - `flat_terrain`: Traditional heightmap-style terrain with caves (legacy)
///
/// ## Writing Custom Generators
///
/// Implement a struct with:
/// ```zig
/// pub fn generate(self: *const Self, allocator: Allocator, params: GeneratorParams) !SdfVolume
/// ```
/// Then wrap with `Generator.from(MyType, &instance)`.
/// See `planet.zig` for a complete example.
pub const planet = @import("planet.zig");
pub const flat_terrain = @import("flat_terrain.zig");

pub const PlanetGenerator = planet.PlanetGenerator;
pub const PlanetParams = planet.PlanetParams;
pub const FlatTerrainParams = flat_terrain.SdfParams;
pub const generateFlatTerrain = flat_terrain.generateSdf;
pub const generateSphereSdf = flat_terrain.generateSphereSdf;

test {
    _ = planet;
    _ = flat_terrain;
}
