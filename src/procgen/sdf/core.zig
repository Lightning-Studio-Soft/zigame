/// SDF — Composable signed distance field system.
///
/// Provides a pluggable architecture for volumetric generation:
/// - `SdfVolume`: 3D grid of distance values (the output format)
/// - `SdfShape`: Composable distance primitives (sphere, plane, box, torus, etc.)
/// - `SdfOp`: CSG operations (union, subtract, intersect, smooth variants)
/// - `SdfModifier`: Domain/range modifiers (noise displacement, twist, repeat, etc.)
/// - `SdfNode`: Tree node — a shape, operation, or modifier — composable at runtime
/// - `SdfScene`: A complete SDF scene description — evaluates a tree of nodes
///
/// The scene graph is data-driven: build a tree of `SdfNode`s, then call
/// `scene.evaluate(allocator, bounds, resolution)` to produce an `SdfVolume`.
/// This makes it scriptable — nodes can be added/removed at runtime.
///
/// Convention:
/// - Negative distance = inside solid
/// - Positive distance = outside (air)
/// - Zero = surface
const std = @import("std");
const noise = @import("../noise.zig");

// ─── Volume ─────────────────────────────────────────────────────────────────

/// A 3D signed distance field volume — the final output of evaluation.
pub const SdfVolume = struct {
    /// Distance values: negative = solid, positive = air.
    distances: []f32,
    /// Resolution per axis.
    resolution: u32,
    /// World-space cell size (size / (resolution - 1)).
    cell_size: f32,
    /// World-space origin (min corner) of this volume.
    origin: [3]f32,
    /// Allocator used for distances.
    allocator: std.mem.Allocator,

    pub fn deinit(self: *SdfVolume) void {
        self.allocator.free(self.distances);
    }

    /// Get distance at grid coordinate. Returns null if out of bounds.
    pub fn get(self: *const SdfVolume, x: u32, y: u32, z: u32) ?f32 {
        if (x >= self.resolution or y >= self.resolution or z >= self.resolution) return null;
        const idx = @as(usize, z) * self.resolution * self.resolution +
            @as(usize, y) * self.resolution +
            @as(usize, x);
        return self.distances[idx];
    }

    /// Get distance at grid coordinate (unchecked — caller ensures in-bounds).
    pub fn getUnchecked(self: *const SdfVolume, x: u32, y: u32, z: u32) f32 {
        const idx = @as(usize, z) * self.resolution * self.resolution +
            @as(usize, y) * self.resolution +
            @as(usize, x);
        return self.distances[idx];
    }

    /// World position for a grid coordinate.
    pub fn worldPos(self: *const SdfVolume, x: u32, y: u32, z: u32) [3]f32 {
        return .{
            self.origin[0] + @as(f32, @floatFromInt(x)) * self.cell_size,
            self.origin[1] + @as(f32, @floatFromInt(y)) * self.cell_size,
            self.origin[2] + @as(f32, @floatFromInt(z)) * self.cell_size,
        };
    }
};

// ─── Evaluation Bounds ──────────────────────────────────────────────────────

/// Axis-aligned bounding box for SDF evaluation.
pub const Bounds = struct {
    /// Min corner (world space).
    min: [3]f32,
    /// Max corner (world space).
    max: [3]f32,

    /// Size along each axis.
    pub fn size(self: Bounds) [3]f32 {
        return .{
            self.max[0] - self.min[0],
            self.max[1] - self.min[1],
            self.max[2] - self.min[2],
        };
    }

    /// Cubic bounds centered at origin with given half-extent.
    pub fn cube(center: [3]f32, half_extent: f32) Bounds {
        return .{
            .min = .{ center[0] - half_extent, center[1] - half_extent, center[2] - half_extent },
            .max = .{ center[0] + half_extent, center[1] + half_extent, center[2] + half_extent },
        };
    }
};

// ─── Shape Primitives ───────────────────────────────────────────────────────

/// Built-in SDF shape primitives.
pub const Shape = union(enum) {
    sphere: ShapeSphere,
    plane: ShapePlane,
    box: ShapeBox,
    cylinder: ShapeCylinder,
    torus: ShapeTorus,
    capsule: ShapeCapsule,
    infinite_plane: ShapeInfinitePlane,

    /// Evaluate distance from point to this shape.
    pub fn distance(self: Shape, p: [3]f32) f32 {
        return switch (self) {
            .sphere => |s| s.distance(p),
            .plane => |s| s.distance(p),
            .box => |s| s.distance(p),
            .cylinder => |s| s.distance(p),
            .torus => |s| s.distance(p),
            .capsule => |s| s.distance(p),
            .infinite_plane => |s| s.distance(p),
        };
    }
};

/// Sphere: distance from center minus radius.
pub const ShapeSphere = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    radius: f32 = 1.0,

    pub fn distance(self: ShapeSphere, p: [3]f32) f32 {
        const dx = p[0] - self.center[0];
        const dy = p[1] - self.center[1];
        const dz = p[2] - self.center[2];
        return @sqrt(dx * dx + dy * dy + dz * dz) - self.radius;
    }
};

/// Finite plane (half-space): everything below the plane is solid.
pub const ShapePlane = struct {
    /// Point on the plane.
    point: [3]f32 = .{ 0, 0, 0 },
    /// Outward-facing normal (must be normalized).
    normal: [3]f32 = .{ 0, 1, 0 },

    pub fn distance(self: ShapePlane, p: [3]f32) f32 {
        const dx = p[0] - self.point[0];
        const dy = p[1] - self.point[1];
        const dz = p[2] - self.point[2];
        return dx * self.normal[0] + dy * self.normal[1] + dz * self.normal[2];
    }
};

/// Axis-aligned box.
pub const ShapeBox = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    half_extents: [3]f32 = .{ 1, 1, 1 },

    pub fn distance(self: ShapeBox, p: [3]f32) f32 {
        const qx = @abs(p[0] - self.center[0]) - self.half_extents[0];
        const qy = @abs(p[1] - self.center[1]) - self.half_extents[1];
        const qz = @abs(p[2] - self.center[2]) - self.half_extents[2];
        const outer_x = @max(qx, 0.0);
        const outer_y = @max(qy, 0.0);
        const outer_z = @max(qz, 0.0);
        const outer = @sqrt(outer_x * outer_x + outer_y * outer_y + outer_z * outer_z);
        const inner = @min(@max(qx, @max(qy, qz)), 0.0);
        return outer + inner;
    }
};

/// Cylinder aligned to Y axis.
pub const ShapeCylinder = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    radius: f32 = 1.0,
    height: f32 = 2.0,

    pub fn distance(self: ShapeCylinder, p: [3]f32) f32 {
        const dx = p[0] - self.center[0];
        const dz = p[2] - self.center[2];
        const dist_xz = @sqrt(dx * dx + dz * dz) - self.radius;
        const dist_y = @abs(p[1] - self.center[1]) - self.height * 0.5;
        const outer_xz = @max(dist_xz, 0.0);
        const outer_y = @max(dist_y, 0.0);
        return @sqrt(outer_xz * outer_xz + outer_y * outer_y) + @min(@max(dist_xz, dist_y), 0.0);
    }
};

/// Torus lying on the XZ plane.
pub const ShapeTorus = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    major_radius: f32 = 2.0,
    minor_radius: f32 = 0.5,

    pub fn distance(self: ShapeTorus, p: [3]f32) f32 {
        const dx = p[0] - self.center[0];
        const dy = p[1] - self.center[1];
        const dz = p[2] - self.center[2];
        const q = @sqrt(dx * dx + dz * dz) - self.major_radius;
        return @sqrt(q * q + dy * dy) - self.minor_radius;
    }
};

/// Capsule (line segment with radius).
pub const ShapeCapsule = struct {
    a: [3]f32 = .{ 0, 0, 0 },
    b: [3]f32 = .{ 0, 1, 0 },
    radius: f32 = 0.5,

    pub fn distance(self: ShapeCapsule, p: [3]f32) f32 {
        const pa = [3]f32{ p[0] - self.a[0], p[1] - self.a[1], p[2] - self.a[2] };
        const ba = [3]f32{ self.b[0] - self.a[0], self.b[1] - self.a[1], self.b[2] - self.a[2] };
        const ba_dot = ba[0] * ba[0] + ba[1] * ba[1] + ba[2] * ba[2];
        const t = std.math.clamp((pa[0] * ba[0] + pa[1] * ba[1] + pa[2] * ba[2]) / ba_dot, 0.0, 1.0);
        const dx = pa[0] - ba[0] * t;
        const dy = pa[1] - ba[1] * t;
        const dz = pa[2] - ba[2] * t;
        return @sqrt(dx * dx + dy * dy + dz * dz) - self.radius;
    }
};

/// Infinite ground plane at a given Y height.
pub const ShapeInfinitePlane = struct {
    height: f32 = 0.0,

    pub fn distance(self: ShapeInfinitePlane, p: [3]f32) f32 {
        return p[1] - self.height;
    }
};

// ─── CSG Operations ─────────────────────────────────────────────────────────

/// CSG operation type.
pub const CsgOp = enum {
    /// Additive: keep the closer surface (min distance).
    union_op,
    /// Subtractive: carve B from A.
    subtract,
    /// Intersection: keep only where both are solid.
    intersect,
    /// Smooth union with blending radius.
    smooth_union,
    /// Smooth subtraction with blending radius.
    smooth_subtract,
    /// Smooth intersection with blending radius.
    smooth_intersect,
};

/// Apply a CSG operation to two distance values.
pub fn applyCsg(op: CsgOp, d1: f32, d2: f32, k: f32) f32 {
    return switch (op) {
        .union_op => @min(d1, d2),
        .subtract => @max(d1, -d2),
        .intersect => @max(d1, d2),
        .smooth_union => smoothMin(d1, d2, k),
        .smooth_subtract => -smoothMin(-d1, d2, k),
        .smooth_intersect => -smoothMin(-d1, -d2, k),
    };
}

/// Polynomial smooth min (for smooth CSG blending).
fn smoothMin(a: f32, b: f32, k: f32) f32 {
    if (k <= 0.0) return @min(a, b);
    const h = @max(k - @abs(a - b), 0.0) / k;
    return @min(a, b) - h * h * k * 0.25;
}

// ─── Modifiers ──────────────────────────────────────────────────────────────

/// Modifiers that transform the distance field.
pub const Modifier = union(enum) {
    /// Displace surface with 3D noise.
    noise_displace: NoiseDisplace,
    /// Scale the entire field uniformly.
    uniform_scale: UniformScale,
    /// Round edges by subtracting a radius.
    round: Round,
    /// Onion shell — makes hollow.
    shell: Shell,
    /// Infinite repetition.
    repeat: Repeat,
    /// Twist around Y axis.
    twist_y: TwistY,

    /// Apply modifier: some modify the input point (domain), some modify the output distance.
    /// Returns: .{ modified_point, distance_offset }
    pub fn apply(self: Modifier, p: [3]f32, seed: i32) ModifierResult {
        return switch (self) {
            .noise_displace => |m| m.apply(p, seed),
            .uniform_scale => |m| m.apply(p),
            .round => |m| .{ .point = p, .distance_offset = -m.radius },
            .shell => |m| .{ .point = p, .distance_offset = 0, .abs_distance = true, .shell_thickness = m.thickness },
            .repeat => |m| m.apply(p),
            .twist_y => |m| m.apply(p),
        };
    }
};

/// Result of applying a modifier.
pub const ModifierResult = struct {
    point: [3]f32,
    distance_offset: f32 = 0,
    abs_distance: bool = false,
    shell_thickness: f32 = 0,
};

/// Displace the surface with 3D FBM noise.
pub const NoiseDisplace = struct {
    frequency: f32 = 0.05,
    amplitude: f32 = 2.0,
    octaves: u32 = 4,
    lacunarity: f32 = 2.0,
    persistence: f32 = 0.5,

    pub fn apply(self: NoiseDisplace, p: [3]f32, seed: i32) ModifierResult {
        const displacement = noise.fbm3d(
            seed,
            p[0] * self.frequency,
            p[1] * self.frequency,
            p[2] * self.frequency,
            self.octaves,
            self.lacunarity,
            self.persistence,
        ) * self.amplitude;
        return .{ .point = p, .distance_offset = -displacement };
    }
};

/// Uniform scale.
pub const UniformScale = struct {
    factor: f32 = 1.0,

    pub fn apply(self: UniformScale, p: [3]f32) ModifierResult {
        const inv = 1.0 / self.factor;
        return .{
            .point = .{ p[0] * inv, p[1] * inv, p[2] * inv },
            .distance_offset = 0,
        };
    }
};

/// Round: subtract radius from distance to round edges.
pub const Round = struct {
    radius: f32 = 0.1,
};

/// Shell: creates a hollow shell of given thickness.
pub const Shell = struct {
    thickness: f32 = 0.1,
};

/// Infinite repetition with spacing.
pub const Repeat = struct {
    spacing: [3]f32 = .{ 4, 4, 4 },

    pub fn apply(self: Repeat, p: [3]f32) ModifierResult {
        const mod_x = if (self.spacing[0] > 0) @mod(p[0] + self.spacing[0] * 0.5, self.spacing[0]) - self.spacing[0] * 0.5 else p[0];
        const mod_y = if (self.spacing[1] > 0) @mod(p[1] + self.spacing[1] * 0.5, self.spacing[1]) - self.spacing[1] * 0.5 else p[1];
        const mod_z = if (self.spacing[2] > 0) @mod(p[2] + self.spacing[2] * 0.5, self.spacing[2]) - self.spacing[2] * 0.5 else p[2];
        return .{ .point = .{ mod_x, mod_y, mod_z }, .distance_offset = 0 };
    }
};

/// Twist around Y axis (domain warp).
pub const TwistY = struct {
    strength: f32 = 1.0,

    pub fn apply(self: TwistY, p: [3]f32) ModifierResult {
        const angle = p[1] * self.strength;
        const cos_a = @cos(angle);
        const sin_a = @sin(angle);
        return .{
            .point = .{ p[0] * cos_a - p[2] * sin_a, p[1], p[0] * sin_a + p[2] * cos_a },
            .distance_offset = 0,
        };
    }
};

// ─── SDF Node (Scene Graph) ─────────────────────────────────────────────────

/// Maximum children per node (CSG operations combine exactly 2, but groups can hold more).
const MAX_CHILDREN: usize = 16;
/// Maximum modifiers per node.
const MAX_MODIFIERS: usize = 8;

/// A node in the SDF scene graph.
/// Nodes form a tree: each node is either a leaf (shape) or an operation combining children.
pub const SdfNode = struct {
    /// The shape primitive (leaf nodes only).
    shape: ?Shape = null,
    /// CSG operation applied to children (inner nodes only).
    operation: ?CsgOp = null,
    /// Smooth blending radius for smooth CSG operations.
    blend_radius: f32 = 0.5,
    /// Modifiers applied to this node's distance field.
    modifiers: [MAX_MODIFIERS]?Modifier = @splat(null),
    modifier_count: u32 = 0,
    /// Child nodes (for operations).
    children: [MAX_CHILDREN]?*const SdfNode = @splat(null),
    child_count: u32 = 0,
    /// Seed for noise-based modifiers (allows per-node variation).
    seed: i32 = 42,
    /// Whether this node is enabled (disabled nodes are skipped).
    enabled: bool = true,

    /// Create a leaf node from a shape.
    pub fn fromShape(shape: Shape) SdfNode {
        return .{ .shape = shape };
    }

    /// Create an operation node combining two children.
    pub fn combine(op: CsgOp, a: *const SdfNode, b: *const SdfNode) SdfNode {
        var node = SdfNode{ .operation = op };
        node.children[0] = a;
        node.children[1] = b;
        node.child_count = 2;
        return node;
    }

    /// Create a smooth operation node combining two children.
    pub fn combineSmooth(op: CsgOp, a: *const SdfNode, b: *const SdfNode, radius: f32) SdfNode {
        var node = combine(op, a, b);
        node.blend_radius = radius;
        return node;
    }

    /// Add a modifier to this node. Returns self for chaining.
    pub fn addModifier(self: *SdfNode, mod: Modifier) *SdfNode {
        if (self.modifier_count < MAX_MODIFIERS) {
            self.modifiers[self.modifier_count] = mod;
            self.modifier_count += 1;
        }
        return self;
    }

    /// Add a child to this operation node. Returns self for chaining.
    pub fn addChild(self: *SdfNode, child: *const SdfNode) *SdfNode {
        if (self.child_count < MAX_CHILDREN) {
            self.children[self.child_count] = child;
            self.child_count += 1;
        }
        return self;
    }

    /// Set the seed for noise modifiers.
    pub fn withSeed(self: *SdfNode, seed: i32) *SdfNode {
        self.seed = seed;
        return self;
    }

    /// Evaluate the distance at a world-space point.
    pub fn evaluate(self: *const SdfNode, world_p: [3]f32) f32 {
        if (!self.enabled) return std.math.floatMax(f32);

        // Apply domain modifiers (transform the point)
        var p = world_p;
        var total_offset: f32 = 0;
        var do_abs = false;
        var shell_t: f32 = 0;

        for (0..self.modifier_count) |i| {
            if (self.modifiers[i]) |mod| {
                const result = mod.apply(p, self.seed);
                p = result.point;
                total_offset += result.distance_offset;
                if (result.abs_distance) do_abs = true;
                if (result.shell_thickness > 0) shell_t = result.shell_thickness;
            }
        }

        // Evaluate based on node type
        var dist: f32 = undefined;

        if (self.shape) |shape| {
            // Leaf node: evaluate primitive
            dist = shape.distance(p);
        } else if (self.operation) |op| {
            // Operation node: combine children
            dist = std.math.floatMax(f32);
            var first = true;
            for (0..self.child_count) |i| {
                if (self.children[i]) |child| {
                    const child_dist = child.evaluate(world_p);
                    if (first) {
                        dist = child_dist;
                        first = false;
                    } else {
                        dist = applyCsg(op, dist, child_dist, self.blend_radius);
                    }
                }
            }
        } else {
            // Empty node
            return std.math.floatMax(f32);
        }

        // Apply shell (abs)
        if (do_abs) dist = @abs(dist) - shell_t;

        // Apply range offset
        dist += total_offset;

        return dist;
    }
};

// ─── SDF Scene ──────────────────────────────────────────────────────────────

/// A complete SDF scene — evaluates a tree to produce a volume.
///
/// Usage:
/// ```zig
/// const ground = SdfNode.fromShape(.{ .infinite_plane = .{ .height = 0 } });
/// var planet = SdfNode.fromShape(.{ .sphere = .{ .radius = 100 } });
/// _ = planet.addModifier(.{ .noise_displace = .{ .amplitude = 5 } });
///
/// var scene = SdfScene.init(&planet);
/// var volume = try scene.evaluate(allocator, bounds, 64);
/// defer volume.deinit();
/// ```
pub const SdfScene = struct {
    root: *const SdfNode,

    pub fn init(root: *const SdfNode) SdfScene {
        return .{ .root = root };
    }

    /// Evaluate the scene into an SdfVolume over the given bounds.
    pub fn evaluate(self: *const SdfScene, allocator: std.mem.Allocator, bounds: Bounds, resolution: u32) !SdfVolume {
        const total = @as(usize, resolution) * resolution * resolution;
        const vol_size = bounds.size();
        const cell_size = vol_size[0] / @as(f32, @floatFromInt(resolution - 1));

        const distances = try allocator.alloc(f32, total);

        for (0..resolution) |zi| {
            const z = bounds.min[2] + @as(f32, @floatFromInt(zi)) * cell_size;
            for (0..resolution) |yi| {
                const y = bounds.min[1] + @as(f32, @floatFromInt(yi)) * cell_size;
                for (0..resolution) |xi| {
                    const x = bounds.min[0] + @as(f32, @floatFromInt(xi)) * cell_size;
                    const idx = zi * resolution * resolution + yi * resolution + xi;
                    distances[idx] = self.root.evaluate(.{ x, y, z });
                }
            }
        }

        return SdfVolume{
            .distances = distances,
            .resolution = resolution,
            .cell_size = cell_size,
            .origin = bounds.min,
            .allocator = allocator,
        };
    }
};

// ─── Generator Interface ────────────────────────────────────────────────────

/// Parameters passed to an SDF generator for chunk evaluation.
pub const GeneratorParams = struct {
    /// World-space bounds of the chunk to generate.
    bounds: Bounds,
    /// Grid resolution (voxels per side).
    resolution: u32,
    /// LOD level (0 = highest detail).
    lod: u8 = 0,
    /// Base seed.
    seed: i32 = 42,
};

/// Function signature for an SDF generator.
/// Generators produce an SdfVolume for a given chunk of world space.
/// This is the extension point: implement one of these for each terrain type.
pub const GenerateFn = *const fn (std.mem.Allocator, GeneratorParams) anyerror!SdfVolume;

/// Built-in generator that evaluates an SdfScene graph.
pub fn sceneGenerator(scene: *const SdfScene) GenerateFn {
    // We can't close over the scene pointer with a bare function pointer,
    // so this helper is for the common static case.
    // For dynamic use, use GeneratorContext below.
    _ = scene;
    @compileError("use GeneratorContext for dynamic scene evaluation");
}

/// A generator with associated context — the primary way to wire generators into the chunk system.
///
/// Wraps a generate function + opaque pointer so any generator can be passed around.
/// This is the "trait object" equivalent for Zig.
pub const Generator = struct {
    /// Opaque context pointer (cast in the generate function).
    ctx: *const anyopaque,
    /// The generate function — takes context + allocator + params.
    generateFn: *const fn (*const anyopaque, std.mem.Allocator, GeneratorParams) anyerror!SdfVolume,

    /// Evaluate this generator for the given chunk.
    pub fn generate(self: Generator, allocator: std.mem.Allocator, params: GeneratorParams) !SdfVolume {
        return self.generateFn(self.ctx, allocator, params);
    }

    /// Create a Generator from a pointer to a struct that has a `generate` method.
    /// The struct must have:
    ///   pub fn generate(self: *const T, allocator: Allocator, params: GeneratorParams) !SdfVolume
    pub fn from(comptime T: type, ptr: *const T) Generator {
        const wrapper = struct {
            fn call(ctx: *const anyopaque, allocator: std.mem.Allocator, params: GeneratorParams) anyerror!SdfVolume {
                const self: *const T = @ptrCast(@alignCast(ctx));
                return self.generate(allocator, params);
            }
        };
        return .{
            .ctx = @ptrCast(ptr),
            .generateFn = wrapper.call,
        };
    }
};

// ─── Scene-Based Generator ──────────────────────────────────────────────────

/// A generator that evaluates an SdfScene for each chunk.
/// Simple wrapper for static scene graphs.
pub const SceneBasedGenerator = struct {
    scene: SdfScene,

    pub fn init(root: *const SdfNode) SceneBasedGenerator {
        return .{ .scene = SdfScene.init(root) };
    }

    pub fn generate(self: *const SceneBasedGenerator, allocator: std.mem.Allocator, params: GeneratorParams) !SdfVolume {
        return self.scene.evaluate(allocator, params.bounds, params.resolution);
    }

    pub fn generator(self: *const SceneBasedGenerator) Generator {
        return Generator.from(SceneBasedGenerator, self);
    }
};

test {
    _ = @import("core_tests.zig");
}
