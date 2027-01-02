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
//! card that needs less than a second never comes to this.
//!
//! ⚠ What wgpu waits for is a count: a wait takes one, a frame that is done brings one. A wait in vain
//! takes none, so an image that is shown after one, because the card was done a moment later, leaves
//! one too many, and from then on three frames would be on their way, later four. So the next image
//! that comes in time with two on their way is given back as well, and its count with it (`spare`).
const std = @import("std");
const wgpu = @import("wgpu");

pub const FramesAhead = struct {
    /// Null where wgpu holds the window back itself: everywhere but on Direct3D 12.
    count: ?*Count = null,

    /// How many frames may be on their way. wgpu's own number (`desiredMaximumFrameLatency`).
    pub const most: u64 = 2;
    /// wgpu waits a second, and no wait that ended well before that was in vain.
    const in_vain_ns: i96 = 900 * std.time.ns_per_ms;

    /// Outlives the window while the card has a frame of it: wgpu tells of each one's end when it likes.
    const Count = struct {
        sent: u64 = 0,
        /// How many images were shown after a wait in vain, and not made up for.
        spare: u64 = 0,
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

    /// Whether the image that just came, after `waited_ns`, came although two frames are on their way.
    /// It is to be given back then, undrawn. ⚠ Asked once for every image, for it counts.
    pub fn cameTooSoon(self: *FramesAhead, device: wgpu.WGPUDevice, waited_ns: i96) bool {
        const count = self.count orelse return false;
        const in_vain = waited_ns >= in_vain_ns;
        if (self.underWay(device) < most) {
            if (in_vain) count.spare += 1;
            return false;
        }
        if (in_vain) return true;
        // Without a spare one its count would be missing for good, and every frame would wait the second.
        if (count.spare == 0) return false;
        count.spare -= 1;
        return true;
    }

    pub fn deinit(self: *FramesAhead) void {
        if (self.count) |count| count.leave();
        self.* = .{};
    }
};
