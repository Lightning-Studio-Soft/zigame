//! **The scene tree's chips and the tag-colour swatches**.
//!
//! A tree row carries one chip after its name: the entity's `Tag`, in the tag's
//! colour — or, while the filter is a `%layer` one, the collision layer it is
//! on, in the neutral tone (a layer has no colour of its own). A click on the
//! chip selects every entity with that tag (or on that layer); the drawer does
//! the selecting, this file only draws.
//!
//! **Theme-safe by construction.** The tag's colour is never painted behind
//! text as it is: the chip is its TONAL surface (`statusSoft`, mixed towards
//! the theme's own background) with its tonal ink (`onStatusSoft`) — the pair
//! the design system uses for a danger or success pill — and when that ink does
//! not reach 4.5:1 on that surface (a person's own dark `#rrggbb`), the theme's
//! primary text colour is used instead. `tag_chip_tests.zig` measures every
//! palette colour and the fallback.
//!
//! **On whole pixels at 175 %.** The button that takes the click is the row's
//! full 28 logical px tall (a clickable must be 24 or more on both axes, and 28
//! is what the eye and the lock are), and it paints nothing itself; the pill
//! inside it is 20 px tall and centred, so its top edge is 4 logical px down —
//! 7 physical at 175 %, where a 24 px pill would sit 3.5 px down and put every
//! chip's edge on a half pixel.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const tag_colors = @import("../project/tag_colors.zig");

/// How tall the painted pill is, logical px.
pub const pill_height: f32 = 20;
/// How tall the click target around it is: the tree's row height.
pub const target_height: f32 = 28;
/// The widest a chip's word may be before it is cut with an ellipsis, logical
/// px — room for "collectible" at the tree's font, and no more: the name
/// beside it is what a row is for.
pub const text_max: f32 = 64;
/// The smallest a chip is wide, so a one-letter tag is still a 24 px target.
pub const min_width: f32 = 24;
/// A swatch in the row menu: the square the tree's other buttons are.
pub const swatch_size: f32 = 28;
/// How thick the ring round the chosen swatch is, logical px.
pub const ring_width: f32 = 2;
/// The contrast a chip's word must reach on its surface.
pub const min_contrast: f32 = 4.5;

/// The three colours one chip is painted with.
pub const Colors = struct {
    fill: dvui.Color,
    fill_hover: dvui.Color,
    ink: dvui.Color,
};

/// A tag colour as a dvui colour.
pub fn colorOf(rgb: tag_colors.Rgb) dvui.Color {
    return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .a = 255 };
}

/// **A tag chip's colours**: the colour's tonal surface and its tonal ink, or
/// the theme's primary text where the tonal ink would not read.
pub fn tagColors(rgb: tag_colors.Rgb) Colors {
    const theme = ds.tokens.current;
    const base = colorOf(rgb);
    const fill = theme.statusSoft(base);
    const tonal = theme.onStatusSoft(base);
    return .{
        .fill = fill,
        .fill_hover = theme.statusSoftHover(base),
        .ink = if (ds.contrastRatio(tonal, fill) >= min_contrast) tonal else theme.text_primary,
    };
}

/// A layer chip's colours: the neutral readout tone (a layer has no colour).
pub fn layerColors() Colors {
    const theme = ds.tokens.current;
    return .{
        .fill = theme.surface_3,
        .fill_hover = theme.surface_4,
        .ink = theme.text_secondary,
    };
}

/// What one chip did this frame.
pub const ChipResult = struct {
    /// It was clicked; `mod` is what was held.
    clicked: bool = false,
    ctrl: bool = false,
    /// Where the click target is, physical px — what a test aims at.
    rect: dvui.Rect.Physical = .{},
};

/// **Draw one chip** in a tree row: `text` on a pill in `colors`, inside a
/// transparent row-high button. `id_extra` makes it unique in the list.
pub fn drawChip(id_extra: usize, text: []const u8, colors: Colors) ChipResult {
    const theme = ds.tokens.current;
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{ .draw_focus = false }, .{
        .id_extra = id_extra,
        .margin = .{},
        .padding = .{},
        .background = false,
        .min_size_content = .{ .w = min_width, .h = target_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = target_height },
        .gravity_y = 0.5,
    });
    button.processEvents();
    const pad_x = layout.snap(theme.space_xs);
    var pill = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .background = true,
        .color_fill = .{ .color = if (button.hovered()) colors.fill_hover else colors.fill },
        .corners = dvui.CornerRect.round(pill_height / 2),
        .padding = ds.paddingXY(pad_x, 0),
        .min_size_content = .{ .w = min_width - 2 * pad_x, .h = pill_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = pill_height },
        .gravity_y = 0.5,
    });
    dvui.labelNoFmt(@src(), text, .{}, .{
        .id_extra = id_extra,
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = colors.ink },
        .padding = .{},
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .max_size_content = .{ .w = text_max, .h = pill_height },
    });
    pill.deinit();
    var result: ChipResult = .{ .rect = button.data().borderRectScale().r };
    result.clicked = button.clicked();
    // Which modifier the click carried: the release over this chip (dvui
    // stamps a mouse event with the modifiers held at the time).
    if (result.clicked) {
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            const mouse = event.evt.mouse;
            if (mouse.action != .release or !result.rect.contains(mouse.p)) continue;
            result.ctrl = @import("shortcuts.zig").primaryHeld(mouse.mod);
        }
    }
    button.deinit();
    return result;
}

/// What a swatch strip was asked for.
pub const Choice = union(enum) {
    /// Back to the colour the tag's name picks.
    automatic,
    /// A palette swatch, by name (`tag_colors.palette`).
    named: []const u8,
};

/// The dvui tag of each swatch, for a test's real mouse: `tree.swatch.<name>`.
pub const swatch_tags = blk: {
    var names: [tag_colors.palette.len][]const u8 = undefined;
    for (tag_colors.palette, 0..) |swatch, index| names[index] = "tree.swatch." ++ swatch.name;
    break :blk names;
};
/// The Auto button's tag.
pub const auto_tag = "tree.swatch.auto";

/// **The row menu's colour strip**: Auto, then the eight palette swatches, the
/// current one ringed. Answers what was clicked, or null.
pub fn drawSwatches(current: tag_colors.Resolved) ?Choice {
    const theme = ds.tokens.current;
    var strip = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_2xs)),
    });
    defer strip.deinit();
    var choice: ?Choice = null;
    if (ds.button(@src(), "Auto").variant(if (current.saved) .ghost else .outlined).size(.sm).tag(auto_tag).gravityY(0.5).draw()) {
        choice = .automatic;
    }
    for (tag_colors.palette, 0..) |swatch, index| {
        const chosen = current.saved and std.meta.eql(current.rgb, swatch.rgb);
        // The chosen one wears a ring; the others give the ring's width to
        // padding instead, so the square is the same size either way. (A ring
        // in the swatch's own colour drew dark seams in its corners, where
        // the border's and the fill's antialiasing meet.)
        const ring = layout.snap(ring_width);
        const inner = swatch_size - 2 * ring;
        var button: dvui.ButtonWidget = undefined;
        button.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = index,
            .tag = swatch_tags[index],
            .margin = .{},
            .padding = if (chosen) .{} else dvui.Rect.all(ring),
            .background = true,
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .border = if (chosen) dvui.Rect.all(ring) else .{},
            .color_border = .{ .color = theme_dvui.onGlass(.primary) },
            .color_fill = .{ .color = colorOf(swatch.rgb) },
            .color_fill_hover = .{ .color = colorOf(swatch.rgb) },
            .color_fill_press = .{ .color = colorOf(swatch.rgb) },
            .min_size_content = .{ .w = inner, .h = inner },
            .max_size_content = .{ .w = inner, .h = inner },
            .gravity_y = 0.5,
        });
        button.processEvents();
        button.drawBackground();
        if (button.clicked()) choice = .{ .named = swatch.name };
        button.deinit();
    }
    return choice;
}

test {
    _ = @import("tag_chip_tests.zig");
}
