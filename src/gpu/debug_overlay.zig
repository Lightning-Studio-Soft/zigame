//! **The debug draw on a screenshot**:
//! the one render `ops.screenshot` asks for gets the
//! debug-draw layers `Session.render_debug_draw` names, built for that
//! render's own camera and size, drawn by the overlay pass the gizmo uses.
//!
//! Both screenshot backends own one — `headless.SessionRenderer` (`zigame
//! screenshot`, `zigame mcp`) and the editor's `PreviewScene` — so the agent's
//! picture shows the same lines the person sees. With nothing asked the batch
//! is never installed and the frame is byte for byte what it was before
//! (`debug_draw_render_tests.zig`); and because the renderer's own
//! `overlay_batch` is swapped for the one render and put back, the editor's
//! gizmo — built for the preview's camera, not the screenshot's — is not in a
//! screenshot either.
const std = @import("std");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const ops_mod = @import("../ops/ops.zig");
const nav_ops = @import("../ops/nav_ops.zig");
const world_renderer = @import("world_renderer.zig");
const log = @import("../util/log.zig").scoped(.debug_draw);

const Batch = debug_draw.Batch;
const Camera = camera_mod.Camera;
const Session = ops_mod.Session;

pub const DebugOverlay = struct {
    batch: Batch,
    builder: debug_draw.Builder,

    pub fn init(allocator: std.mem.Allocator) DebugOverlay {
        return .{ .batch = Batch.init(allocator), .builder = debug_draw.Builder.init(allocator) };
    }

    pub fn deinit(self: *DebugOverlay) void {
        self.builder.deinit();
        self.batch.deinit();
    }

    /// This render's debug geometry for `session` seen through `camera` at
    /// `width` x `height` physical pixels, or null when `toggles` is empty
    /// (then no pass runs at all). `stroke_px` is a stroke's width in
    /// physical pixels — 1 for a screenshot, the display scale in the editor.
    pub fn prepare(
        self: *DebugOverlay,
        session: *Session,
        toggles: debug_draw.Toggles,
        camera: Camera,
        width: u32,
        height: u32,
        stroke_px: f32,
    ) ?*const Batch {
        self.batch.reset();
        if (!toggles.any() or width == 0 or height == 0) return null;
        const eye = camera.position();
        // A picture shows all of the ground round it, whatever a frame shows.
        if (toggles.nav_mesh) nav_ops.show(session, .{ eye[0], eye[1], eye[2] }, std.math.maxInt(usize));
        defer nav_ops.hide(session);
        const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
        const view = debug_draw.View.init(camera.viewMatrix(), camera.projectionMatrix(aspect), @floatFromInt(width), @floatFromInt(height)).withStroke(stroke_px);
        _ = self.builder.build(&self.batch, .{
            .world = &session.world,
            .physics = session.physics,
            .chunks = &session.procgen.registry,
            .models = &session.animation_library,
            .toggles = toggles,
            .view = view,
            .net = session.netView(),
        }) catch |err| {
            log.warn("debug draw not drawn ({s})", .{@errorName(err)});
            return null;
        };
        return &self.batch;
    }
};

/// Install `batch` as `renderer`'s overlay for one call and put the old one
/// back — the swap both screenshot backends make around their render.
pub fn swapOverlay(renderer: *world_renderer.WorldRenderer, batch: ?*const Batch) ?*const Batch {
    const saved = renderer.overlay_batch;
    renderer.overlay_batch = batch;
    return saved;
}
