/// GPU compute pipeline abstraction.
///
/// Provides a reusable wrapper for wgpu compute pipelines:
/// - Create from WGSL source
/// - Manage bind group layouts and bind groups
/// - Dispatch workgroups
/// - Read back storage buffer results
///
/// This is the low-level building block for GPU-accelerated terrain,
/// physics, and any other massively parallel workload.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const gpu_errors = @import("gpu_errors.zig");

/// A compiled compute pipeline ready for dispatch.
pub const ComputePipeline = struct {
    handle: wgpu.WGPUComputePipeline,
    bind_group_layout: wgpu.WGPUBindGroupLayout,
    device: wgpu.WGPUDevice,

    /// Create a compute pipeline from WGSL shader source.
    pub fn init(
        device: wgpu.WGPUDevice,
        label: []const u8,
        shader_source: []const u8,
        entry_point: []const u8,
        bind_group_layout_entries: []const wgpu.WGPUBindGroupLayoutEntry,
    ) ComputePipeline {
        // Shader module
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = wgpu.WGPUStringView{ .data = shader_source.ptr, .length = shader_source.len },
        };
        const shader_desc = wgpu.WGPUShaderModuleDescriptor{
            .nextInChain = @ptrCast(&wgsl),
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        };
        const shader = pipeline_share.shaderModule(device, &shader_desc);

        // Bind group layout
        const bgl_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
            .entryCount = bind_group_layout_entries.len,
            .entries = bind_group_layout_entries.ptr,
        };
        const bind_group_layout = pipeline_share.bindGroupLayout(device, &bgl_desc);

        // Pipeline layout
        const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
            .bindGroupLayoutCount = 1,
            .bindGroupLayouts = &bind_group_layout,
        };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);

        // Compute pipeline
        const compute_desc = wgpu.WGPUComputePipelineDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
            .layout = pipeline_layout,
            .compute = .{
                .nextInChain = null,
                .module = shader,
                .entryPoint = wgpu.WGPUStringView{ .data = entry_point.ptr, .length = entry_point.len },
                .constantCount = 0,
                .constants = null,
            },
        };
        const handle = pipeline_share.computePipeline(device, &compute_desc);

        // Release intermediaries (pipeline retains references)
        pipeline_share.releaseShaderModule(shader);
        pipeline_share.releasePipelineLayout(pipeline_layout);

        return .{
            .handle = handle,
            .bind_group_layout = bind_group_layout,
            .device = device,
        };
    }

    /// Create a bind group for this pipeline.
    pub fn createBindGroup(self: *const ComputePipeline, entries: []const wgpu.WGPUBindGroupEntry) wgpu.WGPUBindGroup {
        const desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "compute_bg", .length = 10 },
            .layout = self.bind_group_layout,
            .entryCount = entries.len,
            .entries = entries.ptr,
        };
        return wgpu.wgpuDeviceCreateBindGroup(self.device, &desc);
    }

    pub fn deinit(self: *ComputePipeline) void {
        pipeline_share.releaseBindGroupLayout(self.bind_group_layout);
        pipeline_share.releaseComputePipeline(self.handle);
    }
};

/// Encode and submit a compute dispatch.
pub const ComputePass = struct {
    /// Encode a compute dispatch into a command encoder.
    /// Call beginPass() → setBindGroup() → dispatch() → end() → submit().
    pub fn dispatch(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        pipeline: *const ComputePipeline,
        bind_group: wgpu.WGPUBindGroup,
        workgroups_x: u32,
        workgroups_y: u32,
        workgroups_z: u32,
    ) void {
        const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "compute_enc", .length = 11 },
        };
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &encoder_desc);

        const pass_desc = wgpu.WGPUComputePassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "compute_pass", .length = 12 },
            .timestampWrites = null,
        };
        const pass = wgpu.wgpuCommandEncoderBeginComputePass(encoder, &pass_desc);

        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline.handle);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, bind_group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, workgroups_x, workgroups_y, workgroups_z);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);

        submit.submitEncoder(queue, encoder, "compute_cmd");
    }

    /// Dispatch with a copy from a storage buffer to a mappable readback buffer.
    /// Returns after the copy is submitted (does not wait for GPU completion).
    /// A copy dropped after a GPU error (`submit.submitEncoder`) leaves
    /// `dst_buffer` as it was; after a lost device `mapBufferSync` gives null.
    pub fn dispatchAndCopy(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        pipeline: *const ComputePipeline,
        bind_group: wgpu.WGPUBindGroup,
        workgroups_x: u32,
        workgroups_y: u32,
        workgroups_z: u32,
        src_buffer: wgpu.WGPUBuffer,
        dst_buffer: wgpu.WGPUBuffer,
        copy_size: u64,
    ) void {
        const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "compute_enc", .length = 11 },
        };
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &encoder_desc);

        // Compute pass
        const pass_desc = wgpu.WGPUComputePassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "compute_pass", .length = 12 },
            .timestampWrites = null,
        };
        const pass = wgpu.wgpuCommandEncoderBeginComputePass(encoder, &pass_desc);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline.handle);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, bind_group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, workgroups_x, workgroups_y, workgroups_z);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);

        // Copy storage → readback
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, src_buffer, 0, dst_buffer, 0, copy_size);

        submit.submitEncoder(queue, encoder, "compute_cmd");
    }
};

/// Create a storage buffer (read/write from compute shader, copyable for readback).
pub fn createStorageBuffer(device: wgpu.WGPUDevice, label: []const u8, size: u64) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopySrc | wgpu.WGPUBufferUsage_CopyDst,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    };
    return wgpu.wgpuDeviceCreateBuffer(device, &desc);
}

/// Create a readback buffer (mappable for CPU read after copy).
pub fn createReadbackBuffer(device: wgpu.WGPUDevice, label: []const u8, size: u64) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    };
    return wgpu.wgpuDeviceCreateBuffer(device, &desc);
}

/// Create a uniform buffer for compute parameters.
pub fn createUniformBuffer(device: wgpu.WGPUDevice, label: []const u8, data: []const u8) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
        .size = data.len,
        .mappedAtCreation = @intFromBool(true),
    };
    const handle = wgpu.wgpuDeviceCreateBuffer(device, &desc);
    const mapped = wgpu.wgpuBufferGetMappedRange(handle, 0, data.len);
    if (mapped) |ptr| {
        const dest: [*]u8 = @ptrCast(ptr);
        @memcpy(dest[0..data.len], data);
    }
    wgpu.wgpuBufferUnmap(handle);
    return handle;
}

/// Map a buffer for reading and block until ready.
/// Returns a slice of the mapped data. Caller must call `wgpuBufferUnmap` after reading.
/// Null when the device was lost (nothing is waited on) or the map failed:
/// wgpu-native's `wgpuBufferGetConstMappedRange` of a buffer that is not
/// mapped is fatal, so it is asked only after a map that succeeded.
pub fn mapBufferSync(instance: wgpu.WGPUInstance, buffer: wgpu.WGPUBuffer, size: u64) ?[*]const u8 {
    if (gpu_errors.deviceLost()) return null;
    const Mapping = struct { done: bool = false, status: wgpu.WGPUMapAsyncStatus = wgpu.WGPUMapAsyncStatus_Error };
    var mapping: Mapping = .{};
    _ = wgpu.wgpuBufferMapAsync(buffer, wgpu.WGPUMapMode_Read, 0, size, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn cb(
                status: wgpu.WGPUMapAsyncStatus,
                _: wgpu.WGPUStringView,
                userdata1: ?*anyopaque,
                _: ?*anyopaque,
            ) callconv(.c) void {
                const out: *Mapping = @ptrCast(@alignCast(userdata1));
                out.* = .{ .done = true, .status = status };
            }
        }.cb,
        .userdata1 = @ptrCast(&mapping),
        .userdata2 = null,
    });

    // Poll until mapping completes
    while (!mapping.done) {
        wgpu.wgpuInstanceProcessEvents(instance);
    }
    if (mapping.status != wgpu.WGPUMapAsyncStatus_Success) return null;

    const ptr = wgpu.wgpuBufferGetConstMappedRange(buffer, 0, size);
    if (ptr) |p| {
        return @ptrCast(p);
    }
    return null;
}

/// Helper: create a storage buffer binding layout entry.
pub fn storageBufferEntry(binding: u32, read_only: bool) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Compute;
    entry.buffer.type = if (read_only) wgpu.WGPUBufferBindingType_ReadOnlyStorage else wgpu.WGPUBufferBindingType_Storage;
    return entry;
}

/// Helper: create a uniform buffer binding layout entry.
pub fn uniformBufferEntry(binding: u32) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Compute;
    entry.buffer.type = wgpu.WGPUBufferBindingType_Uniform;
    return entry;
}

/// Helper: create a bind group entry for a buffer.
pub fn bufferBindGroupEntry(binding: u32, buffer: wgpu.WGPUBuffer, size: u64) wgpu.WGPUBindGroupEntry {
    return .{
        .nextInChain = null,
        .binding = binding,
        .buffer = buffer,
        .offset = 0,
        .size = size,
        .sampler = null,
        .textureView = null,
    };
}

/// **Every wgpu validation error raised between `push` and `pop`, counted** —
/// the bracket that turns an aborted process into a red test.
///
/// zigame's devices pass `callback = null` for uncaptured errors and
/// wgpu-native's default handler ABORTS: a bad WGSL string, a texture the
/// device refuses, a binding that does not match its layout — each one is a
/// Rust panic and an exit code, never a failing test with a name. Inside an
/// error scope the same failure is a number this returns.
///
/// It is also the only way to ASSERT a compile: `wgpuDeviceCreateShaderModule`
/// answers a broken shader with a non-null handle, so `orelse` never fires and
/// the pipeline built from it looks fine until it runs.
///
/// ```zig
/// const scope = ErrorScope.push(gpu.device, gpu.instance);
/// var evaluator = try SdfEvaluator.init(gpu.device, gpu.queue, gpu.instance, allocator, wgsl);
/// defer evaluator.deinit();
/// try std.testing.expectEqual(@as(usize, 0), scope.pop());
/// ```
///
/// `editor/chrome_tests.zig` keeps its own copy for the capacity probe it was
/// written for; this one is the shared door for everything else, tests and
/// production alike (`procgen/gpu/sdf_compute.zig` builds the user's shader
/// inside one so a typo in their WGSL is an error value, not a dead process).
pub const ErrorScope = struct {
    device: wgpu.WGPUDevice,
    instance: wgpu.WGPUInstance,

    /// Start counting validation errors on `device`.
    pub fn push(device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance) ErrorScope {
        wgpu.wgpuDevicePushErrorScope(device, wgpu.WGPUErrorFilter_Validation);
        return .{ .device = device, .instance = instance };
    }

    const Reply = struct { errors: usize = 0, settled: bool = false };

    /// Stop counting and answer how many there were, printing each message —
    /// the message is the whole value of a red shader test.
    pub fn pop(self: ErrorScope) usize {
        var reply: Reply = .{};
        _ = wgpu.wgpuDevicePopErrorScope(self.device, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
            .callback = &struct {
                fn cb(
                    _: wgpu.WGPUPopErrorScopeStatus,
                    error_type: wgpu.WGPUErrorType,
                    message: wgpu.WGPUStringView,
                    userdata1: ?*anyopaque,
                    _: ?*anyopaque,
                ) callconv(.c) void {
                    const out: *Reply = @ptrCast(@alignCast(userdata1));
                    out.settled = true;
                    if (error_type == wgpu.WGPUErrorType_NoError) return;
                    out.errors += 1;
                    const text: []const u8 = if (message.data) |data| data[0..message.length] else "(no message)";
                    std.debug.print("wgpu validation error: {s}\n", .{text});
                }
            }.cb,
            .userdata1 = @ptrCast(&reply),
            .userdata2 = null,
        });
        var polls: u32 = 0;
        while (!reply.settled and polls < 4096) : (polls += 1) {
            wgpu.wgpuInstanceProcessEvents(self.instance);
        }
        return reply.errors;
    }
};

test {
    _ = @import("compute_tests.zig");
}
