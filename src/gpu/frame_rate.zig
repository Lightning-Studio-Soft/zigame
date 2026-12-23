//! A window that holds a frame rate (docs/RENDERING.md → "Render scale" →
//! "Holding a frame rate"), around one frame of the world renderer: before it,
//! how long the GPU worked on the last frames and what scale that means for this
//! one (`scale_hold.zig`); after it, the end of the timing.
//!
//! Only a host whose window a player watches turns it on. A picture somebody
//! asks for, a test, a replay's check and `zigame bench` draw at the scale the
//! project says, the same on every machine.
const passes = @import("passes.zig");
const ScaleHold = @import("scale_hold.zig").ScaleHold;
const rendering_settings = @import("../project/rendering_settings.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

/// One renderer's.
pub const FrameRate = struct {
    /// Whether the host's frames are a window's, set by the host.
    on: bool = false,
    /// The most frames a second the window's screen can show, set by the host;
    /// 0 when it may draw more than those, or nobody knows. A frame no screen
    /// shows is not worth a smaller picture.
    screen: f32 = 0,
    hold: ScaleHold = .{},
    /// The newest of the GPU's answers the scale has heard of.
    heard: u64 = 0,
    /// Whether this frame's passes are timed for the scale alone, not by a host
    /// that shows the times.
    timing: bool = false,

    /// What this frame is drawn with: `asked`, or the same at another scale.
    pub fn begin(self: *FrameRate, renderer: *WorldRenderer, asked: rendering_settings.Settings) rendering_settings.Settings {
        if (!self.on or renderer.readback or renderer.capturing) return asked;
        const resolution = asked.resolution orelse return asked;
        if (resolution.frame_rate <= 0) {
            self.hold = .{ .number = self.hold.number };
            return asked;
        }
        if (renderer.frame_clock.worked(&self.heard)) |answer| self.hold.heardOf(answer.milliseconds, answer.mark);
        const limits = resolution.limits();
        var held = asked;
        held.resolution.?.scale = self.hold.begin(.{
            .frame_rate = if (self.screen > 0) @min(resolution.frame_rate, self.screen) else resolution.frame_rate,
            .least = limits[0],
            .most = limits[1],
            .start = resolution.scale,
        });
        if (!passes.isTiming()) {
            renderer.frame_clock.beginTimes(renderer.allocator, renderer.device, renderer.queue);
            self.timing = true;
        }
        renderer.frame_clock.mark(self.hold.number);
        return held;
    }

    /// The frame `begin` was asked about is drawn. A reflection probe's faces,
    /// drawn on the way, are a part of it.
    pub fn end(self: *FrameRate, renderer: *WorldRenderer) void {
        if (!self.timing or renderer.capturing) return;
        self.timing = false;
        renderer.frame_clock.end();
    }
};

test {
    _ = @import("frame_rate_render_tests.zig");
}
