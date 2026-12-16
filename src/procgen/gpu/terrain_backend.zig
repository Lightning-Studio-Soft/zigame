/// Unified terrain generation backend — auto-detects GPU and transparently
/// routes chunk generation to GPU compute or CPU fallback.
///
/// ## Design
///
/// At init time, attempts to create a headless GPU device. If successful,
/// all terrain generation runs on GPU compute shaders (SDF eval + Surface Nets).
/// If GPU is unavailable, falls back to the CPU `Generator` interface.
///
/// The chunk manager doesn't need to know which path is active — it just
/// calls `generateChunk()` and gets a mesh back.
///
/// ## Usage
///
/// ```zig
/// const sdf_wgsl = "fn sdf_distance(p: vec3f) -> f32 { return length(p) - 500.0; }";
/// var cpu_gen = PlanetGenerator.init(.{}).generator();
///
/// var backend = TerrainBackend.init(allocator, sdf_wgsl, cpu_gen);
/// defer backend.deinit();
///
/// // Uses GPU if available, CPU otherwise
/// var mesh = try backend.generateChunk(allocator, params);
/// defer mesh.deinit();
/// ```
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("../../gpu/headless.zig");
const gpu_gen_mod = @import("gpu_generator.zig");
const mesh_compute = @import("mesh_compute.zig");
const sdf_compute = @import("sdf_compute.zig");
const sdf_core = @import("../sdf/core.zig");
const surface_nets = @import("../meshing/surface_nets.zig");
const mesh_mod = @import("../../scene/mesh/mesh.zig");
const math = @import("../../math/vec.zig");

const GpuTerrainGenerator = gpu_gen_mod.GpuTerrainGenerator;
const Generator = sdf_core.Generator;
const GeneratorParams = sdf_core.GeneratorParams;
const SdfVolume = sdf_core.SdfVolume;
const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;

/// Which backend is active.
pub const BackendKind = enum {
    gpu,
    cpu,
};

/// Unified terrain backend — GPU or CPU, detected at init.
pub const TerrainBackend = struct {
    kind: BackendKind,
    /// GPU state (only valid when kind == .gpu)
    gpu_state: ?GpuState = null,
    /// CPU fallback generator (only valid when kind == .cpu)
    cpu_generator: ?Generator = null,

    const GpuState = struct {
        /// The device this backend opened for itself, or null when it is
        /// drawing on somebody else's (`initOn`).
        owned_device: ?headless.HeadlessDevice,
        generator: GpuTerrainGenerator,
    };

    /// Initialize the terrain backend.
    ///
    /// Attempts GPU init first. If GPU unavailable, falls back to `cpu_fallback`.
    /// - `sdf_wgsl`: User's SDF function (WGSL). Required for GPU path.
    /// - `cpu_fallback`: CPU generator to use if GPU is unavailable.
    ///
    /// ⚠ **This opens a driver-level device of its own.** A host that already
    /// has one — the editor, a test binary — wants `initOn` instead: a process
    /// that opens a device per backend crashes inside the vendor DLL long
    /// before any of this code runs (docs/TESTING.md).
    pub fn init(allocator: std.mem.Allocator, sdf_wgsl: []const u8, cpu_fallback: ?Generator) TerrainBackend {
        // Try GPU path
        if (initGpu(allocator, sdf_wgsl)) |gpu_state| {
            std.log.info("TerrainBackend: GPU compute available — using GPU path", .{});
            return .{
                .kind = .gpu,
                .gpu_state = gpu_state,
                .cpu_generator = null,
            };
        }

        // Fall back to CPU
        std.log.info("TerrainBackend: No GPU compute — falling back to CPU", .{});
        return .{
            .kind = .cpu,
            .gpu_state = null,
            .cpu_generator = cpu_fallback,
        };
    }

    /// The same, on a device the CALLER owns and outlives this backend: the
    /// editor's, or the one a test binary shares. Nothing here is released by
    /// `deinit` except the pipelines this backend built on it.
    ///
    /// Falls back to `cpu_fallback` exactly like `init` when the WGSL will not
    /// compile — the shader is the user's, so a bad one must not take the host
    /// down with it.
    pub fn initOn(
        allocator: std.mem.Allocator,
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        instance: wgpu.WGPUInstance,
        sdf_wgsl: []const u8,
        cpu_fallback: ?Generator,
    ) TerrainBackend {
        const generator = GpuTerrainGenerator.init(device, queue, instance, allocator, sdf_wgsl) catch {
            return .{ .kind = .cpu, .gpu_state = null, .cpu_generator = cpu_fallback };
        };
        return .{
            .kind = .gpu,
            .gpu_state = .{ .owned_device = null, .generator = generator },
            .cpu_generator = null,
        };
    }

    /// Generate a chunk mesh from generation params.
    /// Routes to GPU or CPU transparently.
    pub fn generateChunk(self: *TerrainBackend, allocator: std.mem.Allocator, params: GeneratorParams) !Mesh {
        switch (self.kind) {
            .gpu => return self.generateGpu(allocator, params),
            .cpu => return self.generateCpu(allocator, params),
        }
    }

    /// Check which backend is active.
    pub fn backend(self: *const TerrainBackend) BackendKind {
        return self.kind;
    }

    pub fn deinit(self: *TerrainBackend) void {
        if (self.gpu_state) |*state| {
            state.generator.deinit();
            if (state.owned_device) |*device| device.deinit();
        }
    }

    // --- Private ---

    fn initGpu(allocator: std.mem.Allocator, sdf_wgsl: []const u8) ?GpuState {
        var device = headless.HeadlessDevice.init() catch return null;

        const generator = GpuTerrainGenerator.init(
            device.device,
            device.queue,
            device.instance,
            allocator,
            sdf_wgsl,
        ) catch {
            device.deinit();
            return null;
        };

        return .{
            .owned_device = device,
            .generator = generator,
        };
    }

    fn generateGpu(self: *TerrainBackend, allocator: std.mem.Allocator, params: GeneratorParams) !Mesh {
        const state = &self.gpu_state.?;

        var result = try state.generator.generateMesh(allocator, params);
        defer result.deinit();

        // Convert GPU mesh result to engine Mesh
        return gpuResultToMesh(allocator, &result);
    }

    fn generateCpu(self: *TerrainBackend, allocator: std.mem.Allocator, params: GeneratorParams) !Mesh {
        const gen = self.cpu_generator orelse return surface_nets.emptyMesh(allocator);

        var volume = try gen.generate(allocator, params);
        defer volume.deinit();

        return surface_nets.extractMesh(allocator, &volume);
    }
};

/// Convert GPU mesh result (flat f32 arrays) to engine Mesh type.
///
/// `Mesh` is two owned SLICES now, not two `ArrayList`s — this used to build it
/// with `Mesh.init` + `append`, which stopped existing long ago and nobody
/// noticed, because the file's tests were in no test root
/// (docs/TESTING.md → "A test file nobody imports").
fn gpuResultToMesh(allocator: std.mem.Allocator, result: *const mesh_compute.GpuMeshResult) !Mesh {
    if (result.vertex_count == 0) return surface_nets.emptyMesh(allocator);

    // Interleaved [pos_x, pos_y, pos_z, normal_x, normal_y, normal_z] → Vertex.
    const vertices = try allocator.alloc(Vertex, result.vertex_count);
    errdefer allocator.free(vertices);
    for (vertices, 0..) |*vertex, index| {
        const base = index * 6;
        vertex.* = Vertex.new(
            math.vec3(result.vertices[base], result.vertices[base + 1], result.vertices[base + 2]),
            math.vec3(result.vertices[base + 3], result.vertices[base + 4], result.vertices[base + 5]),
            math.vec2(0, 0), // TODO: generate UVs
        );
    }

    const indices = try allocator.dupe(u32, result.indices);
    return .{ .vertices = vertices, .indices = indices, .allocator = allocator };
}

test {
    _ = @import("terrain_backend_tests.zig");
}
