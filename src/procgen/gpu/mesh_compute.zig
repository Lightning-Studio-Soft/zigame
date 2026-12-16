/// GPU-accelerated Surface Nets mesh extraction.
///
/// Takes an SDF distance buffer (from `SdfEvaluator` or any source) and
/// extracts a mesh entirely on the GPU using two compute passes:
/// 1. Identify surface cells, compute vertex positions + normals
/// 2. Emit triangle indices connecting adjacent surface cells
///
/// The result can either be read back to CPU (for physics/CPU-side use) or
/// kept in GPU buffers for direct rendering (zero-copy path).
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("../../gpu/compute.zig");

/// Mesh extraction parameters matching the GPU uniform layout.
/// Must be kept in sync with `shaders/compute/surface_nets.wgsl`.
pub const GpuMeshParams = extern struct {
    origin_x: f32,
    origin_y: f32,
    origin_z: f32,
    cell_size: f32,
    resolution: u32,
    iso_level: f32,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
};

comptime {
    // The layout `surface_nets.wgsl`'s `MeshParams` has, field for field.
    //
    // ⚠ The SIZE assert alone is not the guard, and this is what that cost:
    // the struct was 32 bytes and matched a WGSL struct of 48, because a
    // `vec3f` is 16-byte aligned and `origin` sat behind two scalars. wgpu
    // refused every bind group ("bound with size 32 where the shader expects
    // 48") and its default handler ABORTED the process — on six tests that had
    // never run, in a file no test root imported (docs/TESTING.md ->
    // "A test file nobody imports").
    std.debug.assert(@sizeOf(GpuMeshParams) == 32);
    std.debug.assert(@offsetOf(GpuMeshParams, "origin_x") == 0);
    std.debug.assert(@offsetOf(GpuMeshParams, "cell_size") == 12);
    std.debug.assert(@offsetOf(GpuMeshParams, "resolution") == 16);
    std.debug.assert(@offsetOf(GpuMeshParams, "iso_level") == 20);
}

/// Surface Nets WGSL source (both passes in one module).
const SURFACE_NETS_WGSL = @embedFile("../../shaders/compute/surface_nets.wgsl");

/// Result of GPU mesh extraction — vertex and index data.
pub const GpuMeshResult = struct {
    /// Interleaved vertex data: [pos_x, pos_y, pos_z, normal_x, normal_y, normal_z] per vertex.
    vertices: []f32,
    /// Triangle indices.
    indices: []u32,
    /// Number of vertices produced.
    vertex_count: u32,
    /// Number of indices produced.
    index_count: u32,

    allocator: std.mem.Allocator,

    pub fn deinit(self: *GpuMeshResult) void {
        self.allocator.free(self.vertices);
        self.allocator.free(self.indices);
    }
};

/// GPU mesh extractor — extracts meshes from SDF distance buffers.
pub const MeshExtractor = struct {
    vertex_pipeline: compute.ComputePipeline,
    triangle_pipeline: compute.ComputePipeline,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    instance: wgpu.WGPUInstance,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, instance: wgpu.WGPUInstance) MeshExtractor {
        const layout_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            compute.uniformBufferEntry(0), // params
            compute.storageBufferEntry(1, true), // distances (read-only)
            compute.storageBufferEntry(2, false), // vertices (rw)
            compute.storageBufferEntry(3, false), // indices (rw)
            compute.storageBufferEntry(4, false), // counters (rw)
            compute.storageBufferEntry(5, false), // cell_vertex_map (rw)
        };

        const vertex_pipeline = compute.ComputePipeline.init(
            device,
            "surface_nets_vertices",
            SURFACE_NETS_WGSL,
            "count_vertices",
            &layout_entries,
        );

        const triangle_pipeline = compute.ComputePipeline.init(
            device,
            "surface_nets_triangles",
            SURFACE_NETS_WGSL,
            "emit_triangles",
            &layout_entries,
        );

        return .{
            .vertex_pipeline = vertex_pipeline,
            .triangle_pipeline = triangle_pipeline,
            .device = device,
            .queue = queue,
            .instance = instance,
        };
    }

    /// Extract mesh from an SDF distance buffer.
    ///
    /// `distances_buf` must be a storage buffer containing resolution^3 f32 values.
    /// Returns vertex + index data read back to CPU.
    pub fn extract(
        self: *const MeshExtractor,
        allocator: std.mem.Allocator,
        distances_buf: wgpu.WGPUBuffer,
        params: GpuMeshParams,
    ) !GpuMeshResult {
        const resolution = params.resolution;
        const total_cells = @as(u64, resolution) * resolution * resolution;

        // Conservative max estimates
        const max_vertices = total_cells / 2; // at most ~half the cells have sign changes
        const max_indices = max_vertices * 6; // each vertex can produce ~6 indices (2 tris)

        const vertices_size = max_vertices * 6 * @sizeOf(f32); // 6 floats per vertex
        const indices_size = max_indices * @sizeOf(u32);
        const counters_size: u64 = 2 * @sizeOf(u32); // [vertex_count, index_count]
        const map_size = total_cells * @sizeOf(u32);

        // Create GPU buffers
        const params_buf = compute.createUniformBuffer(self.device, "mesh_params", std.mem.asBytes(&params));
        defer wgpu.wgpuBufferRelease(params_buf);

        const vertices_buf = compute.createStorageBuffer(self.device, "mesh_vertices", vertices_size);
        defer wgpu.wgpuBufferRelease(vertices_buf);

        const indices_buf = compute.createStorageBuffer(self.device, "mesh_indices", indices_size);
        defer wgpu.wgpuBufferRelease(indices_buf);

        const counters_buf = compute.createStorageBuffer(self.device, "mesh_counters", counters_size);
        defer wgpu.wgpuBufferRelease(counters_buf);

        const cell_map_buf = compute.createStorageBuffer(self.device, "cell_map", map_size);
        defer wgpu.wgpuBufferRelease(cell_map_buf);

        // Zero the counters
        const zero_counters = [2]u32{ 0, 0 };
        wgpu.wgpuQueueWriteBuffer(self.queue, counters_buf, 0, &zero_counters, counters_size);

        // Bind group (shared between both passes)
        const entries = [_]wgpu.WGPUBindGroupEntry{
            compute.bufferBindGroupEntry(0, params_buf, @sizeOf(GpuMeshParams)),
            compute.bufferBindGroupEntry(1, distances_buf, total_cells * @sizeOf(f32)),
            compute.bufferBindGroupEntry(2, vertices_buf, vertices_size),
            compute.bufferBindGroupEntry(3, indices_buf, indices_size),
            compute.bufferBindGroupEntry(4, counters_buf, counters_size),
            compute.bufferBindGroupEntry(5, cell_map_buf, map_size),
        };
        const bind_group = self.vertex_pipeline.createBindGroup(&entries);
        defer wgpu.wgpuBindGroupRelease(bind_group);

        const wg = (resolution + 3) / 4;

        // Pass 1: Count vertices + compute positions
        compute.ComputePass.dispatch(
            self.device,
            self.queue,
            &self.vertex_pipeline,
            bind_group,
            wg,
            wg,
            wg,
        );

        // Pass 2: Emit triangles
        compute.ComputePass.dispatch(
            self.device,
            self.queue,
            &self.triangle_pipeline,
            bind_group,
            wg,
            wg,
            wg,
        );

        // Read back counters to know actual sizes
        const counters_readback = compute.createReadbackBuffer(self.device, "counters_rb", counters_size);
        defer wgpu.wgpuBufferRelease(counters_readback);

        // Copy counters
        {
            const enc_desc = wgpu.WGPUCommandEncoderDescriptor{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "copy_enc", .length = 8 },
            };
            const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &enc_desc);
            wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, counters_buf, 0, counters_readback, 0, counters_size);
            const cmd_desc = wgpu.WGPUCommandBufferDescriptor{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "copy_cmd", .length = 8 },
            };
            const cmd = wgpu.wgpuCommandEncoderFinish(encoder, &cmd_desc);
            wgpu.wgpuQueueSubmit(self.queue, 1, &cmd);
            wgpu.wgpuCommandBufferRelease(cmd);
            wgpu.wgpuCommandEncoderRelease(encoder);
        }

        // Map counters
        const counters_ptr = compute.mapBufferSync(self.instance, counters_readback, counters_size) orelse
            return error.MapFailed;
        const counter_data: *const [2]u32 = @ptrCast(@alignCast(counters_ptr));
        const vertex_count = counter_data[0];
        const index_count = counter_data[1];
        wgpu.wgpuBufferUnmap(counters_readback);

        if (vertex_count == 0 or index_count == 0) {
            return GpuMeshResult{
                .vertices = try allocator.alloc(f32, 0),
                .indices = try allocator.alloc(u32, 0),
                .vertex_count = 0,
                .index_count = 0,
                .allocator = allocator,
            };
        }

        // Read back actual vertex and index data
        const actual_vert_size = @as(u64, vertex_count) * 6 * @sizeOf(f32);
        const actual_idx_size = @as(u64, index_count) * @sizeOf(u32);

        const vert_readback = compute.createReadbackBuffer(self.device, "vert_rb", actual_vert_size);
        defer wgpu.wgpuBufferRelease(vert_readback);

        const idx_readback = compute.createReadbackBuffer(self.device, "idx_rb", actual_idx_size);
        defer wgpu.wgpuBufferRelease(idx_readback);

        {
            const enc_desc = wgpu.WGPUCommandEncoderDescriptor{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "mesh_copy", .length = 9 },
            };
            const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &enc_desc);
            wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, vertices_buf, 0, vert_readback, 0, actual_vert_size);
            wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, indices_buf, 0, idx_readback, 0, actual_idx_size);
            const cmd_desc = wgpu.WGPUCommandBufferDescriptor{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "mesh_cmd", .length = 8 },
            };
            const cmd = wgpu.wgpuCommandEncoderFinish(encoder, &cmd_desc);
            wgpu.wgpuQueueSubmit(self.queue, 1, &cmd);
            wgpu.wgpuCommandBufferRelease(cmd);
            wgpu.wgpuCommandEncoderRelease(encoder);
        }

        // Map vertices
        const vert_ptr = compute.mapBufferSync(self.instance, vert_readback, actual_vert_size) orelse
            return error.MapFailed;
        const vertices = try allocator.alloc(f32, @as(usize, vertex_count) * 6);
        const vert_src: [*]const f32 = @ptrCast(@alignCast(vert_ptr));
        @memcpy(vertices, vert_src[0 .. @as(usize, vertex_count) * 6]);
        wgpu.wgpuBufferUnmap(vert_readback);

        // Map indices
        const idx_ptr = compute.mapBufferSync(self.instance, idx_readback, actual_idx_size) orelse {
            allocator.free(vertices);
            return error.MapFailed;
        };
        const index_data = try allocator.alloc(u32, index_count);
        const idx_src: [*]const u32 = @ptrCast(@alignCast(idx_ptr));
        @memcpy(index_data, idx_src[0..index_count]);
        wgpu.wgpuBufferUnmap(idx_readback);

        return GpuMeshResult{
            .vertices = vertices,
            .indices = index_data,
            .vertex_count = vertex_count,
            .index_count = index_count,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *MeshExtractor) void {
        self.vertex_pipeline.deinit();
        self.triangle_pipeline.deinit();
    }
};

test {
    _ = @import("mesh_compute_tests.zig");
}
