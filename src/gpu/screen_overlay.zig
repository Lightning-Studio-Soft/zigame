//! One screen presentation route for the editor, standalone game and screenshots.
const std = @import("std");
const wgpu = @import("wgpu");
const Session = @import("../ops/ops.zig").Session;
const HudOverlay = @import("hud_dvui.zig").HudOverlay;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const layout = @import("../ui/layout.zig");
const player_ops = @import("../ops/player_ops.zig");
const log = @import("../util/log.zig").scoped(.screens);

/// Paint authored UI or shown screens over the world, for whoever looks at this
/// window: with the colours they asked for. How long it takes is kept for
/// whoever asks why the picture takes long (`Session.screens_drawn_ns`).
/// `renderer` is the one that drew the world: the 3D models on the screens are its own.
pub fn draw(session: *Session, overlay: *HudOverlay, renderer: *WorldRenderer, view: wgpu.WGPUTextureView, width: u32, height: u32) void {
    const clock = session.workClock();
    const began = clock.now();
    defer session.screens_drawn_ns = @intCast(@max(clock.now() - began, 0));
    drawKept(session, overlay, renderer, view, width, height);
    // What somebody's eyes cannot tell apart is moved over all of it.
    if (player_ops.colorChange(session)) |matrix| overlay.changeColors(view, width, height, &matrix);
}

/// **The same for a picture that is kept**, a screenshot or a video: the game's
/// own colours, whoever will look at it. Its size never changes the live input
/// coordinate system; the window host owns ui_width/height.
pub fn drawKept(session: *Session, overlay: *HudOverlay, renderer: *WorldRenderer, view: wgpu.WGPUTextureView, width: u32, height: u32) void {
    overlay.asset_root = session.project.root;
    overlay.photos = &renderer.assets;
    defer overlay.photos = null;
    overlay.turns_words = session.theme.draws_as_written;
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(session.allocator);
    // The widgets to paint come from the session, which the web page reads too.
    session.presentationNodes(width, height, &nodes) catch |err| {
        log.err("screen layout failed: {s}", .{@errorName(err)});
        return;
    };
    overlay.models.prepare(.{
        .world = &session.world,
        .renderer = renderer,
        .clips = &session.animation_library,
    }, nodes.items, width, height);
    // Labels belong to the game beneath its screens, including their dimmers.
    const labelled = if (session.hidesLabels()) null else &session.world;
    overlay.drawWorldAndScreens(labelled, nodes.items, view, width, height);
}
