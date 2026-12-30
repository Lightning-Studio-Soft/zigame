//! **Debug draw**:
//! lines over the picture that show what the simulation thinks is
//! there — colliders and triggers, character probes, the camera frustum, light
//! and audio ranges, waypoints and the physics contact points.
//!
//! Core tier and pure. The editor's preview, `zigame screenshot --debug` and
//! the MCP `screenshot` tool build the same `Batch` with `Builder.build` and
//! draw it with the gizmo's overlay pass (`gpu/overlay_pipeline.zig`); the
//! switches are `Toggles`, held by `ops.Session.debug_draw` and set through
//! the `set_debug_draw` op.
pub const toggles = @import("toggles.zig");
pub const pen = @import("pen.zig");
pub const builder = @import("builder.zig");
/// A character's body over the character, and strokes on a picture already made.
pub const body_draw = @import("body_draw.zig");
pub const on_pixels = @import("on_pixels.zig");
pub const net_layers = @import("net_layers.zig");

pub const Toggles = toggles.Toggles;
pub const Layer = toggles.Layer;
pub const View = pen.View;
/// What a picture costs, shown in its place (docs/RENDERING.md → "Views of
/// what a picture costs").
pub const views = @import("views.zig");
pub const Builder = builder.Builder;
pub const Input = builder.Input;
pub const Stats = builder.Stats;
pub const NetView = net_layers.NetView;
pub const ground_looks_a_frame = @import("nav_cuts.zig").looks_a_frame;
pub const Batch = @import("../gpu/overlay_batch.zig").Batch;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("toggles.zig");
    _ = @import("pen.zig");
    _ = @import("builder.zig");
    _ = @import("body_draw.zig");
    _ = @import("on_pixels.zig");
    _ = @import("views.zig");
    _ = @import("flow_field_draw_tests.zig");
    _ = @import("net_layers.zig");
    _ = @import("nav_draw_tests.zig");
    _ = @import("../gpu/overlay_batch.zig");
}
