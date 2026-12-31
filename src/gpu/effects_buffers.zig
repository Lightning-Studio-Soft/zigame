//! **Room on the graphics card for what plays** (docs/EFFECTS.md -> "How it
//! runs"): one buffer for each kind of thing the effects' passes read, grown
//! when it is full, and the stretches of it that are taken. Beside them the
//! few lines every one of those passes would say again: a binding's kind, a
//! group, a pass.
const std = @import("std");
const wgpu = @import("wgpu");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");

const Allocator = std.mem.Allocator;

/// Which stretches of a buffer are taken, in whole units: first fit, and
/// neighbours that are given back become one.
pub const Ranges = struct {
    /// The free stretches before `end`, by where they begin.
    free: std.ArrayList(Range) = .empty,
    /// Nothing from here on is taken.
    end: u32 = 0,
    taken: u32 = 0,
    /// Stretches out: `free` has room for each of them to come back.
    lent: usize = 0,

    const Range = struct { first: u32, count: u32 };

    pub fn deinit(self: *Ranges, allocator: Allocator) void {
        self.free.deinit(allocator);
        self.* = .{};
    }

    /// `count` units in a row; where they begin.
    pub fn take(self: *Ranges, allocator: Allocator, count: u32) error{OutOfMemory}!u32 {
        std.debug.assert(count > 0);
        try self.free.ensureTotalCapacity(allocator, self.lent + 2);
        self.lent += 1;
        self.taken += count;
        for (self.free.items, 0..) |*range, index| {
            if (range.count < count) continue;
            const first = range.first;
            range.first += count;
            range.count -= count;
            if (range.count == 0) _ = self.free.orderedRemove(index);
            return first;
        }
        const first = self.end;
        self.end += count;
        return first;
    }

    /// Give back what `take` gave.
    pub fn give(self: *Ranges, first: u32, count: u32) void {
        self.lent -= 1;
        self.taken -= count;
        var index: usize = 0;
        while (index < self.free.items.len and self.free.items[index].first < first) index += 1;
        const joins_before = index > 0 and self.free.items[index - 1].first + self.free.items[index - 1].count == first;
        const joins_after = index < self.free.items.len and first + count == self.free.items[index].first;
        if (joins_before and joins_after) {
            self.free.items[index - 1].count += count + self.free.items[index].count;
            _ = self.free.orderedRemove(index);
        } else if (joins_before) {
            self.free.items[index - 1].count += count;
        } else if (joins_after) {
            self.free.items[index].first = first;
            self.free.items[index].count += count;
        } else self.free.insertAssumeCapacity(index, .{ .first = first, .count = count });
        // The last stretch before the end is part of the end again.
        const last = &self.free.items[self.free.items.len - 1];
        if (last.first + last.count == self.end) {
            self.end = last.first;
            self.free.items.len -= 1;
        }
    }
};

/// A buffer that is made larger when more is asked of it.
pub const Growing = struct {
    label: []const u8,
    usage: wgpu.WGPUBufferUsage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst | wgpu.WGPUBufferUsage_CopySrc,
    /// The least it is made with, so a binding is never empty.
    least: u64 = 4096,
    handle: wgpu.WGPUBuffer = null,
    size: u64 = 0,

    pub fn deinit(self: *Growing) void {
        if (self.handle) |handle| wgpu.wgpuBufferRelease(handle);
        self.handle = null;
        self.size = 0;
    }

    /// Room for `bytes`. True when the buffer is another than before, and the
    /// groups that name it have to be made again. With `keep`, what the old
    /// one held is copied over, ahead of whatever that queue is given next.
    pub fn ensure(self: *Growing, device: wgpu.WGPUDevice, bytes: u64, keep: ?wgpu.WGPUQueue) bool {
        if (self.handle != null and bytes <= self.size) return false;
        var size = @max(self.least, self.size);
        while (size < bytes) size *= 2;
        const made = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .nextInChain = null,
            .label = view(self.label),
            .usage = self.usage,
            .size = size,
            .mappedAtCreation = @intFromBool(false),
        });
        if (self.handle) |old| {
            if (keep) |queue| {
                const encoder = newEncoder(device, self.label);
                wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, old, 0, made, 0, self.size);
                submitKept(queue, encoder, self.label);
            }
            // The copy holds on to it until it has run.
            wgpu.wgpuBufferRelease(old);
        }
        self.handle = made;
        self.size = size;
        return true;
    }

    pub fn write(self: *const Growing, queue: wgpu.WGPUQueue, offset: u64, bytes: []const u8) void {
        if (bytes.len == 0) return;
        wgpu.wgpuQueueWriteBuffer(queue, self.handle, offset, bytes.ptr, bytes.len);
    }
};

pub fn view(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

/// What a binding holds, for a layout.
pub const Kind = enum { read, write, uniform, moving_uniform, depth, picture, pictures, volume, volume_out, linear, compare, shadows, shadow_cubes };

/// One binding of a layout, seen by `stages`.
pub fn binding(number: u32, stages: wgpu.WGPUShaderStage, kind: Kind) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = number;
    entry.visibility = stages;
    switch (kind) {
        .read => entry.buffer.type = wgpu.WGPUBufferBindingType_ReadOnlyStorage,
        .write => entry.buffer.type = wgpu.WGPUBufferBindingType_Storage,
        .uniform => entry.buffer.type = wgpu.WGPUBufferBindingType_Uniform,
        .moving_uniform => {
            entry.buffer.type = wgpu.WGPUBufferBindingType_Uniform;
            entry.buffer.hasDynamicOffset = @intFromBool(true);
        },
        .depth, .shadows, .shadow_cubes => {
            entry.texture.sampleType = wgpu.WGPUTextureSampleType_Depth;
            entry.texture.viewDimension = switch (kind) {
                .depth => wgpu.WGPUTextureViewDimension_2D,
                .shadows => wgpu.WGPUTextureViewDimension_2DArray,
                else => wgpu.WGPUTextureViewDimension_CubeArray,
            };
        },
        .picture, .pictures => {
            entry.texture.sampleType = wgpu.WGPUTextureSampleType_Float;
            entry.texture.viewDimension = if (kind == .picture) wgpu.WGPUTextureViewDimension_2D else wgpu.WGPUTextureViewDimension_2DArray;
        },
        .volume => {
            entry.texture.sampleType = wgpu.WGPUTextureSampleType_Float;
            entry.texture.viewDimension = wgpu.WGPUTextureViewDimension_3D;
        },
        .volume_out => {
            entry.storageTexture.access = wgpu.WGPUStorageTextureAccess_WriteOnly;
            entry.storageTexture.format = wgpu.WGPUTextureFormat_RGBA16Float;
            entry.storageTexture.viewDimension = wgpu.WGPUTextureViewDimension_3D;
        },
        .linear => entry.sampler.type = wgpu.WGPUSamplerBindingType_Filtering,
        .compare => entry.sampler.type = wgpu.WGPUSamplerBindingType_Comparison,
    }
    return entry;
}

pub fn layoutOf(device: wgpu.WGPUDevice, label: []const u8, entries: []const wgpu.WGPUBindGroupLayoutEntry) wgpu.WGPUBindGroupLayout {
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = view(label), .entryCount = entries.len, .entries = entries.ptr });
}

/// What a group puts in a binding.
pub const Held = union(enum) {
    /// The whole of a buffer.
    buffer: *const Growing,
    /// `size` bytes of a buffer, moved along by an offset or not.
    part: struct { handle: wgpu.WGPUBuffer, size: u64 },
    texture: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
};

/// A group of `held`, bound at 0, 1, 2... or at `numbers`.
pub fn groupOf(device: wgpu.WGPUDevice, label: []const u8, layout: wgpu.WGPUBindGroupLayout, held: []const Held, numbers: ?[]const u32) wgpu.WGPUBindGroup {
    var entries: [16]wgpu.WGPUBindGroupEntry = undefined;
    for (held, entries[0..held.len], 0..) |thing, *entry, index| {
        entry.* = std.mem.zeroes(wgpu.WGPUBindGroupEntry);
        entry.binding = if (numbers) |given| given[index] else @intCast(index);
        switch (thing) {
            .buffer => |buffer| {
                entry.buffer = buffer.handle;
                entry.size = buffer.size;
            },
            .part => |part| {
                entry.buffer = part.handle;
                entry.size = part.size;
            },
            .texture => |texture| entry.textureView = texture,
            .sampler => |sampler| entry.sampler = sampler,
        }
    }
    return wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = view(label), .layout = layout, .entryCount = held.len, .entries = &entries });
}

/// The compute pipelines `entries` of one shader, over one set of groups.
pub fn computePipelines(device: wgpu.WGPUDevice, label: []const u8, source: []const u8, layouts: []const wgpu.WGPUBindGroupLayout, comptime entries: []const []const u8) [entries.len]wgpu.WGPUComputePipeline {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = view(source),
    };
    const module = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = view(label) });
    defer pipeline_share.releaseShaderModule(module);
    const layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = view(label), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = layouts.ptr });
    defer pipeline_share.releasePipelineLayout(layout);
    var out: [entries.len]wgpu.WGPUComputePipeline = undefined;
    for (entries, &out) |entry, *slot| {
        var desc = std.mem.zeroes(wgpu.WGPUComputePipelineDescriptor);
        desc.label = view(entry);
        desc.layout = layout;
        desc.compute = .{ .nextInChain = null, .module = module, .entryPoint = view(entry), .constantCount = 0, .constants = null };
        slot.* = pipeline_share.computePipeline(device, &desc);
    }
    return out;
}

pub fn beginCompute(encoder: wgpu.WGPUCommandEncoder, label: []const u8) wgpu.WGPUComputePassEncoder {
    return passes.beginCompute(encoder, &.{ .nextInChain = null, .label = view(label), .timestampWrites = null });
}

pub fn endCompute(pass: wgpu.WGPUComputePassEncoder) void {
    wgpu.wgpuComputePassEncoderEnd(pass);
    wgpu.wgpuComputePassEncoderRelease(pass);
}

pub fn newEncoder(device: wgpu.WGPUDevice, label: []const u8) wgpu.WGPUCommandEncoder {
    return wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = view(label) });
}

/// How often something the effects keep did not reach the graphics card, on this thread.
pub threadlocal var refused: u64 = 0;
/// `refused` when the picture that is being drawn began.
pub threadlocal var refused_before: u64 = 0;

/// Submit what the effects keep from picture to picture. When the card refuses it, no more
/// of this picture goes there either, which would go on from what never was, and
/// `WorldEffects` begins all of them again.
pub fn submitKept(queue: wgpu.WGPUQueue, encoder: wgpu.WGPUCommandEncoder, label: []const u8) void {
    if (refused != refused_before) {
        submit.drop(encoder);
        refused += 1;
    } else if (!submit.submitEncoderChecked(queue, encoder, label)) refused += 1;
}

test {
    _ = @import("effects_buffers_tests.zig");
}
