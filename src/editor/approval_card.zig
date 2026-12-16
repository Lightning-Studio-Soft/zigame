//! **The approval card**: what the agent (or a `/` command) asks to do, whole,
//! over **Allow once · Always allow · Deny**.
//! `ds.chat.approvalCard`'s look with one difference: its detail is
//! a label of one line, cut at the card's edge, and this one shows every
//! character (`approval_text.zig` writes the words).
//!
//! The request is drawn in rows of the monospaced font. Up to `max_rows` the card
//! grows with it; past that it scrolls inside the card, under a line that says
//! which lines are in view and how many are left, so the buttons stay on screen
//! however long the request is. Only the rows in view are drawn: a file of
//! 50,000 lines costs a frame what one of 20 does.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const approval_text = @import("approval_text.zig");
const conversation = @import("conversation.zig");

const Approval = conversation.Approval;
const ApprovalChoice = conversation.ApprovalChoice;

/// The most rows of a request the card shows at once, and the fewest when the
/// conversation is short.
pub const max_rows = 16;
pub const min_rows = 3;
/// What the rest of the card takes of the conversation's height.
const other_height = 270;
/// Room for the scroll bar that lies over the rows.
const bar_width = 10;

pub const Options = struct {
    id_extra: usize,
    /// Whether the card takes "what you want instead".
    note: bool = true,
};

/// Draw `approval`; returns the button pressed. `allocator` keeps the rows
/// (the conversation's arena).
pub fn draw(src: std.builtin.SourceLocation, allocator: std.mem.Allocator, approval: *Approval, options: Options) ApprovalChoice {
    const theme = ds.tokens.current;
    var choice: ApprovalChoice = .none;
    // How tall the conversation is, before the request's own scroll area.
    const view: f32 = if (dvui.ScrollContainerWidget.current()) |transcript| transcript.si.viewport.h else 0;

    var card = dvui.box(src, .{ .dir = .vertical, .gap = theme.space_sm }, .{
        .id_extra = options.id_extra,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme_dvui.approvalFill() },
        .color_border = .{ .color = theme.accent },
        .border = ds.border(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(theme.space_sm),
    });
    defer card.deinit();

    sentence(@src(), approval.title, ds.fontMedium(theme.font_size_md), theme.text_primary);
    if (approval.about.len > 0) sentence(@src(), approval.about, ds.font(theme.font_size_md), theme.text_secondary);
    if (approval.detail.len > 0) drawRequest(allocator, approval, view);
    {
        // The buttons sit a little apart from the text above them.
        var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .margin = ds.paddingEach(theme.space_2xs, 0, 0, 0) });
        defer actions.deinit();
        if (ds.button(@src(), "Allow once").variant(.filled).size(.sm).draw()) choice = .allow_once;
        if (ds.button(@src(), "Always allow").variant(.outlined).size(.sm).draw()) choice = .allow_always;
        if (ds.button(@src(), "Deny").variant(.danger).size(.sm).fillColor(.transparent).draw()) choice = .deny;
    }
    if (approval.always.len > 0) {
        var buffer: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "Always allow: {s} in this project, not only this one.", .{approval.always}) catch "Always allow: every call of this tool in this project, not only this one.";
        sentence(@src(), text, ds.font(theme.font_size_sm), theme.text_secondary);
    }
    if (options.note) {
        _ = ds.textInput(@src(), &approval.note).size(.sm).placeholder("Tell it what you want instead").expand(.horizontal).draw();
    }
    return choice;
}

/// A label while it fits on one line, else the same words wrapped.
fn sentence(src: std.builtin.SourceLocation, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    const options: dvui.Options = .{ .font = font, .color_text = .{ .color = color } };
    const pad = dvui.LabelWidget.defaults.paddingGet();
    const room = dvui.parentGet().data().contentRect().w - pad.x - pad.w;
    if (font.textSize(text).w <= room) {
        dvui.labelNoFmt(src, text, .{}, options);
    } else {
        theme_dvui.words(src, text, options.override(.{ .padding = pad }));
    }
}

fn drawRequest(allocator: std.mem.Allocator, approval: *Approval, view: f32) void {
    const theme = ds.tokens.current;
    const font = dvui.Font.theme(.mono).withSize(@floatFromInt(theme.font_size_md));
    const pad = dvui.LabelWidget.defaults.paddingGet();
    const height = layout.snapUp(font.textHeight());
    const advance = font.textSize("MMMMMMMMMMMMMMMM").w / 16;
    const room = dvui.parentGet().data().contentRect().w - pad.x - pad.w - bar_width;
    const columns: u32 = if (room > 0 and advance > 0) @intFromFloat(@max(8, @min(1000, room / advance))) else 40;
    if (approval.rows_columns != columns) {
        approval_text.wrap(allocator, &approval.rows, approval.detail, columns) catch {
            // Never half a request: say so, and leave only Deny a safe answer.
            dvui.labelNoFmt(@src(), "Out of memory: the request cannot be shown. Deny it.", .{}, .{ .color_text = .{ .color = theme.destructive } });
            return;
        };
        approval.rows_columns = columns;
    }
    const count = approval.rows.items.len;
    const fitting = rowsFor(view, height);
    if (count == 1) {
        // The design system's own detail line, to the pixel.
        dvui.labelNoFmt(@src(), approval_text.row(approval.detail, approval.rows.items, 0), .{}, .{ .font = font, .color_text = .{ .color = theme.text_secondary } });
        return;
    }
    if (count <= fitting) {
        var block = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = pad });
        defer block.deinit();
        for (0..count) |index| drawRow(approval, index, font, height);
        return;
    }

    const shown_height = @as(f32, @floatFromInt(fitting)) * height;
    const top: usize = @min(count - fitting, @as(usize, @intFromFloat(@max(0, approval.scroll.viewport.y) / height)));
    {
        var area = dvui.scrollArea(@src(), .{
            .scroll_info = &approval.scroll,
            .frame_viewport = .{ .x = 0, .y = layout.snapDown(approval.scroll.viewport.y) },
            .vertical_bar = .auto_overlay,
        }, .{
            .expand = .horizontal,
            .background = false,
            .min_size_content = .{ .w = 0, .h = shown_height },
            .max_size_content = .height(shown_height),
            .border = ds.border(theme.border_width),
            .color_border = .{ .color = theme.border },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = pad,
        });
        defer area.deinit();
        // A tab stop: the arrow and page keys scroll it once it has the focus.
        if (area.scroll) |*container| dvui.tabIndexSet(container.data().id, null, area.data().borderRectScale().r);
        var rows = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer rows.deinit();
        const end = @min(count, top + fitting + 2);
        space(@src(), top, height);
        for (top..end) |index| drawRow(approval, index, font, height);
        space(@src(), count - end, height);
    }
    const left = count - top - fitting;
    var buffer: [128]u8 = undefined;
    const text = if (left > 0)
        std.fmt.bufPrint(&buffer, "Lines {d}\u{2013}{d} of {d}: scroll for {d} more", .{ top + 1, top + fitting, count, left })
    else
        std.fmt.bufPrint(&buffer, "Lines {d}\u{2013}{d} of {d}: the end", .{ top + 1, count, count });
    dvui.labelNoFmt(@src(), text catch unreachable, .{}, .{ .font = ds.font(theme.font_size_sm), .color_text = .{ .color = if (left > 0) theme.text_primary else theme.text_secondary } });
}

/// How many rows the card shows at once in a conversation `view` tall (0 while
/// nobody knows): as many as leave room for the title and the buttons.
pub fn rowsFor(view: f32, height: f32) usize {
    if (view <= 0 or height <= 0) return max_rows;
    const room = @max(0, view - other_height) / height;
    return std.math.clamp(@as(usize, @intFromFloat(room)), min_rows, max_rows);
}

fn drawRow(approval: *const Approval, index: usize, font: dvui.Font, height: f32) void {
    dvui.labelNoFmt(@src(), approval_text.row(approval.detail, approval.rows.items, index), .{}, .{
        .id_extra = index,
        .font = font,
        .color_text = .{ .color = ds.tokens.current.text_secondary },
        .padding = dvui.Rect.all(0),
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .height(height),
    });
}

/// The rows above or below the ones in view.
fn space(src: std.builtin.SourceLocation, rows: usize, height: f32) void {
    _ = dvui.spacer(src, .{ .min_size_content = .{ .w = 0, .h = @as(f32, @floatFromInt(rows)) * height } });
}

test "the approval card shows fewer rows in a short conversation, and never too few to read" {
    try std.testing.expectEqual(@as(usize, max_rows), rowsFor(0, 17));
    try std.testing.expectEqual(@as(usize, max_rows), rowsFor(900, 17));
    try std.testing.expectEqual(@as(usize, 7), rowsFor(other_height + 7.5 * 17, 17));
    try std.testing.expectEqual(@as(usize, min_rows), rowsFor(100, 17));
}
