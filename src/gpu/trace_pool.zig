//! **One GPU buffer that many things live in** (docs/RENDERING.md → "The scene
//! rays are traced through"): the trees and triangles of every traced mesh sit in one
//! storage buffer, because a shader can't choose between buffers. This file hands
//! out stretches of it, and moves everything into a larger buffer when they run out.
//!
//! `Ranges` is the arithmetic, with no GPU in it; `Pool` puts a buffer behind it.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const trace_pass = @import("trace_pass.zig");

const Allocator = std.mem.Allocator;

/// Which stretches of `size` units are free. Units are the caller's own.
pub const Ranges = struct {
    /// Free stretches in order of their place, no two of them touching.
    free: std.ArrayList(Range) = .empty,
    size: u32 = 0,
    used: u32 = 0,

    pub const Range = struct { at: u32, len: u32 };

    pub fn deinit(self: *Ranges, allocator: Allocator) void {
        self.free.deinit(allocator);
        self.* = undefined;
    }

    /// Make room for `size` units in all. It never shrinks.
    pub fn grow(self: *Ranges, allocator: Allocator, size: u32) Allocator.Error!void {
        if (size <= self.size) return;
        const old = self.size;
        self.size = size;
        errdefer self.size = old;
        self.used += size - old;
        errdefer self.used -= size - old;
        try self.release(allocator, .{ .at = old, .len = size - old });
    }

    /// The first stretch of `len` units that is free, or null.
    pub fn take(self: *Ranges, len: u32) ?u32 {
        return self.takeBefore(self.size, len);
    }

    /// `take`, of the units before `end`.
    pub fn takeBefore(self: *Ranges, end: u32, len: u32) ?u32 {
        std.debug.assert(len > 0);
        for (self.free.items, 0..) |*range, index| {
            if (range.len < len) continue;
            const at = range.at;
            if (at + len > end) return null;
            range.at += len;
            range.len -= len;
            if (range.len == 0) _ = self.free.orderedRemove(index);
            self.used += len;
            return at;
        }
        return null;
    }

    /// How many units at the end are free.
    fn tail(self: *const Ranges) u32 {
        const last = self.free.last() orelse return 0;
        return if (last.at + last.len == self.size) last.len else 0;
    }

    /// Give a stretch back, joined with its free neighbours.
    pub fn release(self: *Ranges, allocator: Allocator, range: Range) Allocator.Error!void {
        if (range.len == 0) return;
        const place = std.sort.lowerBound(Range, self.free.items, range.at, struct {
            fn order(at: u32, other: Range) std.math.Order {
                return std.math.order(at, other.at);
            }
        }.order);
        const before: ?*Range = if (place > 0) &self.free.items[place - 1] else null;
        const after: ?*Range = if (place < self.free.items.len) &self.free.items[place] else null;
        std.debug.assert(before == null or before.?.at + before.?.len <= range.at);
        std.debug.assert(after == null or range.at + range.len <= after.?.at);
        const joins_before = before != null and before.?.at + before.?.len == range.at;
        const joins_after = after != null and range.at + range.len == after.?.at;
        if (joins_before and joins_after) {
            before.?.len += range.len + after.?.len;
            _ = self.free.orderedRemove(place);
        } else if (joins_before) {
            before.?.len += range.len;
        } else if (joins_after) {
            after.?.at = range.at;
            after.?.len += range.len;
        } else {
            try self.free.insert(allocator, place, range);
        }
        self.used -= range.len;
    }
};

/// Bytes in one unit of a `Pool`: a `vec4<u32>`.
pub const word_bytes = 16;

/// `Ranges` with a storage buffer behind them, counted in `vec4<u32>`.
pub const Pool = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    label: []const u8,
    /// The buffer never grows past this many words.
    most: u32,
    ranges: Ranges = .{},
    /// Stretches that are taken.
    held: u32 = 0,
    /// Moves when what found no room may find some now.
    chances: u64 = 0,
    /// Copies into a larger buffer in a row that never reached the GPU, and whether
    /// it may try another: its owner says so now and then (`trace_pass.asksAgain`).
    lost: u32 = 0,
    may_grow: bool = true,
    buffer: ?wgpu.WGPUBuffer = null,
    /// How often it was written to: each time is a buffer of the driver's own.
    writes: u64 = 0,
    /// Moves when `buffer` is another one: bind groups are made again.
    generation: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, label: []const u8, most: u32) Pool {
        return .{ .device = device, .queue = queue, .label = label, .most = most };
    }

    pub fn deinit(self: *Pool, allocator: Allocator) void {
        self.dropBuffer();
        self.ranges.deinit(allocator);
        self.* = undefined;
    }

    fn dropBuffer(self: *Pool) void {
        trace_pass.dropBuffer(self.buffer);
        self.buffer = null;
    }

    pub fn byteCount(self: *const Pool) u64 {
        return if (self.buffer == null) 0 else @as(u64, self.ranges.size) * word_bytes;
    }

    /// A stretch of `len` words before word `end`, growing the buffer when none is
    /// free. Null when it can't grow that far, or when the copy into a larger one
    /// never reached the GPU.
    pub fn take(self: *Pool, allocator: Allocator, len: u32, end: u32) Allocator.Error!?u32 {
        errdefer self.chances +%= 1;
        // Two free ranges have one that is taken between them. With room for one
        // more than there are of those, nothing that is given back needs memory.
        try self.ranges.free.ensureTotalCapacity(allocator, self.held + 2);
        const at = self.ranges.takeBefore(end, len) orelse grown: {
            const least = @as(u64, self.ranges.size - self.ranges.tail()) + len;
            if (least > @min(self.most, end)) return null;
            if (!self.may_grow) {
                self.chances +%= 1;
                return null;
            }
            const size: u32 = @intCast(@min(@max(least, @as(u64, self.ranges.size) * 2, 1 << 14), self.most));
            if (!try self.moveTo(allocator, size)) return null;
            break :grown self.ranges.takeBefore(end, len) orelse return null;
        };
        self.held += 1;
        return at;
    }

    /// Give a stretch back that `take` gave.
    pub fn release(self: *Pool, allocator: Allocator, range: Ranges.Range) void {
        self.ranges.release(allocator, range) catch unreachable; // `take` saw to its memory.
        self.held -= 1;
        self.chances +%= 1;
    }

    pub fn write(self: *Pool, at: u32, words: []const [4]u32) void {
        const buffer = self.buffer orelse return;
        if (words.len == 0) return;
        std.debug.assert(at + words.len <= self.ranges.size);
        const bytes = std.mem.sliceAsBytes(words);
        self.writes += 1;
        wgpu.wgpuQueueWriteBuffer(self.queue, buffer, @as(u64, at) * word_bytes, bytes.ptr, bytes.len);
    }

    /// Go on in a buffer of `size` words. False when a GPU error had the copy
    /// dropped: then all is where it was.
    fn moveTo(self: *Pool, allocator: Allocator, size: u32) Allocator.Error!bool {
        const larger = wgpu.wgpuDeviceCreateBuffer(self.device, &.{
            .nextInChain = null,
            .label = .{ .data = self.label.ptr, .length = self.label.len },
            .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst | wgpu.WGPUBufferUsage_CopySrc,
            .size = @as(u64, size) * word_bytes,
            .mappedAtCreation = 0,
        });
        errdefer trace_pass.dropBuffer(larger);
        if (self.buffer) |old| {
            const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = .{ .data = "trace_pool_grow", .length = 15 } });
            wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, old, 0, larger, 0, @as(u64, self.ranges.size) * word_bytes);
            if (!submit.submitEncoderChecked(self.queue, encoder, "trace_pool_grow")) {
                trace_pass.dropBuffer(larger);
                self.chances +%= 1;
                self.lost += 1;
                self.may_grow = false;
                return false;
            }
        }
        self.lost = 0;
        try self.ranges.grow(allocator, size);
        self.dropBuffer();
        self.buffer = larger;
        self.generation +%= 1;
        return true;
    }
};

test {
    _ = @import("trace_pool_tests.zig");
}
