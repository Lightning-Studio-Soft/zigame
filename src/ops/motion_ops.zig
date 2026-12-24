//! **What moves on the screens** (docs/UI.md -> "Movement"): one step a frame for each of
//! them (`ui/motions.zig`), where a painter draws it (`ui/motion_paint.zig`), the script
//! that says when, and the player who wants things to keep still.
const std = @import("std");
const gameflow_ops = @import("gameflow_ops.zig");
const ops_mod = @import("ops.zig");
const screen_ops = @import("screen_ops.zig");
const ui = @import("../ui/mod.zig");

const Session = ops_mod.Session;
const Node = ui.layout.Node;
const ModelView = @import("../components/mod.zig").ModelView;

pub const State = struct {
    /// The machine asks for less movement (a browser says so): a player who chose nothing
    /// gets that.
    host_is_still: bool = false,
    /// A picture is being taken, and not a frame painted.
    is_picture: bool = false,
};

/// Whether the player wants things to keep still: `{setting.still}`.
pub fn isStill(self: *Session) bool {
    return gameflow_ops.progressOf(self).still orelse self.screen_state.motion.host_is_still;
}

/// The player chose, and it is remembered with their other options.
pub fn setStill(self: *Session, is_still: bool) void {
    gameflow_ops.progressOf(self).still = is_still;
    gameflow_ops.writeProgress(self);
}

/// One frame of what moves on one screen.
pub fn step(self: *Session, instance: *ui.Instance) void {
    if (instance.world.entitiesWith(ModelView).len != 0) {
        // Their clips go on for a player who wants things to keep still; what turns by
        // itself does not.
        instance.view.model_frames +%= 1;
        if (!isStill(self)) instance.view.turning_frames +%= 1;
    }
    const motions = &instance.view.motions;
    if (motions.isEmpty()) return;
    motions.is_calm = isStill(self);
    if (motions.step(&instance.world)) instance.view.touch();
}

/// Draw `drawn`, the copies of a screen's nodes `rest`, where they are in this frame.
pub fn move(self: *const Session, instance: *const ui.Instance, rest: []const Node, drawn: []Node, width: u32, height: u32) void {
    if (instance.view.model_frames != 0) for (drawn) |*node| {
        const look = node.model orelse continue;
        node.seconds = ui.model_layout.secondsOf(instance.view.model_frames);
        node.turned = ui.model_layout.spunBy(look.spin, instance.view.turning_frames);
    };
    const motions = &instance.view.motions;
    // What has had no frame yet stands, where none is on its way: in a picture, and in a
    // game that is paused.
    if (motions.clock == 0 and (self.screen_state.motion.is_picture or self.play_state != .playing)) return;
    const scale = ui.layout.scaleOf(&self.theme, width, height) * instance.view.larger();
    ui.motion_paint.apply(&instance.world, motions, rest, drawn, scale);
}

/// `zigame.ui.play([screen,] widget)`: the movements of a widget that wait for it begin,
/// again when they are on their way. False when there is no such widget or none waits.
pub fn fromScript(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const hit = screen_ops.findScreenWidget(self, screen_name, widget_name) orelse return false;
    if (self.resimulating) return hit.instance.world.hasComponent(hit.entity, ui.motions.Motion);
    return hit.instance.view.motions.play(&hit.instance.world, hit.entity);
}

test {
    _ = @import("motion_ops_tests.zig");
}
