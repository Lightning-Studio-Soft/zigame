/// GPU buffer management with auto-growth (similar to ic3d's DynBuffer).
const std = @import("std");
const wgpu = @import("wgpu");

pub const Buffer = struct {
    handle: wgpu.WGPUBuffer,
    size: u64,
    usage: wgpu.WGPUBufferUsage,

    /// Create a GPU buffer with initial data.
    pub fn initWithData(device: wgpu.WGPUDevice, label: []const u8, usage: wgpu.WGPUBufferUsage, data: []const u8) Buffer {
        const desc = wgpu.WGPUBufferDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
            .usage = usage | wgpu.WGPUBufferUsage_CopyDst,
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

        return .{
            .handle = handle,
            .size = data.len,
            .usage = usage,
        };
    }

    /// Create an empty GPU buffer.
    pub fn initEmpty(device: wgpu.WGPUDevice, label: []const u8, usage: wgpu.WGPUBufferUsage, size: u64) Buffer {
        const desc = wgpu.WGPUBufferDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
            .usage = usage | wgpu.WGPUBufferUsage_CopyDst,
            .size = size,
            .mappedAtCreation = @intFromBool(false),
        };
        const handle = wgpu.wgpuDeviceCreateBuffer(device, &desc);
        return .{
            .handle = handle,
            .size = size,
            .usage = usage,
        };
    }

    /// Write new data to the buffer via queue.
    pub fn write(self: *Buffer, queue: wgpu.WGPUQueue, offset: u64, data: []const u8) void {
        wgpu.wgpuQueueWriteBuffer(self.handle, queue, offset, data.ptr, data.len);
    }

    pub fn deinit(self: *Buffer) void {
        wgpu.wgpuBufferRelease(self.handle);
    }
};
