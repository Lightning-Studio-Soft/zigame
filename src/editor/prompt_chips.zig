//! **The example prompts, as chips in the empty chat**.
//!
//! A fresh project's chat is a blank column and a box that says "Ask for
//! anything…" — which is exactly the moment a person does not know what to ask.
//! The project's own `prompts.json` (three per template, `project/prompts.zig`)
//! is offered at the top of the conversation as chips: the platformer's are about
//! jumping and coins, the top-down game's about enemies and pickups.
//!
//! **A click FILLS the composer; it never sends.** A prompt that goes to the
//! agent is a paid turn, so the chip only puts the sentence in the box, where
//! the person reads it, changes it and presses Enter themselves. The pane does
//! the filling (`ChatPane.fillComposer`) — this file only draws and answers
//! which chip was pressed.
//!
//! **Shown while the chat is empty and the box is too**: no message has been
//! sent in this pane (`/clear` brings them back) and nothing is typed. The
//! second half is what keeps a click from ever overwriting a message being
//! written — and once a chip fills the box, the chips step aside for it.
//!
//! Under them is **See what zigame can do**, which opens that sheet
//! (`features_sheet.zig`): three prompts don't say what else there is.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const prompts = @import("../project/prompts.zig");

/// One tag per chip, so a test (and `zigame ui dump`) names each one.
pub const chip_tags = [prompts.max_prompts][]const u8{
    "chat-prompt-0",
    "chat-prompt-1",
    "chat-prompt-2",
    "chat-prompt-3",
    "chat-prompt-4",
    "chat-prompt-5",
};

/// The group's own tag.
pub const group_tag = "chat-prompts";
/// "See what zigame can do", under the prompts.
pub const features_tag = "chat-prompt-features";

/// Whether the chips belong on screen: the conversation has no user message
/// yet and the composer is empty.
pub fn shouldShow(has_user_message: bool, composer_empty: bool) bool {
    return !has_user_message and composer_empty;
}

/// What was pressed this frame.
pub const Pressed = union(enum) {
    none,
    /// A prompt, by its place in the list: into the box.
    prompt: usize,
    /// The sheet "What zigame can do".
    features,
};

/// Draw the heading and one chip per prompt, and under them the way to
/// everything else. A project without prompts has that one alone.
pub fn draw(list: *const prompts.Prompts) Pressed {
    const theme = ds.tokens.current;
    var group = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
        .expand = .horizontal,
        .tag = group_tag,
    });
    defer group.deinit();
    var pressed: Pressed = .none;
    if (list.count > 0) {
        heading(@src(), 0, "Try one of these", ds.fontMedium(theme.font_size_md), theme.text_secondary);
        heading(@src(), 1, "A click puts it in the box below. Nothing is sent until you press Enter.", ds.font(theme.font_size_md), theme.text_muted);
        for (0..list.count) |index| {
            if (chip(index, list.get(index))) pressed = .{ .prompt = index };
        }
    }
    // No chip: it opens a sheet and puts nothing in the box. Its picture begins
    // where the lines above it begin.
    if (layout.lineButton(@src(), "See what zigame can do").icon("compass", ds.icons.compass).iconFirst().tag(features_tag).draw()) pressed = .features;
    return pressed;
}

/// One chip: a sparkle and the sentence, wrapped. True when clicked.
fn chip(index: usize, text: []const u8) bool {
    const theme = ds.tokens.current;
    const key = hoverKey(index);
    const was_hovered = dvui.dataGetPtrDefault(null, key, "_zg_prompt_hover", bool, false);
    const padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_sm));
    const border = ds.border(theme.border_width);
    var box = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .id_extra = index,
        .expand = .horizontal,
        // **At least one control tall.** A one-line prompt ("Make a red ball
        // bounce on the ground") drew a 23-pixel chip, under the 24 px hit
        // target (`ui_lint.hit_target`, found by `provider_picker_tests.zig`
        // over the `empty` template, 2026-09-26): the content's floor is the
        // editor's control height less the chip's own padding and border.
        .min_size_content = .{ .w = 0, .h = @max(0, layout.control_height - padding.y - padding.h - border.y - border.h) },
        .background = true,
        .color_fill = .{ .color = if (was_hovered.*) theme.surface_3 else theme.surface_2 },
        .color_border = .{ .color = if (was_hovered.*) theme.accent else theme.border },
        .border = border,
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = padding,
        .tag = chip_tags[index],
        // Named, so the layout lint knows it is a click target (`hit_target`).
        .name = "PromptChip",
    });
    var hovered = false;
    const clicked = dvui.clicked(box.data(), .{ .hover_cursor = .hand, .hovered = &hovered });
    ds.icon(@src(), ds.Source.namedIcon("prompt-chip", ds.icons.sparkles)).style(.accent).size(.sm).gravityY(0.5).draw();
    {
        var text_layout = dvui.textLayout(@src(), .{ .break_lines = true }, .{
            .expand = .horizontal,
            .background = false,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
            .id_extra = index,
        });
        defer text_layout.deinit();
        text_layout.addText(text, .{});
    }
    box.deinit();
    was_hovered.* = hovered;
    return clicked;
}

fn hoverKey(index: usize) dvui.Id {
    return @fromBackingInt(@intCast(0x5a70_0000 + index));
}

/// A line of the heading, wrapped. dvui's `snap_to_pixels` rounds its height;
/// no `ds.snapHeightBox` around it — before dvui-ds 2629c9c that pinned it at its
/// tallest and kept a widened chat column's chips as tall as a narrow one's
/// (`tour.wrappedText`).
fn heading(src: std.builtin.SourceLocation, key: usize, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    var text_layout = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = font,
        .color_text = .{ .color = color },
        .id_extra = key,
    });
    defer text_layout.deinit();
    text_layout.addText(text, .{});
}

test {
    _ = @import("prompt_chips_tests.zig");
}
