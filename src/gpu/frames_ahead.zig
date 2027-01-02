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
//! So the window counts there for itself. When wgpu's wait was in vain and two frames are still on
//! their way, it gives the image back undrawn and skips the frame, as on Vulkan
//! (`GpuDevice.currentTexture`). wgpu's wait stays the only one: it wakes at the right moment, and a
//! card that needs less than a second never comes to this. ⚠ Shown instead, such an image would leave
//! what wgpu waits for with one count too many, and every wait after it would end a frame too soon.
const std = @import("std");
const wgpu = @import("wgpu");

pub const FramesAhead = struct {
    /// Null where wgpu holds the window back itself: everywhere but on Direct3D 12.
    count: ?*Count = null,

    /// How many frames may be on their way. wgpu's own number (`desiredMaximumFrameLatency`).
    pub const most: u64 = 2;
    /// wgpu waits a second, and no wait that ended well before that was in vain. ⚠ An image that it
    /// did get in time is never given back: its count would be lost, and the window would wait that
    /// second for every frame from then on.
    const in_vain_ns: i96 = 900 * std.time.ns_per_ms;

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

    /// Whether the image that just came, after `waited_ns`, came although the card has not drawn the
    /// frame before last.
    pub fn cameTooSoon(self: *const FramesAhead, device: wgpu.WGPUDevice, waited_ns: i96) bool {
        return self.count != null and waited_ns >= in_vain_ns and self.underWay(device) >= most;
    }

    pub fn deinit(self: *FramesAhead) void {
        if (self.count) |count| count.leave();
        self.* = .{};
    }
};
