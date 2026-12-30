//! **From flat water to water one sees into** (docs/RENDERING.md → "Spikes"). Its
//! shaders take a driver that has never seen them seconds, so a window that gets such
//! a water in play goes on with the flat one while they are made beside its frames
//! (`water_ahead.zig`), and so does a camera's first dive without what one sees from
//! down there. Then the real one comes over a few pictures: each is drawn whole, and
//! what was there before is laid over it, less of it every time.
//!
//! A picture that somebody keeps waits for the real one and has nothing of this.
const std = @import("std");
const wgpu = @import("wgpu");
const post_pipeline = @import("post_pipeline.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const screen_pass = @import("screen_pass.zig");
const submit = @import("submit.zig");
const water_below = @import("water_below.zig");

/// How far one water has come, by the pictures of a window.
pub const Coming = struct {
    /// Pictures that have some of what was there before.
    left: u8 = 0,
    /// The last frame that showed it.
    frame: u64 = 0,
    /// What stands in for it lets nothing through: the frames have no pipeline to blend it with
    /// where the driver compiles slowly, and wait for none.
    solid: bool = false,

    /// A third of a second at 60 pictures a second.
    pub const pictures = 20;

    /// `frame` shows what stands in for it.
    pub fn wait(self: *Coming, frame: u64) void {
        self.left = pictures;
        self.frame = frame;
    }

    /// How much of the real one `frame` shows, more than 0 and up to 1. One that was
    /// out of the picture since is there at once: nobody saw it change.
    pub fn share(self: *Coming, frame: u64) f32 {
        if (self.left > 0 and frame != self.frame) {
            self.left = if (frame == self.frame + 1) self.left - 1 else 0;
            self.frame = frame;
        }
        return 1 - @as(f32, @floatFromInt(self.left)) / pictures;
    }
};

/// What lays the picture from before over the one that is there. Holds nothing but
/// while some water comes.
pub const Fade = struct {
    layout: wgpu.WGPUBindGroupLayout = null,
    /// `[hdr]`.
    pipelines: [2]wgpu.WGPURenderPipeline = @splat(null),
    keeping: [2]wgpu.WGPURenderPipeline = @splat(null),
    before: ?screen_pass.Surface = null,
    before_hdr: bool = false,

    const source = @embedFile("../shaders/water_coming.wgsl");

    pub fn deinit(self: *Fade) void {
        screen_pass.Surface.drop(&self.before);
        for (self.pipelines ++ self.keeping) |pipeline| if (pipeline) |made| pipeline_share.releaseRenderPipeline(made);
        if (self.layout) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = .{};
    }

    /// Have one more of its two pipelines there; false when both are.
    pub fn prepareOne(self: *Fade, owner: *const forward.ForwardPipeline, hdr: bool) bool {
        if (self.keeping[@intFromBool(hdr)] == null) self.prepareKeeping(owner, hdr) else if (self.pipelines[@intFromBool(hdr)] == null) self.prepareLaying(owner, hdr) else return false;
        return true;
    }

    fn formatOf(owner: *const forward.ForwardPipeline, hdr: bool) wgpu.WGPUTextureFormat {
        return if (hdr) post_pipeline.hdr_format else owner.surface_format;
    }

    fn prepareKeeping(self: *Fade, owner: *const forward.ForwardPipeline, hdr: bool) void {
        if (self.layout == null) self.layout = screen_pass.createLayout(owner.device, "water_coming", &.{.exact_texture});
        const pipeline = &self.keeping[@intFromBool(hdr)];
        if (pipeline.* == null) pipeline.* = screen_pass.createPipeline(owner.device, "water_coming", source, self.layout, "vs_before", "fs_before", &.{formatOf(owner, hdr)});
    }

    fn prepareLaying(self: *Fade, owner: *const forward.ForwardPipeline, hdr: bool) void {
        const pipeline = &self.pipelines[@intFromBool(hdr)];
        if (pipeline.* != null) return;
        const module = forward.createShaderModule(owner.device, "water_coming", source);
        defer pipeline_share.releaseShaderModule(module);
        pipeline.* = water_below.pipelineOf(owner.device, module, &.{self.layout}, "vs_before", "fs_before", formatOf(owner, hdr), &.{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Constant, .dstFactor = wgpu.WGPUBlendFactor_OneMinusConstant, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
        }, &.{});
    }

    /// Keep `picture` as it is before the real water is drawn into it: what is given may be
    /// drawn into, and is of the same kind.
    pub fn keep(self: *Fade, owner: *const forward.ForwardPipeline, picture: wgpu.WGPUTextureView, width: u32, height: u32, hdr: bool) wgpu.WGPUTextureView {
        const device = owner.device;
        self.prepareKeeping(owner, hdr);
        if (self.before != null and self.before_hdr != hdr) screen_pass.Surface.drop(&self.before);
        self.before_hdr = hdr;
        const before = screen_pass.Surface.ensure(&self.before, device, width, height, formatOf(owner, hdr), "water_coming");
        const group = screen_pass.createGroup(device, "water_coming", self.layout, &.{.{ .view = picture }});
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .label = screen_pass.label("water_coming") });
        screen_pass.draw(encoder, "water_coming", self.keeping[@intFromBool(hdr)], group, &.{before.view});
        submit.submitEncoder(owner.queue, encoder, "water_coming");
        return before.view;
    }

    /// What `keep` kept over all but `share` of `picture`.
    pub fn lay(self: *Fade, owner: *const forward.ForwardPipeline, picture: wgpu.WGPUTextureView, share: f32, hdr: bool) void {
        self.prepareLaying(owner, hdr);
        const group = screen_pass.createGroup(owner.device, "water_coming", self.layout, &.{.{ .view = self.before.?.view }});
        defer wgpu.wgpuBindGroupRelease(group);
        water_below.over(owner, picture, "water_coming", self.pipelines[@intFromBool(hdr)], &.{group}, 1 - share);
    }

    /// No water of this frame comes: its copy of the picture is given back.
    pub fn rest(self: *Fade) void {
        screen_pass.Surface.drop(&self.before);
    }
};

test "a water comes over a few pictures, more of it in each, and is all there after them" {
    var coming: Coming = .{};
    try std.testing.expectEqual(1, coming.share(5));
    for (6..9) |frame| coming.wait(frame);
    var before: f32 = 0;
    for (9..9 + Coming.pictures) |frame| {
        const there = coming.share(frame);
        try std.testing.expect(there > before);
        // A frame that is gone over twice is one picture.
        try std.testing.expectEqual(there, coming.share(frame));
        before = there;
    }
    try std.testing.expectEqual(1, before);
}

test "a water that was out of the picture when it was ready is there at once" {
    var coming: Coming = .{};
    coming.wait(3);
    try std.testing.expectEqual(1, coming.share(5));
    coming.wait(6);
    try std.testing.expect(coming.share(7) < 0.1);
    try std.testing.expectEqual(1, coming.share(12));
}

test {
    _ = @import("water_coming_render_tests.zig");
}
