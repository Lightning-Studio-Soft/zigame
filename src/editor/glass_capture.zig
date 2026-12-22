//! **The blur behind glass is captured by the pass that draws.**
//!
//! The editor builds every frame twice (`game.zig`): a layout pass with no
//! render target, where every draw call does nothing, then the visible pass. A
//! backdrop capture (`dvui.BlurBackdrop`, behind `ds.glassScene`) is redone by
//! whichever pass first sees its witness or its rect change, and keeps what it
//! got until the next change. In the layout pass it gets nothing: the capture
//! was blank, counted as fresh, and the visible pass drew it. A sheet then sat
//! on a sharp picture, only dimmed, until something changed between the two
//! passes.
//!
//! So the layout pass never captures: it leaves the last capture where it is
//! and owes a new one to the visible pass of the same frame.
//!
//! ⚠ **Every glass scene of the editor is opened here**, never with
//! `ds.glassScene(…).begin()`: `sheet_blur_tests.zig` scans for it.
const dvui = @import("dvui");
const ds = @import("dvui_ds");

/// An open glass scene: hand `handle` to the panels, then `end()` after the
/// last of them (ds `widgets/glass.zig`'s ⚠ about the bracket).
pub const Scene = struct {
    handle: ds.GlassSceneHandle,
    /// The layout pass saw a change it could not capture.
    owed: bool = false,

    /// Close the bracket. In the layout pass a changed scene stays marked, so
    /// the visible pass is the one that captures it.
    pub fn end(self: Scene) void {
        self.handle.end();
        if (!self.owed) return;
        if (self.handle.backdrop) |backdrop| backdrop.markDirty();
    }
};

/// Open `plan`, capturing only when this pass can draw.
pub fn begin(plan: ds.GlassScene) Scene {
    const handle = plan.begin();
    const backdrop = handle.backdrop orelse return .{ .handle = handle };
    if (!backdrop.dirty or drawing()) return .{ .handle = handle };
    // Put back what `BlurBackdrop.init` did to record this frame, and tell its
    // `deinit` there is nothing to capture; `end` marks it again.
    _ = dvui.renderingSet(backdrop.prev_rendering);
    backdrop.dirty = false;
    return .{ .handle = handle, .owed = true };
}

/// Whether draw calls reach a target in this pass: the renderer has no encoder
/// in the layout pass (`game.zig` → "Layout-settle pass").
pub fn drawing() bool {
    return dvui.currentWindow().backend.render_impl.command_encoder != null;
}
