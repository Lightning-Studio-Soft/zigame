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
//! **A capture is taken again.** A scene's witness names the changes it knows
//! of, and each is captured at once: then once more when the view has settled
//! (`settled_ns`), since a widget comes into view a frame or two after what
//! made it, and from then on before it is a quarter of a second old
//! (`oldest_ns`). An agent's edit before its checkpoint, a texture that arrives
//! late, a reply that streams in under a sheet are in nobody's witness.
//!
//! ⚠ **Every glass scene of the editor is opened here**, never with
//! `ds.glassScene(…).begin()`: `sheet_blur_scan_tests.zig` looks for one.
const std = @import("std");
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
    ///
    /// **A new scene's first captures are shown, and taken again.** dvui reads
    /// each of them back and throws an empty one away (`probes_left`), for
    /// content that comes into view a few frames late. Here every one reads
    /// empty: the read reaches the card before the frame that draws the
    /// capture does. A dialog then stood on a sharp picture for its first eight
    /// frames, each held up by a read. So they are kept unread, and as many are
    /// still taken: what comes late is in the last one.
    pub fn end(self: Scene) void {
        const backdrop = self.handle.backdrop orelse return;
        const early = if (backdrop.dirty) backdrop.probes_left else 0;
        if (early > 0) backdrop.probes_left = 0;
        self.handle.end();
        if (early > 0) {
            backdrop.probes_left = early - 1;
            dvui.refresh(null, @src(), null);
        }
        if (early > 0 or self.owed) backdrop.markDirty();
    }
};

/// The age at which a capture is taken again, whatever its witness says.
const oldest_ns = 250 * std.time.ns_per_ms;

/// The time after a change at which its capture is taken once more. A playing
/// preview changes sooner (`PreviewPane.play_witness_period` steps, 67 ms), so
/// a running game never pays for one, however fast the screen is.
const settled_ns = 100 * std.time.ns_per_ms;

/// What a scene remembers between frames.
const Record = struct {
    /// When it was last captured.
    taken_ns: i128,
    /// When its witness or its rect changed, until it has settled.
    changed_ns: ?i128 = null,
};

/// Open `plan`, capturing only when this pass can draw.
pub fn begin(plan: ds.GlassScene) Scene {
    if (plan.area == null) return .{ .handle = plan.begin() };
    const now = dvui.frameTimeNS();
    const record = dvui.dataGetPtrDefault(null, dvui.parentGet().extendId(plan.src, 0), "glass_record", Record, .{ .taken_ns = now });
    const backdrop = dvui.BlurBackdrop.get(plan.src);
    const draws = drawing();
    if (draws) {
        const settled = if (record.changed_ns) |changed_ns| now - changed_ns >= settled_ns else false;
        if (settled) record.changed_ns = null;
        if (settled or now - record.taken_ns >= oldest_ns) backdrop.markDirty();
    }
    const before = backdrop.last_hash;
    const handle = plan.begin();
    if (backdrop.last_hash != before) record.changed_ns = now;
    if (!backdrop.dirty) return .{ .handle = handle };
    if (draws) {
        record.taken_ns = now;
        return .{ .handle = handle };
    }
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
