//! Settings → Art tools: Blender (its card is the chat's, so the button only
//! opens it) and the person's own Tripo account.
//!
//! ⚠ Nothing here runs `blender --version`: the card does when it opens. A
//! page that did would spawn a process in every editor test that opens it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const rows = @import("settings_rows.zig");
const tripo = @import("tripo_settings_page.zig");
const Session = @import("../ops/ops.zig").Session;

/// Blender's button.
pub const blender_tag = "settings-blender-setup";

pub const Outcome = union(enum) {
    none,
    open_blender_card,
    /// The Tripo key changed: the strip's words.
    changed: []const u8,
};

/// `account` is the sheet's: it is read when the page opens, and its typed key
/// is wiped when the page is left.
pub fn draw(account: *tripo.Page, session: *Session, allocator: std.mem.Allocator, height: f32) Outcome {
    var outcome: Outcome = .none;
    const body = rows.body(@src(), &account.scroll, height, "tripo.viewport");
    defer body.end();
    {
        var card = rows.card(@src(), 0, "Blender");
        defer card.end();
        var line = card.row(@src(), .blender, .{ .name = "Models in Blender" });
        defer line.end();
        if (ds.button(@src(), "Set up Blender…").tag(blender_tag).variant(.outlined).size(.sm).draw()) outcome = .open_blender_card;
    }
    if (account.drawCard(session, allocator)) |said| outcome = .{ .changed = said };
    return outcome;
}
