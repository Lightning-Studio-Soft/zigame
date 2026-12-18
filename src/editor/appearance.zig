//! **How the editor looks to the person using it** (Phase 16, "Accessibility
//! and privacy").
//!
//! Two preferences, both the editor's own and both kept in `editor.json`
//! (`settings.zig`), never in a project — so neither is a checkpoint, and a
//! project opened on somebody else's machine looks the way THEY asked:
//!
//!  - **The interface size** — a scale on top of the display's own, from 80 to
//!    200 per cent. It is dvui's `Window.content_scale`, which dvui folds into
//!    `natural_scale` (physical pixels per logical pixel) at the top of every
//!    frame. Everything the editor lays out is in logical pixels and every edge
//!    goes through `layout.snap` at that natural scale, so a bigger interface is
//!    the same layout on a coarser logical grid: a 1400-pixel-wide window at
//!    150 % is a 933-logical-pixel editor, and the edges still land on whole
//!    physical pixels (`ui_lint_gate_tests.zig` measures every pane at
//!    1.0 × 1.5 and 1.75 × 1.25).
//!  - **The theme** — the standard "zigame glass" palette, or a high-contrast
//!    one whose every text and focus-ring pairing clears WCAG AA
//!    (`theme_dvui.high_contrast_tokens`, measured in `contrast_tests.zig`).
//!
//!  - **Reduced motion** — every animation still: a sheet, a menu, a page or a
//!    notice shows its last state on the frame it is asked for (docs/EDITOR.md
//!    → "Motion"). It is the design system's `ds.motion.setReduced`, which is
//!    dvui's own `reduce_motion`, so dvui's menus and hover washes still too.
//!
//! All are applied BETWEEN frames (`apply`, called by the frame loop before
//! `Window.begin`): the scale is read by `begin` itself, and a theme swapped in
//! the middle of a frame would paint half the panes in each palette.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");

/// Which palette the editor draws with.
pub const Theme = enum {
    /// The zigame glass palette (`theme_dvui.tokens`).
    standard,
    /// Every text, glyph and focus-ring pairing at WCAG AA or better, no
    /// translucency (`theme_dvui.high_contrast_tokens`).
    high_contrast,
};

/// The interface sizes the settings sheet steps through, in per cent. The
/// file may hold any whole number between the two ends; the buttons move to
/// the next of these.
pub const ui_scale_steps = [_]u16{ 80, 90, 100, 110, 125, 150, 175, 200 };
/// The smallest interface size, per cent.
pub const min_ui_scale_percent: u16 = ui_scale_steps[0];
/// The largest interface size, per cent.
pub const max_ui_scale_percent: u16 = ui_scale_steps[ui_scale_steps.len - 1];
/// The size the editor ships at.
pub const default_ui_scale_percent: u16 = 100;

/// What `apply` needs to know.
pub const Preferences = struct {
    ui_scale_percent: u16 = default_ui_scale_percent,
    theme: Theme = .standard,
    reduced_motion: bool = false,
};

/// A per-cent value brought into range: below the smallest is the smallest,
/// above the largest the largest.
pub fn clampPercent(percent: u16) u16 {
    return std.math.clamp(percent, min_ui_scale_percent, max_ui_scale_percent);
}

/// The factor dvui multiplies the display's scale by: 1.25 for 125 %.
pub fn factor(percent: u16) f32 {
    return @as(f32, @floatFromInt(clampPercent(percent))) / 100.0;
}

/// **The next step up or down** from `percent` — what the `+` and `−` buttons
/// answer. A value between two steps (a hand-edited 120) goes to the step in
/// the direction asked, never past it; the ends stay where they are.
pub fn step(percent: u16, direction: enum { smaller, larger }) u16 {
    const current = clampPercent(percent);
    switch (direction) {
        .larger => {
            for (ui_scale_steps) |candidate| {
                if (candidate > current) return candidate;
            }
            return max_ui_scale_percent;
        },
        .smaller => {
            var index: usize = ui_scale_steps.len;
            while (index > 0) : (index -= 1) {
                const candidate = ui_scale_steps[index - 1];
                if (candidate < current) return candidate;
            }
            return min_ui_scale_percent;
        },
    }
}

/// The design tokens a theme draws with.
pub fn tokensFor(theme: Theme) ds.Theme {
    return switch (theme) {
        .standard => theme_dvui.tokens,
        .high_contrast => theme_dvui.high_contrast_tokens,
    };
}

/// The theme `apply` last installed, so a frame that changes nothing costs one
/// comparison. A process global because the design system's tokens are one
/// (`ds.tokens.current`).
var installed_theme: ?Theme = null;

/// **Install `preferences` on `window`, between frames.** Returns true when
/// anything changed (the caller may want to re-measure or re-blur).
///
/// The theme goes to both halves that paint: the design system's tokens
/// (`ds.init`) and dvui's own theme, which dvui's menus, dropdowns and focus
/// rings read — derived from the same tokens, so they cannot disagree.
pub fn apply(window: *dvui.Window, preferences: Preferences) bool {
    var changed = false;
    const wanted_scale = factor(preferences.ui_scale_percent);
    if (window.content_scale != wanted_scale) {
        window.content_scale = wanted_scale;
        changed = true;
    }
    if (installed_theme == null or installed_theme.? != preferences.theme) {
        installTheme(window, preferences.theme);
        changed = true;
    }
    // A flag read where each animation starts: no re-measure needed.
    ds.motion.setReduced(preferences.reduced_motion);
    return changed;
}

/// Put `theme` in `ds.tokens.current` and on the dvui window, whatever was
/// there. The pane harness and the tests call it directly; the editor goes
/// through `apply`.
pub fn installTheme(window: *dvui.Window, theme: Theme) void {
    ds.init(tokensFor(theme));
    window.theme = ds.tokens.dvuiTheme();
    installed_theme = theme;
}

/// The theme last installed, or null before the first `apply`.
pub fn installed() ?Theme {
    return installed_theme;
}

/// Forget what was installed, so the next `apply` installs again. A test that
/// swapped the tokens behind `apply`'s back calls this on its way out.
pub fn forget() void {
    installed_theme = null;
}

test {
    _ = @import("appearance_tests.zig");
    // Reduced motion is one of these preferences; its tests measure every
    // kind of transition it stills.
    _ = @import("motion_tests.zig");
}
