//! **The danger line**:
//! while every permission prompt is skipped in this project — the
//! person's switch in a trusted project, or this run's
//! `--dangerously-skip-permissions` — a danger-coloured line over the
//! conversation says so, with a Turn off the keyboard reaches (Tab). Nothing
//! else in the chat may hide it: it is drawn before the checkpoint strip, in
//! every mode but the scripted demo, and only the person's Turn off (or
//! `/bypass_permissions off`, Settings → Permissions, `zigame permissions
//! <dir> bypass off`) ends it. The driver's `editor_status` says the same.
//!
//! A method of `ChatPane`, re-declared on it (`chat_pane.zig`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chat_pane = @import("chat_pane.zig");
const chat_commands = @import("chat_commands.zig");
const ChatPane = chat_pane.ChatPane;

/// The line's tag, and its Turn off's.
pub const tag = "chat.bypass";
pub const off_tag = "chat.bypass.off";
/// What it says.
pub const text = "Every permission prompt is skipped in this project";

/// The line is up: a live agent session skips every prompt.
pub fn shown(self: *const ChatPane) bool {
    return switch (self.mode) {
        .live => |agent| agent.bypassOn(),
        .demo => false,
    };
}

pub fn drawBypassLine(self: *ChatPane) void {
    if (!shown(self)) return;
    const theme = ds.tokens.current;
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_2xs)),
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .background = true,
        .color_fill = .{ .color = theme.dangerSoft() },
        .border = .{ .h = layout.snap(theme.border_width) },
        .color_border = .{ .color = theme.destructive },
        .tag = tag,
    });
    defer line.deinit();
    dvui.labelNoFmt(@src(), text, .{ .ellipsize = true }, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.onDangerSoft() },
    });
    if (layout.button(@src(), "Turn off", .danger).tag(off_tag).gravityY(0.5).draw()) chat_commands.turnOffBypass(self);
}
