/// GPU-accelerated SDF evaluation.
///
/// Dispatches a user-provided SDF function (WGSL) over a 3D grid on the GPU.
/// The user writes a WGSL function `fn sdf_distance(p: vec3f) -> f32` and
/// the engine handles grid dispatch, buffer management, and readback.
///
/// This is the GPU equivalent of the CPU `Generator` interface.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("../../gpu/compute.zig");
const gpu_errors = @import("../../gpu/gpu_errors.zig");
const log = @import("../../util/log.zig").scoped(.procgen);

/// SDF evaluation parameters matching the GPU uniform layout.
/// Must be kept in sync with `shaders/compute/sdf_eval.wgsl`.
pub const GpuSdfParams = extern struct {
    origin_x: f32,
    origin_y: f32,
    origin_z: f32,
    cell_size: f32,
    resolution: u32,
    seed: i32,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(GpuSdfParams) == 32);
}

/// Prelude WGSL that the engine prepends to the user's SDF function.
pub const SDF_EVAL_PRELUDE = @embedFile("../../shaders/compute/sdf_eval.wgsl");

/// GPU SDF evaluator — dispatches an SDF function over a 3D grid.
pub const SdfEvaluator = struct {
    pipeline: compute.ComputePipeline,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    instance: wgpu.WGPUInstance,

    /// Create an SDF evaluator from user WGSL.
    ///
    /// `sdf_wgsl` defines `fn sdf_distance(p: vec3f) -> f32` and nothing else is
    /// required of it: this prepends the evaluation prelude
    /// (`composeSdfShader`), which is what declares the bindings, the grid
    /// arithmetic and the `main` entry point. **Pass the user's function, not a
    /// composed shader** — a composed one comes back with two preludes and two
    /// `main`s, which is a loud WGSL error rather than a quiet one.
    ///
    /// `allocator` holds the composed source only until the shader module is
    /// built (wgpu parses the WGSL inside `wgpuDeviceCreateShaderModule`), so
    /// nothing is retained past this call.
    ///
    /// ⚠ This used to call a private `composeShader` that **discarded its
    /// argument and returned the prelude alone** ("for now, the caller must
    /// pre-concatenate"), so every evaluator compiled a shader with no
    /// `sdf_distance` in it and wgpu aborted the process on the uncaptured
    /// error. It went unnoticed because the eight tests over this file were in
    /// no test root (docs/TESTING.md -> "A test file nobody imports").
    pub fn init(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        instance: wgpu.WGPUInstance,
        allocator: std.mem.Allocator,
        sdf_wgsl: []const u8,
    ) !SdfEvaluator {
        // Compose full shader: user SDF function + engine dispatch prelude.
        // The user function comes first so the prelude's main() can call it.
        const full_shader = try composeSdfShader(allocator, sdf_wgsl);
        defer allocator.free(full_shader);

        const layout_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            compute.uniformBufferEntry(0), // params
            compute.storageBufferEntry(1, false), // distances (rw)
        };

        // **The WGSL is the user's, so it can be wrong** — and wgpu answers a
        // broken shader with a NON-NULL module and an *uncaptured* error, which
        // its default handler turns into an aborted process (a Rust panic and an
        // exit code, never a diagnostic anyone can catch). Heard by this thread
        // the same typo is `error.ShaderCompileFailed`, which is what lets
        // `TerrainBackend` fall back to the CPU instead of taking the host down.
        var errors: gpu_errors.Aside = .{};
        errors.begin();
        var pipeline = compute.ComputePipeline.init(
            device,
            "sdf_eval",
            full_shader,
            "main",
            &layout_entries,
        );
        errors.end();
        if (errors.len > 0) {
            log.warn("the shader of a shape does not compile, so the processor works it out: {s}", .{errors.message()});
            pipeline.deinit();
            return error.ShaderCompileFailed;
        }

        return .{
            .pipeline = pipeline,
            .device = device,
            .queue = queue,
            .instance = instance,
        };
    }

    /// Evaluate the SDF over a 3D grid. Returns distance values.
    ///
    /// This dispatches the compute shader and reads back results synchronously.
    /// For async usage, use `dispatchAsync` + poll.
    pub fn evaluate(
        self: *const SdfEvaluator,
        allocator: std.mem.Allocator,
        params: GpuSdfParams,
    ) ![]f32 {
        const resolution = params.resolution;
        const total = @as(u64, resolution) * resolution * resolution;
        const distances_size = total * @sizeOf(f32);

        // Create buffers
        const params_buf = compute.createUniformBuffer(
            self.device,
            "sdf_params",
            std.mem.asBytes(&params),
        );
        defer wgpu.wgpuBufferRelease(params_buf);

        const distances_buf = compute.createStorageBuffer(self.device, "sdf_distances", distances_size);
        defer wgpu.wgpuBufferRelease(distances_buf);

        const readback_buf = compute.createReadbackBuffer(self.device, "sdf_readback", distances_size);
        defer wgpu.wgpuBufferRelease(readback_buf);

        // Bind group
        const entries = [_]wgpu.WGPUBindGroupEntry{
            compute.bufferBindGroupEntry(0, params_buf, @sizeOf(GpuSdfParams)),
            compute.bufferBindGroupEntry(1, distances_buf, distances_size),
        };
        const bind_group = self.pipeline.createBindGroup(&entries);
        defer wgpu.wgpuBindGroupRelease(bind_group);

        // Dispatch — workgroup size is 4x4x4, so we need ceil(res/4) groups per axis
        const wg = (resolution + 3) / 4;
        compute.ComputePass.dispatchAndCopy(
            self.device,
            self.queue,
            &self.pipeline,
            bind_group,
            wg,
            wg,
            wg,
            distances_buf,
            readback_buf,
            distances_size,
        );

        // Map and read back
        const mapped_ptr = compute.mapBufferSync(self.instance, readback_buf, distances_size) orelse
            return error.MapFailed;

        // Copy into owned allocation
        const result = try allocator.alloc(f32, @intCast(total));
        const src: [*]const f32 = @ptrCast(@alignCast(mapped_ptr));
        @memcpy(result, src[0..@intCast(total)]);

        wgpu.wgpuBufferUnmap(readback_buf);
        return result;
    }

    pub fn deinit(self: *SdfEvaluator) void {
        self.pipeline.deinit();
    }
};

/// Compose shader source at runtime: user SDF function + engine prelude.
/// Caller owns the returned slice.
pub fn composeSdfShader(allocator: std.mem.Allocator, user_sdf: []const u8) ![]u8 {
    const total_len = user_sdf.len + 1 + SDF_EVAL_PRELUDE.len;
    const buf = try allocator.alloc(u8, total_len);
    @memcpy(buf[0..user_sdf.len], user_sdf);
    buf[user_sdf.len] = '\n';
    @memcpy(buf[user_sdf.len + 1 ..], SDF_EVAL_PRELUDE);
    return buf;
}

test {
    _ = @import("sdf_compute_tests.zig");
}
