//! **A view of what a picture costs, as a screenshot** (docs/RENDERING.md →
//! "Views of what a picture costs"): what its render needs set and put back,
//! and the numbers under its colours counted, so that an agent reads in words
//! what a person sees in the picture.
const std = @import("std");
const wgpu = @import("wgpu");
const views = @import("../debug_draw/views.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const World = @import("../ecs/world.zig").World;
const Settings = @import("../project/rendering_settings.zig").Settings;
const detail_choice = @import("detail_choice.zig");
const frame_views = @import("frame_views.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");

const WorldRenderer = world_renderer.WorldRenderer;

/// Pictures until the shadow maps hold what stands still.
const kept_after = 3;

/// One picture of a view, from before its render until `end`.
pub const Shot = struct {
    renderer: *WorldRenderer,
    view: views.View,
    /// What `end` puts back.
    was_shown: views.View,
    was_still: bool = false,
    choices: ?detail_choice.Choices = null,

    pub fn begin(renderer: *WorldRenderer, view: views.View) Shot {
        var shot: Shot = .{ .renderer = renderer, .view = view, .was_shown = renderer.views.shown };
        renderer.views.shown = view;
        if (!renderer.views.needsLevels()) return shot;
        // The levels the game would draw, each simply the right one: no fade
        // from the frame before, and none left behind for the next.
        shot.was_still = !renderer.detail.on;
        if (shot.was_still) renderer.setAssetUse(.viewed);
        // The kept draws give theirs back first (`gpu/kept_draws.zig`).
        renderer.forgetKept();
        shot.choices = renderer.detail.choices;
        renderer.detail.choices = .{};
        return shot;
    }

    pub fn end(self: *Shot) void {
        const renderer = self.renderer;
        if (self.choices) |choices| {
            renderer.forgetKept();
            renderer.detail.choices.deinit(renderer.allocator);
            renderer.detail.choices = choices;
        }
        if (self.was_still) renderer.setAssetUse(.still);
        renderer.views.shown = self.was_shown;
    }

    /// What the picture just rendered says. A crowd's counts come back a frame
    /// late (`crowd_draw.zig`), so with one in the picture it is drawn again;
    /// and the first picture draws the shadow maps that every later one keeps.
    pub fn read(self: *const Shot, allocator: std.mem.Allocator, instance: wgpu.WGPUInstance, world: *const World, camera: camera_mod.Camera, target: *const world_renderer.ColorTarget, time: f32, settings: Settings) headless.RenderError!views.Seen {
        const renderer = self.renderer;
        const with_crowd = for (renderer.draws.items) |*draw| {
            if (draw.indirect != null) break true;
        } else false;
        const more: usize = if (self.view == .shadows) kept_after else @intFromBool(with_crowd);
        for (0..more) |_| {
            _ = wgpu.wgpuDevicePoll(renderer.device, @intFromBool(true), null);
            renderer.renderWithSettings(world, camera, target, time, settings) catch return error.RenderFailed;
        }
        const numbers = renderer.views.numbers() orelse return error.RenderFailed;
        const bytes = try headless.readbackTexture(allocator, instance, renderer.device, renderer.queue, numbers, target.width, target.height, frame_views.numbers_pixel_bytes);
        defer allocator.free(bytes);

        const of_crowd = renderer.crowd_draw.totals().occluded;
        var seen: views.Seen = .{
            .view = self.view,
            .hidden = @intCast(renderer.cull_stats.occluded),
            .hidden_of_crowd = of_crowd,
            .can_hide = renderer.occlusion_active or of_crowd != 0,
            .no_room = renderer.frameStats().textures.short_bytes != 0,
            .shadows_kept = self.view == .shadows and renderer.shadow_maps.triangles_by_mesh != null,
        };
        for (std.mem.bytesAsSlice([4]f16, bytes)) |pixel| {
            if (pixel[3] > 0) seen.count(pixel[0]) else seen.empty += 1;
        }
        return seen;
    }
};

test {
    _ = @import("frame_view_reading_tests.zig");
}
