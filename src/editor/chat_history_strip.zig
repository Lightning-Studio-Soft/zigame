//! **The history controls** of the chat's top row (`chat_top_row.zig`): Undo and
//! Redo, the icon each checkpoint kind wears, and a checkpoint's picture.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");

/// The modifier's name in a hint: `Cmd` on macOS, `Ctrl` elsewhere.
const host_look = @import("host_look.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const thumbnail = @import("thumbnail.zig");
const history_cards = @import("history_cards.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;

/// The icon a checkpoint kind wears. One comptime name per arm:
/// `ds.Source.namedIcon` needs a comptime name, and the SVG→TVG cache is
/// keyed by the bytes' pointer, so each kind is cached once.
pub fn historyIcon(kind: history_cards.RowKind) ds.Source {
    return switch (kind) {
        .agent_turn => ds.Source.namedIcon("hist-agent", ds.icons.sparkles),
        .direct_edit => ds.Source.namedIcon("hist-edit", ds.icons.square_pen),
        .rollback => ds.Source.namedIcon("hist-rollback", ds.icons.rotate_ccw),
        .restore => ds.Source.namedIcon("hist-restore", ds.icons.archive_restore),
        .undo => ds.Source.namedIcon("hist-undo", ds.icons.undo),
        // A redo is not an undo wearing the same face: it is the change
        // coming BACK (`history_cards.RowKind`).
        .redo => ds.Source.namedIcon("hist-redo", ds.icons.redo),
        // A lane merged back: one checkpoint (`history_cards.Row.lane`).
        .merge => ds.Source.namedIcon("hist-merge", ds.icons.git_merge),
        // An upgrade taken: one checkpoint, the engine with the files.
        .upgrade => ds.Source.namedIcon("hist-upgrade", ds.icons.circle_arrow_up),
        .version => ds.Source.namedIcon("hist-version", ds.icons.tag),
        .fork_point => ds.Source.namedIcon("hist-fork", ds.icons.git_branch),
        .other => ds.Source.namedIcon("hist-other", ds.icons.git_commit_horizontal),
    };
}

/// True when the pointer is inside `rect`. dvui reports `hovered` only for
/// the widget holding the mouse capture, so anything that wants to know
/// "is the pointer over me" has to ask geometrically (the same rule that
/// makes the scene tree's drag-to-reparent find its target by geometry).
pub fn pointerOver(rect: dvui.Rect.Physical) bool {
    return rect.contains(dvui.currentWindow().mouse_pt);
}

/// Undo and Redo, enabled by exactly the reading `Ctrl+Z` and `Ctrl+Y` use
/// — `Model.stack`, which walks the RUN of subjects rather than reading
/// HEAD's alone. HEAD is a `Revert "…"` after one undo, so the old reading
/// greyed Undo out while the key went on working (docs/HISTORY.md → "Undo
/// and redo is a stack").
pub fn drawUndoRedo(self: *ChatPane) void {
    const can_undo = self.history.stack.undo != null;
    const can_redo = self.history.stack.redo != null;
    var what_buffer: [96]u8 = undefined;
    // A merge undoes as one checkpoint, and the tooltip says it is the lane's.
    const undo_what = if (self.history.undoRow()) |row|
        history_cards.undoWhat(row, &what_buffer)
    else
        std.fmt.bufPrint(&what_buffer, "\"{s}\"", .{self.history.head_caption}) catch self.history.head_caption;
    {
        var wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
        const wrap_rect = wrap.data().rectScale().r;
        const clicked = ds.iconButton(@src(), "history_undo", ds.icons.undo)
            .tag(chat_pane.undo_tag)
            .variant(.ghost)
            .size(.sm)
            .disabled(!can_undo)
            .draw();
        wrap.deinit();
        var tip_buffer: [128]u8 = undefined;
        const tip = if (can_undo)
            std.fmt.bufPrint(&tip_buffer, "Undo {s} ({s}+Z)", .{ undo_what, host_look.primary() }) catch host_look.text("Undo ({primary}+Z)")
        else
            "Nothing left to undo";
        ds.tooltip(@src(), wrap_rect).text(tip).draw();
        if (clicked) self.queue(.history_undo);
    }
    {
        var wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
        const wrap_rect = wrap.data().rectScale().r;
        const clicked = ds.iconButton(@src(), "history_redo", ds.icons.redo)
            .tag(chat_pane.redo_tag)
            .variant(.ghost)
            .size(.sm)
            .disabled(!can_redo)
            .draw();
        wrap.deinit();
        var redo_buffer: [96]u8 = undefined;
        ds.tooltip(@src(), wrap_rect)
            .text(if (self.history.redoRow()) |row|
                std.fmt.bufPrint(&redo_buffer, "Redo \"{s}\" ({s}+Y)", .{ row.caption, host_look.primary() }) catch host_look.text("Redo ({primary}+Y)")
            else
                "Nothing left to redo")
            .draw();
        if (clicked) self.queue(.history_redo);
    }
}

pub fn drawStripDivider(src: std.builtin.SourceLocation) void {
    const theme = ds.tokens.current;
    // ⚠ No margin: the row's gap is the spacing, and a margin on a 1 px
    // box makes `ui_lint.elided` read it as "wants 5, has 1" — the margin is
    // not in dvui's capture, so it is estimated from the vertical axis,
    // where this box has none.
    var divider = dvui.box(src, .{}, .{
        .min_size_content = .{ .w = layout.snap(theme.border_width), .h = 12 },
        .gravity_y = 0.5,
        .background = true,
        .color_fill = .{ .color = theme.border },
    });
    divider.deinit();
}

/// A checkpoint's picture, or a plate with its kind's icon when it has none —
/// one made while no editor was open, on another machine or by an older build.
/// That is not an error, so it does not look like one: the plate says what the
/// checkpoint is, never "image missing".
pub fn drawThumbnail(self: *ChatPane, src: std.builtin.SourceLocation, row: history_cards.Row, width: f32, height: f32, id_extra: usize) void {
    const short = row.short;
    const theme = ds.tokens.current;
    if (self.thumbs.get(self.session, short)) |bytes| {
        if (thumbnail.draw(src, bytes, .{ .w = width, .h = height }, .{
            .id_extra = id_extra,
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .gravity_y = 0.5,
        })) return;
    }
    var placeholder = dvui.box(src, .{}, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = width, .h = height },
        .background = true,
        .color_fill = .{ .color = theme.surface_2 },
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .gravity_y = 0.5,
    });
    // ⚠ **Sized to the slot and CENTRED.** An `icon_sm` glyph in the
    // top-left corner of a 96 x 54 plate does not read as a symbol, it reads
    // as dvui's missing-glyph box — which is exactly what the live drive
    // called it (2026-09-05): a third of the slot's short side, both
    // gravities 0.5, and quieter than the caption beside it.
    const glyph = layout.snap(@max(theme.icon_md, @round(height / 3)));
    if (historyIcon(row.kind).resolveToTvg()) |resolved| {
        dvui.icon(@src(), resolved.name, resolved.bytes, .{
            .fill_color = .{ .color = theme.text_ghost },
            .stroke_color = .{ .color = theme.text_ghost },
        }, .{
            .id_extra = id_extra,
            .min_size_content = .{ .w = glyph, .h = glyph },
            .gravity_x = 0.5,
            .gravity_y = 0.5,
        });
    }
    placeholder.deinit();
}
