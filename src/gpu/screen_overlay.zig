//! One screen presentation route for the editor, standalone game and screenshots.
const std = @import("std");
const wgpu = @import("wgpu");
const Session = @import("../ops/ops.zig").Session;
const HudOverlay = @import("hud_dvui.zig").HudOverlay;
const layout = @import("../ui/layout.zig");
const log = @import("../util/log.zig").scoped(.screens);

/// Paint authored UI or shown screens over the world. Screenshot sizes never
/// change the live input coordinate system; the window host owns ui_width/height.
/// How long it takes is kept for whoever asks why the picture takes long
/// (`Session.screens_drawn_ns`).
pub fn draw(session: *Session, overlay: *HudOverlay, view: wgpu.WGPUTextureView, width: u32, height: u32) void {
    const clock = session.workClock();
    const began = clock.now();
    defer session.screens_drawn_ns = @intCast(@max(clock.now() - began, 0));
    overlay.asset_root = session.project.root;
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(session.allocator);
    // The widgets to paint come from the session, which the web page reads too.
    session.presentationNodes(width, height, &nodes) catch |err| {
        log.err("screen layout failed: {s}", .{@errorName(err)});
        return;
    };
    // Labels belong to the game beneath its screens, including their dimmers.
    overlay.drawWorldAndScreens(&session.world, nodes.items, view, width, height);
}
