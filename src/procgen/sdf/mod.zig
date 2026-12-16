/// SDF — Composable signed distance field framework.
///
/// This is the engine's core SDF system. It provides:
/// - `SdfVolume`: 3D grid of distance values (the output format for any generator)
/// - `Shape`: Composable distance primitives (sphere, box, cylinder, torus, capsule, plane)
/// - `CsgOp`: CSG operations (union, subtract, intersect, smooth variants)
/// - `Modifier`: Domain/range modifiers (noise displacement, twist, repeat, scale, round, shell)
/// - `SdfNode`: Scene graph tree node — compose shapes + operations + modifiers at runtime
/// - `SdfScene`: Evaluates a node tree into an SdfVolume
/// - `Generator`: Trait interface for plugging custom generators into the chunk system
///
/// ## Extending (Custom Generators)
///
/// Implement any struct with a `generate` method matching this signature:
/// ```zig
/// pub fn generate(self: *const MyGenerator, allocator: Allocator, params: GeneratorParams) !SdfVolume
/// ```
/// Then obtain a `Generator` trait object via:
/// ```zig
/// const gen = Generator.from(MyGenerator, &my_instance);
/// ```
/// Pass it to `VolumetricChunkManager` via `VolumetricConfig.generator`.
///
/// ## Built-in Generators
///
/// See `generators/` for shipped implementations (planet, flat terrain).
/// These serve as both useful defaults and reference implementations.
const core = @import("core.zig");

// Re-export all public types from core.
pub const SdfVolume = core.SdfVolume;
pub const Bounds = core.Bounds;
pub const Shape = core.Shape;
pub const ShapeSphere = core.ShapeSphere;
pub const ShapePlane = core.ShapePlane;
pub const ShapeBox = core.ShapeBox;
pub const ShapeCylinder = core.ShapeCylinder;
pub const ShapeTorus = core.ShapeTorus;
pub const ShapeCapsule = core.ShapeCapsule;
pub const ShapeInfinitePlane = core.ShapeInfinitePlane;
pub const CsgOp = core.CsgOp;
pub const applyCsg = core.applyCsg;
pub const Modifier = core.Modifier;
pub const ModifierResult = core.ModifierResult;
pub const NoiseDisplace = core.NoiseDisplace;
pub const UniformScale = core.UniformScale;
pub const Round = core.Round;
pub const Shell = core.Shell;
pub const Repeat = core.Repeat;
pub const TwistY = core.TwistY;
pub const SdfNode = core.SdfNode;
pub const SdfScene = core.SdfScene;
pub const GeneratorParams = core.GeneratorParams;
pub const Generator = core.Generator;
pub const SceneBasedGenerator = core.SceneBasedGenerator;

test {
    _ = core;
}
