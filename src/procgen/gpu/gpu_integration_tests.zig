/// GPU integration tests for the compute terrain pipeline.
///
/// Requires a Vulkan-capable GPU (or lavapipe in CI).
/// Tests SDF evaluation, Surface Nets mesh extraction, and the full
/// GpuTerrainGenerator pipeline with real GPU dispatch + readback.
const std = @import("std");
const wgpu = @import("wgpu");
const gpu_test_helper = @import("../../gpu/gpu_test_helper.zig");
const headless = @import("../../gpu/headless.zig");
const compute = @import("../../gpu/compute.zig");
const sdf_compute = @import("sdf_compute.zig");
const mesh_compute = @import("mesh_compute.zig");
const gpu_generator = @import("gpu_generator.zig");
const sdf_core = @import("../sdf/core.zig");

const GpuTestDevice = gpu_test_helper.GpuTestDevice;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

// A simple sphere SDF for testing.
const SPHERE_SDF_WGSL =
    \\fn sdf_distance(p: vec3f) -> f32 {
    \\    return length(p) - 5.0;
    \\}
;

// A flat plane at y=0 — everything below is solid.
const PLANE_SDF_WGSL =
    \\fn sdf_distance(p: vec3f) -> f32 {
    \\    return p.y;
    \\}
;

test "ComputePipeline init and deinit" {
    const gpu = try GpuTestDevice.shared();

    // Create a trivial compute pipeline with a simple passthrough shader
    const shader =
        \\@group(0) @binding(0) var<storage, read_write> data: array<f32>;
        \\@compute @workgroup_size(1)
        \\fn main(@builtin(global_invocation_id) id: vec3u) {
        \\    data[id.x] = f32(id.x) * 2.0;
        \\}
    ;

    const layout_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
        compute.storageBufferEntry(0, false),
    };

    var pipeline = compute.ComputePipeline.init(
        gpu.device,
        "test_compute",
        shader,
        "main",
        &layout_entries,
    );
    defer pipeline.deinit();

    // Pipeline handle should be valid (non-null)
    try expect(pipeline.handle != null);
    try expect(pipeline.bind_group_layout != null);
}

test "ComputePipeline dispatch writes to storage buffer" {
    const gpu = try GpuTestDevice.shared();

    const shader =
        \\@group(0) @binding(0) var<storage, read_write> data: array<f32>;
        \\@compute @workgroup_size(4)
        \\fn main(@builtin(global_invocation_id) id: vec3u) {
        \\    data[id.x] = f32(id.x) * 3.0 + 1.0;
        \\}
    ;

    const layout_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
        compute.storageBufferEntry(0, false),
    };

    var pipeline = compute.ComputePipeline.init(gpu.device, "test_mul", shader, "main", &layout_entries);
    defer pipeline.deinit();

    const count: u64 = 8;
    const buf_size = count * @sizeOf(f32);
    const storage_buf = compute.createStorageBuffer(gpu.device, "data", buf_size);
    defer wgpu.wgpuBufferRelease(storage_buf);

    const readback_buf = compute.createReadbackBuffer(gpu.device, "readback", buf_size);
    defer wgpu.wgpuBufferRelease(readback_buf);

    const entries = [_]wgpu.WGPUBindGroupEntry{
        compute.bufferBindGroupEntry(0, storage_buf, buf_size),
    };
    const bind_group = pipeline.createBindGroup(&entries);
    defer wgpu.wgpuBindGroupRelease(bind_group);

    // Dispatch 2 workgroups of size 4 = 8 threads
    compute.ComputePass.dispatchAndCopy(
        gpu.device,
        gpu.queue,
        &pipeline,
        bind_group,
        2,
        1,
        1,
        storage_buf,
        readback_buf,
        buf_size,
    );

    // Read back
    const ptr = compute.mapBufferSync(gpu.instance, readback_buf, buf_size) orelse {
        try expect(false); // Should not fail
        return;
    };
    const data: [*]const f32 = @ptrCast(@alignCast(ptr));

    // Verify: data[i] = i * 3.0 + 1.0
    for (0..@intCast(count)) |i| {
        const expected: f32 = @as(f32, @floatFromInt(i)) * 3.0 + 1.0;
        try expect(@abs(data[i] - expected) < 0.001);
    }
    wgpu.wgpuBufferUnmap(readback_buf);
}

test "SdfEvaluator sphere distance field" {
    const gpu = try GpuTestDevice.shared();

    // The evaluator prepends the prelude itself; this is the user's function.
    var evaluator = try sdf_compute.SdfEvaluator.init(
        gpu.device,
        gpu.queue,
        gpu.instance,
        std.testing.allocator,
        SPHERE_SDF_WGSL,
    );
    defer evaluator.deinit();

    // Small resolution for test speed
    const resolution: u32 = 8;
    const cell_size: f32 = 16.0 / 7.0; // 16 units across / (resolution - 1)
    const params = sdf_compute.GpuSdfParams{
        .origin_x = -8.0,
        .origin_y = -8.0,
        .origin_z = -8.0,
        .cell_size = cell_size,
        .resolution = resolution,
        .seed = 0,
    };

    const distances = try evaluator.evaluate(std.testing.allocator, params);
    defer std.testing.allocator.free(distances);

    // Should have resolution^3 values
    try expectEqual(@as(usize, 512), distances.len);

    // **Known values at known points**, not just signs — the prelude divides by
    // `cell_size` ("normalize by cell size for consistent gradients"), so every
    // expectation here is `sdf(world) / cell_size`.
    //
    // The nearest sample to the centre is (3,3,3) → world −8 + 3·(16/7) =
    // −1.142857 on each axis; length ≈ 1.9799, so sdf ≈ −3.0201 and the stored
    // value ≈ −1.3213.
    const center_idx = 3 * 64 + 3 * 8 + 3; // z*res*res + y*res + x
    const center_world = -8.0 + 3.0 * cell_size;
    const center_len = @sqrt(3.0 * center_world * center_world);
    try expectApprox((center_len - 5.0) / cell_size, distances[center_idx]);
    try expect(distances[center_idx] < 0.0); // …and it is INSIDE the sphere.

    // Corner (0,0,0) = world (−8,−8,−8): length ≈ 13.8564, sdf ≈ 8.8564,
    // stored ≈ 3.8747 — outside, by a distance the test can name.
    try expectApprox((@sqrt(3.0 * 64.0) - 5.0) / cell_size, distances[0]);

    // The surface itself: (7,3,3) is world (+8, −1.14, −1.14), well outside, and
    // the last sample of the row it belongs to.
    try expect(distances[3 * 64 + 3 * 8 + 7] > 0.0);
}

/// The GPU is not exact and neither is the CPU it is compared with: 1e-4 is
/// tighter than any rounding this pipeline does and looser than any real
/// disagreement (a wrong sample is off by whole units, not by 0.0001).
fn expectApprox(expected: f32, actual: f32) !void {
    if (@abs(expected - actual) <= 1e-4) return;
    std.debug.print("expected {d:.6}, got {d:.6}\n", .{ expected, actual });
    return error.TestExpectedApproxEqAbs;
}

test "SdfEvaluator plane distance field" {
    const gpu = try GpuTestDevice.shared();

    var evaluator = try sdf_compute.SdfEvaluator.init(
        gpu.device,
        gpu.queue,
        gpu.instance,
        std.testing.allocator,
        PLANE_SDF_WGSL,
    );
    defer evaluator.deinit();

    const resolution: u32 = 8;
    const cell_size = 2.0;
    const params = sdf_compute.GpuSdfParams{
        .origin_x = -8.0,
        .origin_y = -8.0,
        .origin_z = -8.0,
        .cell_size = cell_size,
        .resolution = resolution,
        .seed = 0,
    };

    const distances = try evaluator.evaluate(std.testing.allocator, params);
    defer std.testing.allocator.free(distances);

    // A plane is the case where every expected value is exact, so this asserts
    // the whole COLUMN: sample (0, y, 0) is world y = −8 + 2y, stored as
    // (−8 + 2y) / 2 = y − 4. Eight samples, eight known numbers, and the sign
    // change lands between y=3 and y=4 where the surface is.
    for (0..8) |y| {
        const expected: f32 = @as(f32, @floatFromInt(y)) - 4.0;
        try expectApprox(expected, distances[y * 8]);
    }
    try expect(distances[0] < 0.0); // the bottom layer is solid…
    try expect(distances[7 * 8] > 0.0); // …the top is air…
    try expect(@abs(distances[4 * 8]) < 0.01); // …and y=4 is the surface.

    // The field does not depend on x or z: the same y in another column reads
    // the same. (A shader that got `grid_index` wrong passes every assertion
    // above and fails this one.)
    try expectApprox(distances[5 * 8], distances[3 * 64 + 5 * 8 + 6]);
}

test "MeshExtractor produces mesh from sphere SDF" {
    const gpu = try GpuTestDevice.shared();

    // First evaluate SDF to get a distance buffer on GPU
    var evaluator = try sdf_compute.SdfEvaluator.init(
        gpu.device,
        gpu.queue,
        gpu.instance,
        std.testing.allocator,
        SPHERE_SDF_WGSL,
    );
    defer evaluator.deinit();

    const resolution: u32 = 16;
    const cell_size = 16.0 / 15.0;
    const sdf_params = sdf_compute.GpuSdfParams{
        .origin_x = -8.0,
        .origin_y = -8.0,
        .origin_z = -8.0,
        .cell_size = cell_size,
        .resolution = resolution,
        .seed = 0,
    };

    // Evaluate SDF on GPU — keep in GPU buffer for mesh extraction
    const total_cells = @as(u64, resolution) * resolution * resolution;
    const distances_size = total_cells * @sizeOf(f32);

    const params_buf = compute.createUniformBuffer(gpu.device, "sdf_params", std.mem.asBytes(&sdf_params));
    defer wgpu.wgpuBufferRelease(params_buf);

    const distances_buf = compute.createStorageBuffer(gpu.device, "sdf_distances", distances_size);
    defer wgpu.wgpuBufferRelease(distances_buf);

    const sdf_entries = [_]wgpu.WGPUBindGroupEntry{
        compute.bufferBindGroupEntry(0, params_buf, @sizeOf(sdf_compute.GpuSdfParams)),
        compute.bufferBindGroupEntry(1, distances_buf, distances_size),
    };
    const sdf_bind_group = evaluator.pipeline.createBindGroup(&sdf_entries);
    defer wgpu.wgpuBindGroupRelease(sdf_bind_group);

    const wg = (resolution + 3) / 4;
    compute.ComputePass.dispatch(gpu.device, gpu.queue, &evaluator.pipeline, sdf_bind_group, wg, wg, wg);

    // Now extract mesh
    var extractor = mesh_compute.MeshExtractor.init(gpu.device, gpu.queue, gpu.instance);
    defer extractor.deinit();

    const mesh_params = mesh_compute.GpuMeshParams{
        .resolution = resolution,
        .cell_size = cell_size,
        .origin_x = -8.0,
        .origin_y = -8.0,
        .origin_z = -8.0,
        .iso_level = 0.0,
    };

    var result = try extractor.extract(std.testing.allocator, distances_buf, mesh_params);
    defer result.deinit();

    // A sphere at resolution 16 should produce a meaningful mesh
    try expect(result.vertex_count > 0);
    try expect(result.index_count > 0);
    // Indices should be multiples of 3 (triangles)
    try expectEqual(@as(u32, 0), result.index_count % 3);
    // Vertex data should be 6 floats per vertex
    try expectEqual(@as(usize, result.vertex_count * 6), result.vertices.len);
    // All indices should be valid vertex references
    for (result.indices) |idx| {
        try expect(idx < result.vertex_count);
    }

    // **And it is a SPHERE, not a mesh-shaped pile of numbers.** Surface Nets
    // puts a vertex inside each cell the surface crosses, so every vertex sits
    // within one cell of radius 5 — and its normal points away from the centre.
    var index: usize = 0;
    var radius_sum: f64 = 0;
    while (index < result.vertex_count * 6) : (index += 6) {
        const x = result.vertices[index];
        const y = result.vertices[index + 1];
        const z = result.vertices[index + 2];
        const radius = @sqrt(x * x + y * y + z * z);
        radius_sum += radius;
        try expect(@abs(radius - 5.0) < cell_size * 1.5);

        const normal = [3]f32{ result.vertices[index + 3], result.vertices[index + 4], result.vertices[index + 5] };
        const outward = (x * normal[0] + y * normal[1] + z * normal[2]) / radius;
        try expect(outward > 0.5); // pointing out, not in and not sideways
    }
    const mean_radius = radius_sum / @as(f64, @floatFromInt(result.vertex_count));
    try expect(@abs(mean_radius - 5.0) < 0.25);
}

test "GpuTerrainGenerator full pipeline sphere" {
    const gpu = try GpuTestDevice.shared();

    var gen = try gpu_generator.GpuTerrainGenerator.init(
        gpu.device,
        gpu.queue,
        gpu.instance,
        std.testing.allocator,
        SPHERE_SDF_WGSL,
    );
    defer gen.deinit();

    const params = sdf_core.GeneratorParams{
        .bounds = sdf_core.Bounds{
            .min = .{ -8.0, -8.0, -8.0 },
            .max = .{ 8.0, 8.0, 8.0 },
        },
        .resolution = 16,
        .seed = 42,
    };

    // Test the full GPU mesh path (SDF eval + Surface Nets, no CPU roundtrip)
    var result = try gen.generateMesh(std.testing.allocator, params);
    defer result.deinit();

    try expect(result.vertex_count > 0);
    try expect(result.index_count > 0);
    try expectEqual(@as(u32, 0), result.index_count % 3);

    // Every vertex is on the sphere of radius 5, within a cell — the same
    // assertion as the two-step test above, now through the one-call path that
    // never reads the distance field back to the CPU at all.
    const cell_size: f32 = 16.0 / 15.0;
    var i: usize = 0;
    while (i < result.vertex_count * 6) : (i += 6) {
        const x = result.vertices[i];
        const y = result.vertices[i + 1];
        const z = result.vertices[i + 2];
        try expect(@abs(@sqrt(x * x + y * y + z * z) - 5.0) < cell_size * 1.5);
    }
}

test "GpuTerrainGenerator generate SDF volume" {
    const gpu = try GpuTestDevice.shared();

    var gen = try gpu_generator.GpuTerrainGenerator.init(
        gpu.device,
        gpu.queue,
        gpu.instance,
        std.testing.allocator,
        SPHERE_SDF_WGSL,
    );
    defer gen.deinit();

    const params = sdf_core.GeneratorParams{
        .bounds = sdf_core.Bounds{
            .min = .{ -4.0, -4.0, -4.0 },
            .max = .{ 4.0, 4.0, 4.0 },
        },
        .resolution = 8,
        .seed = 0,
    };

    // Test the Generator interface (GPU eval → CPU readback)
    var volume = try gen.generate(std.testing.allocator, params);
    defer volume.deinit();

    try expectEqual(@as(u32, 8), volume.resolution);
    try expectEqual(@as(usize, 512), volume.distances.len);
    // The bounds are 8 units across over 7 gaps, and `generate` derives the cell
    // size from them — a wrong derivation moves every sample.
    try expectApprox(8.0 / 7.0, volume.cell_size);
    try expectApprox(-4.0, volume.origin[0]);

    // Known values again, this time through the Generator interface: sample
    // (3,3,3) is world −4 + 3·(8/7) = −0.5714 on each axis.
    const center_idx = 3 * 64 + 3 * 8 + 3;
    const center_world = -4.0 + 3.0 * volume.cell_size;
    const center_len = @sqrt(3.0 * center_world * center_world);
    try expectApprox((center_len - 5.0) / volume.cell_size, volume.distances[center_idx]);
    try expect(volume.distances[center_idx] < 0.0); // inside the sphere…

    // …and the corner (−4,−4,−4) is length 6.928 − 5 = 1.928, outside it.
    try expectApprox((@sqrt(3.0 * 16.0) - 5.0) / volume.cell_size, volume.distances[0]);
    try expect(volume.distances[0] > 0.0);
}

test "two runs of the same GPU terrain agree" {
    // A generator whose output drifts between runs cannot be a chunk source:
    // the same seed and bounds have to give the same field and the same
    // geometry, or a streamed world seams. This is the `--digest` rule of
    // docs/TESTING.md applied to the GPU path.
    const gpu = try GpuTestDevice.shared();
    const allocator = std.testing.allocator;

    const params = sdf_core.GeneratorParams{
        .bounds = sdf_core.Bounds{
            .min = .{ -8.0, -8.0, -8.0 },
            .max = .{ 8.0, 8.0, 8.0 },
        },
        .resolution = 16,
        .seed = 42,
    };

    // Two separate generators, so the shader is compiled twice as well.
    var first = try gpu_generator.GpuTerrainGenerator.init(gpu.device, gpu.queue, gpu.instance, allocator, SPHERE_SDF_WGSL);
    defer first.deinit();
    var second = try gpu_generator.GpuTerrainGenerator.init(gpu.device, gpu.queue, gpu.instance, allocator, SPHERE_SDF_WGSL);
    defer second.deinit();

    // The distance field is deterministic to the bit: one thread per cell,
    // writing its own slot.
    var volume_a = try first.generate(allocator, params);
    defer volume_a.deinit();
    var volume_b = try second.generate(allocator, params);
    defer volume_b.deinit();
    try std.testing.expectEqualSlices(f32, volume_a.distances, volume_b.distances);

    var mesh_a = try first.generateMesh(allocator, params);
    defer mesh_a.deinit();
    var mesh_b = try second.generateMesh(allocator, params);
    defer mesh_b.deinit();

    // The MESH is the same geometry, and the same amount of it…
    try expect(mesh_a.vertex_count > 0);
    try expectEqual(mesh_a.vertex_count, mesh_b.vertex_count);
    try expectEqual(mesh_a.index_count, mesh_b.index_count);

    // …but NOT in the same order. Surface Nets compacts its vertices with an
    // `atomicAdd`, so which slot a cell's vertex lands in is decided by the
    // race between workgroups: two runs of this 16³ sphere agree on all 410
    // vertices and disagree on 880 of the 2,460 floats' POSITIONS in the array
    // (measured 2026-09-06). Sorted, they are identical to the bit — so the
    // geometry is reproducible and the byte layout is not, which is exactly
    // what a content-hash cache over `result.vertices` would get wrong.
    const sorted_a = try sortedVertices(allocator, &mesh_a);
    defer allocator.free(sorted_a);
    const sorted_b = try sortedVertices(allocator, &mesh_b);
    defer allocator.free(sorted_b);
    for (sorted_a, sorted_b) |vertex_a, vertex_b| {
        try std.testing.expectEqualSlices(f32, &vertex_a, &vertex_b);
    }

    // Both index buffers describe triangles over their own vertices.
    for (mesh_a.indices) |index| try expect(index < mesh_a.vertex_count);
    for (mesh_b.indices) |index| try expect(index < mesh_b.vertex_count);
}

/// A mesh's vertices as `[position, normal]` sixes, sorted, so two runs can be
/// compared as SETS. Caller owns the result.
fn sortedVertices(allocator: std.mem.Allocator, mesh: *const mesh_compute.GpuMeshResult) ![][6]f32 {
    const out = try allocator.alloc([6]f32, mesh.vertex_count);
    errdefer allocator.free(out);
    for (out, 0..) |*vertex, index| {
        @memcpy(vertex, mesh.vertices[index * 6 ..][0..6]);
    }
    std.mem.sort([6]f32, out, {}, struct {
        fn lessThan(_: void, a: [6]f32, b: [6]f32) bool {
            for (a, b) |left, right| {
                if (left != right) return left < right;
            }
            return false;
        }
    }.lessThan);
    return out;
}

test "GpuTerrainGenerator empty mesh from all-positive SDF" {
    const gpu = try GpuTestDevice.shared();

    // SDF that is positive everywhere (no surface)
    const empty_sdf =
        \\fn sdf_distance(p: vec3f) -> f32 {
        \\    return 100.0;
        \\}
    ;

    var gen = try gpu_generator.GpuTerrainGenerator.init(
        gpu.device,
        gpu.queue,
        gpu.instance,
        std.testing.allocator,
        empty_sdf,
    );
    defer gen.deinit();

    const params = sdf_core.GeneratorParams{
        .bounds = sdf_core.Bounds{
            .min = .{ -4.0, -4.0, -4.0 },
            .max = .{ 4.0, 4.0, 4.0 },
        },
        .resolution = 8,
        .seed = 0,
    };

    var result = try gen.generateMesh(std.testing.allocator, params);
    defer result.deinit();

    // No sign changes → no mesh
    try expectEqual(@as(u32, 0), result.vertex_count);
    try expectEqual(@as(u32, 0), result.index_count);
}

test "a generator cycle gives the shared device back" {
    // The compute path draws on the same device as every render test now
    // (`GpuTestDevice.shared`), so a buffer or a pipeline this file forgets is
    // charged to a later, innocent test (docs/TESTING.md). Four whole generator cycles, and the census has to be where it
    // started.
    const gpu = try GpuTestDevice.shared();
    const allocator = std.testing.allocator;

    // Warm up: shader modules and layouts are built once per process.
    {
        var warm = try gpu_generator.GpuTerrainGenerator.init(gpu.device, gpu.queue, gpu.instance, allocator, SPHERE_SDF_WGSL);
        warm.deinit();
    }
    const guard = headless.CensusGuard.take(gpu.instance);
    for (0..4) |_| {
        var generator = try gpu_generator.GpuTerrainGenerator.init(gpu.device, gpu.queue, gpu.instance, allocator, SPHERE_SDF_WGSL);
        generator.deinit();
    }
    try guard.expectFlat("four GpuTerrainGenerator cycles");
}
