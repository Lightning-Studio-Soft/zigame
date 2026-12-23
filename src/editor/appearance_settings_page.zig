//! Settings → Appearance: how the editor looks, the person's own and in
//! `editor.json` (`settings.zig`), applied at once.
//!
//! The interface size and the high-contrast theme are not applied here: the
//! frame loop applies what the store says BETWEEN frames (`appearance.apply`),
//! because a scale or a palette changed half-way through a frame paints half
//! the panes in each.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const appearance = @import("appearance.zig");
const rows = @import("settings_rows.zig");
const settings = @import("settings.zig");

/// The reduced-transparency switch.
pub const transparency_tag = "settings-transparency";
/// The reduced-motion switch.
pub const motion_tag = "settings-motion";
/// The switch for the offers over the chat box (`tips.zig`).
pub const tips_tag = "settings-tips";
/// The interface size's `−` and `+` buttons and the readout between them.
pub const ui_smaller_tag = "settings-ui-smaller";
pub const ui_larger_tag = "settings-ui-larger";
pub const ui_scale_readout_tag = "settings-ui-scale";
/// The high-contrast switch.
pub const high_contrast_tag = "settings-high-contrast";

/// The interface size's readout: room for "200 %" in the small mono face.
const readout_column: f32 = 48;

pub const Page = struct {
    scroll: dvui.ScrollInfo = .{},

    /// `current` is what the store holds, or a copy of it where nothing saves
    /// (a test fixture). True when a preference changed.
    pub fn draw(self: *Page, current: *settings.Settings, stored: bool, height: f32) bool {
        var changed = false;
        const body = rows.body(@src(), &self.scroll, height, "appearance.viewport");
        defer body.end();
        {
            var card = rows.card(@src(), 0, "Size and contrast");
            defer card.end();
            if (drawSize(&card, current)) changed = true;
            var high_contrast = current.theme == .high_contrast;
            if (card.toggle(@src(), .high_contrast, high_contrast_tag, &high_contrast)) {
                current.theme = if (high_contrast) .high_contrast else .standard;
                changed = true;
            }
        }
        {
            var card = rows.card(@src(), 1, "Glass and motion");
            defer card.end();
            // The live answer, so the switch agrees with what is on screen
            // even when nothing persists it.
            var reduced = if (stored) current.reduced_transparency else !chrome.backdropCapture();
            if (card.toggle(@src(), .reduced_transparency, transparency_tag, &reduced)) {
                chrome.applyPreference(reduced);
                current.reduced_transparency = reduced;
                changed = true;
            }
            var still = if (stored) current.reduced_motion else ds.motion.reduced();
            if (card.toggle(@src(), .reduced_motion, motion_tag, &still)) {
                // At once, not at the next frame's `appearance.apply`: the
                // switch itself is the first thing that should stop moving.
                ds.motion.setReduced(still);
                current.reduced_motion = still;
                changed = true;
            }
        }
        {
            var card = rows.card(@src(), 2, "The chat");
            defer card.end();
            if (card.toggle(@src(), .tips, tips_tag, &current.tips.on)) changed = true;
        }
        return changed;
    }
};

fn drawSize(card: *rows.Card, current: *settings.Settings) bool {
    const theme = ds.tokens.current;
    var changed = false;
    var line = card.row(@src(), .interface_size, .{});
    defer line.end();
    const percent = appearance.clampPercent(current.ui_scale_percent);
    if (ds.iconButton(@src(), "ui_smaller", ds.icons.minus).tag(ui_smaller_tag).variant(.outlined).size(.sm).disabled(percent <= appearance.min_ui_scale_percent).draw()) {
        current.ui_scale_percent = appearance.step(percent, .smaller);
        changed = true;
    }
    var buffer: [8]u8 = undefined;
    dvui.labelNoFmt(@src(), std.fmt.bufPrint(&buffer, "{d} %", .{appearance.clampPercent(current.ui_scale_percent)}) catch "", .{ .align_x = 0.5 }, .{
        .tag = ui_scale_readout_tag,
        .font = ds.fontMono(theme.font_size_sm),
        .color_text = .{ .color = chrome.onGlass(.primary) },
        .min_size_content = .{ .w = readout_column, .h = 0 },
        .max_size_content = .{ .w = readout_column, .h = dvui.max_float_safe },
        // No `gravity_x`: a child of a horizontal row with a gravity strictly
        // between 0 and 1 is placed like an overlay, in the middle of the row.
        .gravity_y = 0.5,
    });
    if (ds.iconButton(@src(), "ui_larger", ds.icons.plus).tag(ui_larger_tag).variant(.outlined).size(.sm).disabled(percent >= appearance.max_ui_scale_percent).draw()) {
        current.ui_scale_percent = appearance.step(percent, .larger);
        changed = true;
    }
    return changed;
}
