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
const QualityHold = @import("quality_hold.zig").QualityHold;
const World = @import("../ecs/world.zig").World;
const variables = @import("../components/variables.zig");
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
    quality: QualityHold = .{},
    /// The newest of the GPU's answers the scale has heard of.
    heard: u64 = 0,
    /// Whether this frame's passes are timed for the scale alone, not by a host
    /// that shows the times.
    timing: bool = false,

    /// What this frame is drawn with. Readbacks and probe faces never advance
    /// the window's trials or consume its delayed replies.
    pub fn begin(self: *FrameRate, renderer: *WorldRenderer, world: *const World, width: u32, height: u32, asked: rendering_settings.Settings) rendering_settings.Settings {
        if (!self.on or renderer.readback or renderer.capturing) return asked;
        const resolution = asked.resolution orelse return asked;
        if (resolution.frame_rate <= 0) {
            // A player can try a manual setting in the pause menu, then go
            // back to Auto in a view where it must keep its earlier choice.
            if (resolution.quality != .project and self.quality.request != null) {
                self.quality.freeze(&self.hold, true);
                return asked;
            }
            self.hold = .{ .number = self.hold.number };
            self.quality = .{};
            return asked;
        }
        const limits = resolution.limits();
        var held = asked;
        const scale = ScaleHold.Asked{
            .frame_rate = if (self.screen > 0) @min(resolution.frame_rate, self.screen) else resolution.frame_rate,
            .least = limits[0],
            .most = limits[1],
            .start = resolution.scale,
        };
        const answer = renderer.frame_clock.worked(&self.heard);
        if (resolution.quality == .auto) {
            const gate = resolution.quality_when;
            const allowed = gate.len == 0 or (variables.getNumber(world, gate) orelse 0) != 0;
            self.quality.begin(&self.hold, .{ .world = world.write_revision >> 40, .width = width, .height = height, .scale = scale }, allowed);
            // The light came, or nobody asks for it any more.
            if (renderer.bounced.behind.coming == null) self.quality.lack(&self.hold, false);
            if (answer) |reply| self.quality.heardOf(&self.hold, reply.milliseconds, reply.mark);
            if (!renderer.frame_clock.cannot) held.resolution.?.quality = self.quality.level;
            held.resolution.?.scale = self.hold.scale;
            if (self.quality.frozen) return held;
        } else {
            if (self.quality.request != null) {
                self.quality = .{};
                self.hold = .{ .number = self.hold.number };
            }
            if (answer) |reply| self.hold.heardOf(reply.milliseconds, reply.mark);
            held.resolution.?.scale = self.hold.begin(scale);
        }
        if (!passes.isTiming()) {
            renderer.frame_clock.beginTimes(renderer.allocator, renderer.device, renderer.queue);
            self.timing = true;
        }
        // Missing files can leave an empty stage. Once present, textures
        // can keep streaming detail for the entire life of a scene.
        const loading = resolution.quality == .auto and renderer.assets.pendingCount() != 0;
        renderer.frame_clock.mark(if (loading) 0 else self.hold.number);
        return held;
    }

    /// The level the next frame with these settings is drawn at, as far as anybody knows
    /// before it: what is made ahead is made for that one.
    pub fn levelOf(self: *const FrameRate, asked: rendering_settings.Settings) rendering_settings.Resolution.Quality {
        const resolution = asked.resolution orelse return .project;
        return if (resolution.quality == .auto and self.on and self.quality.request != null) self.quality.level else resolution.quality;
    }

    /// Whether a later frame with these settings may be drawn at another level than this one.
    pub fn mayChangeLevel(self: *const FrameRate, asked: rendering_settings.Settings) bool {
        const resolution = asked.resolution orelse return false;
        return self.on and resolution.quality == .auto;
    }

    /// Light is being made beside this frame (`light_behind.zig`). A frame that has another
    /// one until then, or pays for the probes' first rounds, says nothing about its level. One
    /// without any light costs less than the level will: Auto may find it too slow, no more.
    pub fn leaveOut(self: *FrameRate, renderer: *WorldRenderer) void {
        if (!self.on or renderer.readback or renderer.capturing or self.quality.request == null) return;
        const behind = &renderer.bounced.behind;
        const bare = behind.shown == .off;
        if (bare) self.quality.lack(&self.hold, true) else self.quality.waits();
        if (bare and behind.coming.?.learned == 0 and !self.quality.frozen and renderer.assets.pendingCount() == 0)
            return renderer.frame_clock.mark(self.hold.number);
        renderer.frame_clock.mark(0);
    }

    /// Flat water stands in for some that one sees into, or that comes over it: this frame costs
    /// less than its level will, or more.
    pub fn leaveOutWater(self: *FrameRate, renderer: *WorldRenderer) void {
        if (!self.on or renderer.readback or renderer.capturing or self.quality.request == null) return;
        self.quality.waits();
        renderer.frame_clock.mark(0);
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
