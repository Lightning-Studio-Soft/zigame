//! **Present only to a window the compositor is drawing** (docs/RENDERING.md
//! → "The surface, per platform").
//!
//! A FIFO swapchain on Wayland throttles in the driver: Mesa's present (or
//! its next acquire) waits for the compositor to say it drew the last frame,
//! and a compositor says nothing for a window nobody can see — a window on a
//! hidden sway workspace waited **forever**, with no wakeup at all, so the
//! editor's frame loop never came back to its mailbox and the agent's
//! `get_state` timed out after 30 s. SDL called
//! that window neither hidden, minimized nor occluded, so `GpuDevice`'s window
//! flags could not see it coming.
//!
//! So the device asks the compositor itself: before each present it asks to
//! be told when that frame is drawn (a `wl_surface.frame` callback,
//! `platform/wayland_frames.zig`), and before the next acquire it waits for
//! that word **for at most `wait_ms`**. Shown, the word comes at the next
//! refresh and this is the wait the driver would have done anyway; unseen, the
//! frame takes no image and presents nothing, and the loop goes round to its
//! events and its mailbox — about ten times a second — until the window is
//! drawn again. The source is a seam: the tests give a gate a compositor that
//! never draws (`frame_gate_tests.zig`).
const std = @import("std");

pub const FrameGate = struct {
    /// Who tells the gate a frame was drawn; null where nobody can (not
    /// Wayland), and then the gate is always open.
    source: ?Source = null,
    /// A frame went to the compositor and it has not said it drew it.
    waiting: bool = false,

    /// How long a frame waits for the word that the last one was drawn
    /// before it is skipped: what an unseen window's loop waits a turn, so
    /// its agent is answered within about this. Ten refreshes at 60 Hz: a
    /// compositor that is only slow still has its frames drawn.
    pub const wait_ms: u32 = 100;

    pub const Source = struct {
        ctx: *anyopaque,
        /// Ask to be told when the next commit (the present's) is drawn;
        /// false when the request could not be made (the gate stays open).
        request: *const fn (ctx: *anyopaque) bool,
        /// Wait at most `timeout_ms` for that word; true once it came.
        wait: *const fn (ctx: *anyopaque, timeout_ms: u32) bool,
        deinit: *const fn (ctx: *anyopaque) void,
    };

    /// May this frame take an image? True at once with nothing outstanding;
    /// otherwise after the compositor drew the last frame, waiting at most
    /// `wait_ms` for it to say so.
    pub fn mayDraw(self: *FrameGate) bool {
        if (!self.waiting) return true;
        const source = self.source orelse return true;
        if (!source.wait(source.ctx, wait_ms)) return false;
        self.waiting = false;
        return true;
    }

    /// A frame is about to be presented: ask to hear when it is drawn. Only
    /// after `mayDraw` said yes, so one word is outstanding at a time.
    pub fn presenting(self: *FrameGate) void {
        const source = self.source orelse return;
        self.waiting = source.request(source.ctx);
    }

    pub fn deinit(self: *FrameGate) void {
        if (self.source) |source| source.deinit(source.ctx);
        self.* = .{};
    }
};

test {
    _ = @import("frame_gate_tests.zig");
}
