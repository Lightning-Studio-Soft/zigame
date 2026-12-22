//! **Every permission prompt is skipped: where the chat says so.**
//! While the person's switch is on in a trusted project (or this run's
//! `--dangerously-skip-permissions`), the composer's agent pill is in the
//! danger tint with a crossed-out shield, always: it is part of the input, so
//! nothing in the chat scrolls it away or covers it. Not by colour alone: the
//! shield, the words on hover, and the agent picker, which says what is
//! skipped beside the way to turn it off. Only the person's Ask first there
//! (or `/bypass_permissions off`, Settings → Permissions, `zigame permissions
//! <dir> bypass off`) ends it. The driver's `editor_status` says the same.
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;

/// What the pill says on hover while it is on.
pub const pill_text = "Every permission prompt is skipped in this project. Click to turn it off.";
/// What the agent picker says under the modes while it is on.
pub const picker_text = "Commands, edits and downloads run without asking. Ask first turns it off.";

/// A live agent session skips every prompt.
pub fn shown(self: *const ChatPane) bool {
    return switch (self.mode) {
        .live => |agent| agent.bypassOn(),
        .demo => false,
    };
}
