//! **The preview's picture, measured**: the session's `renderFrame`,
//! `describeFrame` and `describeMemory` while the editor is open, so the two
//! reports (docs/TESTING.md → "Why is it slow?", "What holds the memory?") and
//! a bench have the graphics card's side there too. All go through the
//! preview's own renderer, which has the game's models and textures already.
//!
//! The game on the screen is measured from the camera the pane shows it with.
//! One a report plays out of sight is measured from its own.
const std = @import("std");
const perf = @import("../harness/perf.zig");
const frame_report = @import("../harness/frame_report.zig");
const memory_report = @import("../harness/memory_report.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const debug_overlay = @import("../gpu/debug_overlay.zig");
const measured_frame = @import("../gpu/measured_frame.zig");
const frame_costs = @import("../gpu/frame_costs.zig");
const held_memory = @import("../gpu/held_memory.zig");
const pipeline_share = @import("../gpu/pipeline_share.zig");
const Camera = @import("../scene/camera/camera.zig").Camera;
const Session = @import("../ops/ops.zig").Session;
const PreviewScene = @import("preview_scene.zig").PreviewScene;

/// The camera `session` is seen with here; `game` holds its own.
fn cameraOf(self: *const PreviewScene, session: *const Session, game: *const world_renderer.EntityCamera) Camera {
    if (session == self.session and self.active_camera == .editor) return self.editor_camera.camera();
    return game.camera();
}

/// The session's `renderFrame`. The pane's gizmos and handles stay out of it,
/// and the renderer goes back to the live game as it was.
pub fn renderFrame(ctx: *anyopaque, session: *Session, width: u32, height: u32) anyerror!perf.RenderStats {
    const self: *PreviewScene = @ptrCast(@alignCast(ctx));
    const renderer = &self.renderer;
    const handles = debug_overlay.swapOverlay(renderer, null);
    defer _ = debug_overlay.swapOverlay(renderer, handles);
    const chunks = renderer.chunk_source;
    const streaming = renderer.chunk_stream_on_render;
    defer {
        renderer.chunk_source = chunks;
        renderer.chunk_stream_on_render = streaming;
    }
    const game = world_renderer.gameCamera(&session.world);
    const host: measured_frame.Host = .{ .world = renderer, .overlay = if (self.show_hud) self.overlay else null, .target = &self.measured };
    return measured_frame.draw(host, session, cameraOf(self, session, &game), width, height);
}

/// The session's `describeFrame`: what the last picture of it was made of.
pub fn describeFrame(ctx: *anyopaque, arena: std.mem.Allocator, session: *Session, width: u32, height: u32) anyerror!frame_report.Picture {
    const self: *PreviewScene = @ptrCast(@alignCast(ctx));
    const game = world_renderer.gameCamera(&session.world);
    return frame_costs.collect(&self.renderer, arena, &session.world, .{ .camera = cameraOf(self, session, &game), .width = width, .height = height });
}

/// The session's `describeMemory`: what the preview's renderer keeps on the
/// card, with the pictures the pane shows and measures.
pub fn describeMemory(ctx: *anyopaque, arena: std.mem.Allocator, session: *Session, width: u32, height: u32) anyerror![]const memory_report.Held {
    const self: *PreviewScene = @ptrCast(@alignCast(ctx));
    const picture = try describeFrame(ctx, arena, session, width, height);
    var list: held_memory.List = .init(arena);
    try held_memory.collect(&list, &self.renderer, &session.world, picture.textures);
    if (self.overlay) |overlay| try held_memory.screens(&list, overlay);
    try list.use("the picture as it is shown", .{ self.target, self.measured });
    return list.held.items;
}

/// The session's `compileNs`: what a play test's clock leaves out.
pub fn compileNs(_: *anyopaque) u64 {
    return pipeline_share.waitedNs();
}

/// Let go of what the measured pictures were drawn into and lit by: the live
/// picture is next.
pub fn release(self: *PreviewScene) void {
    self.renderer.bounced.endMeasuring(&self.renderer.pipeline);
    if (self.measured) |*target| target.deinit();
    self.measured = null;
}

test {
    _ = @import("preview_measure_tests.zig");
}
