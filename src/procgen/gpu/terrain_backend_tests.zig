//! The terrain backend on the device the whole test binary shares.
//!
//! ⚠ These used to call `TerrainBackend.init`, which opens a **driver-level
//! device of its own** — four tests, four devices, and the scan over `_tests.zig`
//! files could not see it because the `GpuTestDevice.init` call was in
//! PRODUCTION code (docs/TESTING.md). `initOn` is
//! the door for a host that already has a device; `init` keeps the owning path
//! for a standalone tool, and `gpu/headless_tests.zig` is where owning a device
//! is the subject.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const terrain_backend = @import("terrain_backend.zig");
const sdf_core = @import("../sdf/core.zig");
const gpu_test_helper = @import("../../gpu/gpu_test_helper.zig");
const headless = @import("../../gpu/headless.zig");

const TerrainBackend = terrain_backend.TerrainBackend;
const BackendKind = terrain_backend.BackendKind;
const GeneratorParams = sdf_core.GeneratorParams;
const Bounds = sdf_core.Bounds;
const GpuTestDevice = gpu_test_helper.GpuTestDevice;

const SPHERE_SDF =
    \\fn sdf_distance(p: vec3f) -> f32 {
    \\    return length(p) - 5.0;
    \\}
;

/// A backend on the shared device.
fn open(sdf_wgsl: []const u8) !TerrainBackend {
    const gpu = try GpuTestDevice.shared();
    return TerrainBackend.initOn(std.testing.allocator, gpu.device, gpu.queue, gpu.instance, sdf_wgsl, null);
}

test "TerrainBackend takes the GPU path on a device it is handed" {
    var backend = try open(SPHERE_SDF);
    defer backend.deinit();

    // The device is real and the shader compiles, so there is no reason to fall
    // back — a `.cpu` here means the WGSL was rejected, which is the defect
    // this whole file was blind to.
    try expectEqual(BackendKind.gpu, backend.kind);
    try expectEqual(backend.kind, backend.backend());
}

test "TerrainBackend generates a sphere's shell" {
    var backend = try open(SPHERE_SDF);
    defer backend.deinit();

    const params = GeneratorParams{
        .bounds = Bounds{
            .min = .{ -8.0, -8.0, -8.0 },
            .max = .{ 8.0, 8.0, 8.0 },
        },
        .resolution = 16,
        .seed = 42,
    };

    var mesh = try backend.generateChunk(std.testing.allocator, params);
    defer mesh.deinit();

    try expect(mesh.vertexCount() > 0);
    try expect(mesh.indexCount() > 0);
    try expectEqual(@as(usize, 0), mesh.indexCount() % 3);
    try expectEqual(mesh.indexCount() / 3, mesh.triangleCount());

    // …and it is the sphere of radius 5, one cell of slack, with normals
    // pointing out of it. (`gpuResultToMesh` interleaves position and normal
    // six floats at a time; a stride mistake reads normals as positions and
    // this is what catches it.)
    const cell_size: f32 = 16.0 / 15.0;
    for (mesh.vertices) |vertex| {
        const radius = @sqrt(vertex.px * vertex.px + vertex.py * vertex.py + vertex.pz * vertex.pz);
        try expect(@abs(radius - 5.0) < cell_size * 1.5);
        const outward = (vertex.px * vertex.nx + vertex.py * vertex.ny + vertex.pz * vertex.nz) / radius;
        try expect(outward > 0.5);
    }
    for (mesh.indices) |index| try expect(index < mesh.vertexCount());
}

test "TerrainBackend gives an empty mesh for an all-positive SDF" {
    const empty_sdf =
        \\fn sdf_distance(p: vec3f) -> f32 {
        \\    return 100.0;
        \\}
    ;

    var backend = try open(empty_sdf);
    defer backend.deinit();
    try expectEqual(BackendKind.gpu, backend.kind);

    const params = GeneratorParams{
        .bounds = Bounds{
            .min = .{ -4.0, -4.0, -4.0 },
            .max = .{ 4.0, 4.0, 4.0 },
        },
        .resolution = 8,
        .seed = 0,
    };

    var mesh = try backend.generateChunk(std.testing.allocator, params);
    defer mesh.deinit();

    // No sign changes → no surface → an empty mesh that still frees cleanly.
    try expectEqual(@as(usize, 0), mesh.vertexCount());
    try expectEqual(@as(usize, 0), mesh.indexCount());
}

test "a backend that cannot compile its shader falls back to the CPU" {
    // The WGSL is the user's, so a bad one must not take the host down: the
    // backend answers `.cpu` and generates through the fallback generator.
    const gpu = try GpuTestDevice.shared();
    var backend = TerrainBackend.initOn(
        std.testing.allocator,
        gpu.device,
        gpu.queue,
        gpu.instance,
        "fn sdf_distance(p: vec3f) -> f32 { return lenght(p); }",
        null,
    );
    defer backend.deinit();
    try expectEqual(BackendKind.cpu, backend.kind);

    // With no fallback generator either, a chunk is empty rather than an error.
    var mesh = try backend.generateChunk(std.testing.allocator, .{
        .bounds = Bounds{ .min = .{ -1, -1, -1 }, .max = .{ 1, 1, 1 } },
        .resolution = 8,
        .seed = 0,
    });
    defer mesh.deinit();
    try expectEqual(@as(usize, 0), mesh.vertexCount());
}

test "four backend cycles give the shared device back" {
    const gpu = try GpuTestDevice.shared();
    {
        var warm = try open(SPHERE_SDF);
        warm.deinit();
    }
    const guard = headless.CensusGuard.take(gpu.instance);
    for (0..4) |_| {
        var backend = try open(SPHERE_SDF);
        backend.deinit();
    }
    try guard.expectFlat("four TerrainBackend cycles");
}
