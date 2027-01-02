//! **No window runs ahead of its graphics card** (docs/RENDERING.md → "The swapchain").
//!
//! A window asks for its next image before it draws, and that is what holds it back: wgpu waits a
//! second for an earlier frame to be done. On Vulkan it then says `Timeout` and the frame is skipped,
//! so no more frames are on their way than the window has images, three or four. ⚠ On Direct3D 12 it
//! gives the image all the same (wgpu-hal 29, `Surface::acquire_texture` in `dx12/mod.rs`: what
//! `wait` answers is thrown away). With frames that take longer than a second, as a 3D scene does
//! where Windows draws in software, every turn then sent one more frame than the card had done.
//! Each holds its own buffers until it is drawn: the editor had 13 GB after a quarter of an hour,
//! and what the window showed was minutes old.
//!
//! So the window counts there for itself. wgpu's own wait is still the first, for it wakes at the
//! right moment, and a card that needs less than a second loses nothing. Only when it was in vain is
//! the image kept and the frame skipped, as on Vulkan (`GpuDevice.currentTexture`).
const std = @import("std");
const wgpu = @import("wgpu");
const blocking_io = @import("../util/blocking_io.zig");

pub const FramesAhead = struct {
    /// Null where wgpu holds the window back itself: everywhere but on Direct3D 12.
    count: ?*Count = null,

    /// How many frames may be on their way. wgpu's own number (`desiredMaximumFrameLatency`).
    pub const most: u64 = 2;
    /// How long a window waits for its card before it skips a frame: as long as wgpu does.
    pub const wait_ns: i96 = std.time.ns_per_s;

    /// Outlives the window while the card has a frame of it: wgpu tells of each one's end when it likes.
    const Count = struct {
        sent: u64 = 0,
        done: std.atomic.Value(u64) = .init(0),
        /// The window, and every frame on its way.
        holders: std.atomic.Value(u64) = .init(1),

        fn leave(self: *Count) void {
            if (self.holders.fetchSub(1, .acq_rel) == 1) std.heap.smp_allocator.destroy(self);
        }

        fn drawn(_: wgpu.WGPUQueueWorkDoneStatus, _: wgpu.WGPUStringView, userdata: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const self: *Count = @ptrCast(@alignCast(userdata));
            _ = self.done.fetchAdd(1, .release);
            self.leave();
        }
    };

    pub fn init(backend: wgpu.WGPUBackendType) FramesAhead {
        if (backend != wgpu.WGPUBackendType_D3D12) return .{};
        const count = std.heap.smp_allocator.create(Count) catch return .{};
        count.* = .{};
        return .{ .count = count };
    }

    /// All of a frame is with the card, and it is about to be presented.
    pub fn sending(self: *FramesAhead, queue: wgpu.WGPUQueue) void {
        const count = self.count orelse return;
        count.sent += 1;
        _ = count.holders.fetchAdd(1, .monotonic);
        _ = wgpu.wgpuQueueOnSubmittedWorkDone(queue, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowSpontaneous,
            .callback = &Count.drawn,
            .userdata1 = @ptrCast(count),
            .userdata2 = null,
        });
    }

    /// How many frames the card has not drawn yet.
    pub fn underWay(self: *const FramesAhead, device: wgpu.WGPUDevice) u64 {
        const count = self.count orelse return 0;
        _ = wgpu.wgpuDevicePoll(device, @intFromBool(false), null);
        return count.sent - count.done.load(.acquire);
    }

    /// Whether one more frame may be drawn, `until_ns` at the latest.
    pub fn mayDraw(self: *const FramesAhead, device: wgpu.WGPUDevice, until_ns: i96) bool {
        const io = blocking_io.io();
        while (self.underWay(device) >= most) {
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= until_ns) return false;
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch return false;
        }
        return true;
    }

    pub fn deinit(self: *FramesAhead) void {
        if (self.count) |count| count.leave();
        self.* = .{};
    }
};
