//! **The history cards in the transcript**: a rollback's (or fork switch's, or aside
//! restore's) confirmation card, and `compare`'s answer.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const conversation = @import("conversation.zig");
const chat_pane = @import("chat_pane.zig");
const theme_dvui = @import("theme_dvui.zig");
const ChatPane = chat_pane.ChatPane;
const drawWrapped = chat_pane.drawWrapped;

/// What a rollback, a return-to-latest, a fork switch or an aside restore
/// would do, and the two choices the plan demands. **The action button is
/// disabled until every demanded choice has been made** (`Confirm.ready`),
/// which is the same predicate the op itself enforces — a card that let
/// you press it would only earn a `DeletedChoiceRequired` refusal.
pub fn drawHistoryConfirmCard(self: *ChatPane, card: *conversation.HistoryConfirm, index: usize) void {
    const theme = ds.tokens.current;
    const dangerous = card.deleted.len > 0;
    const totals = card.totals;
    const tint: dvui.Color = if (dangerous) theme.destructive else theme.accent;

    var box = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        // **A card is a PANEL, so its tint is a wash** (dvui-ds `8fa44bc`):
        // area is loudness, and the chip-sized mix across a 400×200 card is
        // a slab. `statusWash` is the further mix that keeps it a tint, and
        // its ink is `onStatusSoft` of the same base — the base colour on
        // its own tint is under the body-text bar.
        .color_fill = .{ .color = theme.statusWash(tint) },
        .color_border = .{ .color = tint },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(theme.space_sm),
    });
    defer box.deinit();

    // ⚠ **Every section in a box of its own**, so no two rows of buttons
    // are stacked siblings of one container: `ui_lint.column` measures
    // every such pair as a form, and the header's title, "Keep them
    // aside" and the footer's spacer are not a column. The recording
    // card is built the same way (Phase 13 gate); found here by the
    // Phase 16 gate, the first test to lint a card with a deletion on it
    // (`chat_pane.zig column: value column 1 starts at 114.29, 66.86 off
    // the column at 47.43`, at 175 %).
    {
        var head = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer head.deinit();
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        ds.icon(@src(), confirmIcon(card.action))
            .style(if (dangerous) .danger else .accent)
            .size(.md)
            .gravityY(0.5)
            .draw();
        // It wraps, as all this card says: cut to a line, in a chat of the usual width at 175 %,
        // the card before a deletion ended "…: this can't be".
        theme_dvui.words(@src(), card.headline, .{
            .color_text = .{ .color = tint },
            .font = ds.fontMedium(theme.font_size_md),
            .gravity_y = 0.5,
        });
    }
    theme_dvui.words(@src(), card.counts_text, .{
        .color_text = .{ .color = theme.text_secondary },
        .font = ds.font(theme.font_size_md),
    });

    drawConfirmFiles(0, card.deleted, totals.deleted, "These files will be DELETED", "", theme.destructive);
    drawConfirmFiles(1, card.restored, totals.restored, "These come back", "", theme.text_muted);
    drawConfirmFiles(2, card.modified, totals.modified, "These change", "", theme.text_muted);
    drawConfirmFiles(3, card.dirty, totals.dirty, "Unsaved edits", card.dirty_size, theme.text_muted);
    const aside = card.keptAside();
    drawConfirmFiles(4, aside.names, aside.count, "Yours, in no checkpoint: kept aside", aside.size, theme.text_muted);
    const saved = card.goIn();
    drawConfirmFiles(5, saved.names, saved.count, "Yours, new: saved first with your edits", saved.size, theme.text_muted);

    if (card.answered) return;

    if (card.needs_deleted) {
        var section = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer section.deinit();
        var choice_buffer: [64]u8 = undefined;
        const question = std.fmt.bufPrint(&choice_buffer, "What happens to the {d} file{s}?", .{
            totals.deleted,
            if (totals.deleted == 1) "" else "s",
        }) catch "What happens to them?";
        theme_dvui.words(@src(), question, .{
            .color_text = .{ .color = theme.text_primary },
            .font = ds.fontMedium(theme.font_size_md),
            .padding = ds.paddingXY(0, theme.space_2xs),
        });
        var choices = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        var delete_buffer: [32]u8 = undefined;
        const delete_label = std.fmt.bufPrint(&delete_buffer, "Delete {d} file{s}", .{
            totals.deleted,
            if (totals.deleted == 1) "" else "s",
        }) catch "Delete them";
        if (ds.button(@src(), delete_label)
            .variant(if (card.deleted_choice == .delete) .danger else .outlined)
            .size(.sm)
            .draw())
        {
            self.queue(.{ .history_confirm = .{ .index = index, .click = .delete_files } });
        }
        if (ds.button(@src(), "Keep them aside")
            .variant(if (card.deleted_choice == .keep_aside) .filled else .outlined)
            .size(.sm)
            .draw())
        {
            self.queue(.{ .history_confirm = .{ .index = index, .click = .keep_aside } });
        }
        choices.deinit();
        // Wrapped, and pointing at the editor's own door: a person who
        // has never opened a terminal is not sent to one (the CLI form,
        // `zigame aside restore <id>`, is in docs/HISTORY.md).
        drawWrapped(@src(), "Kept aside means moved into .zigame/aside/; /history lists them, and its Restore puts them back.", ds.font(theme.font_size_md), theme.text_muted);
    }

    if (card.needs_dirty) {
        var section = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer section.deinit();
        theme_dvui.words(@src(), "You have unsaved edits this would overwrite.", .{
            .color_text = .{ .color = theme.text_primary },
            .font = ds.fontMedium(theme.font_size_md),
            .padding = ds.paddingXY(0, theme.space_2xs),
        });
        var choices = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        if (ds.button(@src(), "Save first")
            .variant(if (card.dirty_choice == .save_first) .filled else .outlined)
            .size(.sm)
            .draw())
        {
            self.queue(.{ .history_confirm = .{ .index = index, .click = .save_first } });
        }
        if (ds.button(@src(), "Discard")
            .variant(if (card.dirty_choice == .discard) .danger else .outlined)
            .size(.sm)
            .draw())
        {
            self.queue(.{ .history_confirm = .{ .index = index, .click = .discard } });
        }
        choices.deinit();
        drawWrapped(@src(), "Discarded files are moved into .zigame/aside/, where they stay; /history can restore or delete them.", ds.font(theme.font_size_md), theme.text_muted);
    }

    if (card.playing) {
        var section = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer section.deinit();
        theme_dvui.words(@src(), "The game is playing, and this rewrites files under it.", .{
            // On the card's own wash, so the lightened status ink rather
            // than the base red (which is 2.32:1 on the accent-tinted
            // variant of this same card).
            .color_text = .{ .color = theme.onDangerSoft() },
            .font = ds.font(theme.font_size_md),
        });
        if (ds.button(@src(), "Stop").variant(.outlined).size(.sm).draw()) {
            self.queue(.{ .history_confirm = .{ .index = index, .click = .stop_play } });
        }
    }
    if (card.problem.len > 0) {
        theme_dvui.words(@src(), card.problem, .{
            .color_text = .{ .color = theme.onDangerSoft() },
            .font = ds.font(theme.font_size_md),
        });
    }

    var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(0, theme.space_2xs),
    });
    defer footer.deinit();
    if (ds.button(@src(), "Cancel").variant(.ghost).size(.sm).draw()) {
        self.queue(.{ .history_confirm = .{ .index = index, .click = .cancel } });
    }
    ds.spacer(@src());
    if (ds.button(@src(), card.actionLabel())
        .variant(if (dangerous) .danger else .filled)
        .size(.sm)
        .disabled(!card.ready())
        .draw())
    {
        self.queue(.{ .history_confirm = .{ .index = index, .click = .confirm } });
    }
}

pub fn confirmIcon(action: conversation.HistoryAction) ds.Source {
    return switch (action) {
        .rollback => ds.Source.namedIcon("confirm-rollback", ds.icons.rotate_ccw),
        .return_to_latest => ds.Source.namedIcon("confirm-return", ds.icons.clock_arrow_up),
        .switch_fork => ds.Source.namedIcon("confirm-switch", ds.icons.git_branch),
        .restore_aside => ds.Source.namedIcon("confirm-restore", ds.icons.archive_restore),
        .delete_aside => ds.Source.namedIcon("confirm-delete", ds.icons.trash_2),
    };
}

/// One named list on the confirmation card. Every path is spelled: a count
/// is what a person clicks past, and the whole point of this card is that
/// they do not. `paths` are the first of `total`; `size` is what they all take, or "".
pub fn drawConfirmFiles(group: usize, paths: []const []const u8, total: usize, title: []const u8, size: []const u8, color: dvui.Color) void {
    if (paths.len == 0) return;
    const theme = ds.tokens.current;
    var block = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{
        .id_extra = group,
        .expand = .horizontal,
        .padding = ds.paddingXY(0, theme.space_3xs),
    });
    defer block.deinit();
    var title_buffer: [128]u8 = undefined;
    const heading = std.fmt.bufPrint(&title_buffer, "{s}{s}{s} ({d})", .{ title, if (size.len > 0) ", " else "", size, total }) catch title;
    theme_dvui.words(@src(), heading, .{
        .color_text = .{ .color = color },
        .font = ds.fontMedium(theme.font_size_md),
    });
    for (paths, 0..) |path, order| {
        dvui.labelNoFmt(@src(), path, .{ .ellipsize = true }, .{
            .id_extra = order,
            .color_text = .{ .color = color },
            .font = ds.fontMono(theme.font_size_sm),
            .expand = .horizontal,
            .padding = ds.paddingXY(theme.space_sm, 0),
            .margin = dvui.Rect.all(0),
        });
    }
    if (total <= paths.len) return;
    var more_buffer: [48]u8 = undefined;
    const more = std.fmt.bufPrint(&more_buffer, "and {d} more", .{total - paths.len}) catch return;
    dvui.labelNoFmt(@src(), more, .{}, .{
        .color_text = .{ .color = color },
        .font = ds.font(theme.font_size_sm),
        .padding = ds.paddingXY(theme.space_sm, 0),
        .margin = dvui.Rect.all(0),
    });
}

/// `compare`'s answer: the files with their sizes, then per scene the
/// entities and the fields that differ, with old → new.
pub fn drawComparisonCard(card: *conversation.ComparisonCard, index: usize) void {
    const theme = ds.tokens.current;
    var box = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .color_border = .{ .color = theme.border_subtle },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(theme.space_sm),
    });
    defer box.deinit();
    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        ds.icon(@src(), ds.Source.namedIcon("compare-card", ds.icons.git_compare)).style(.accent).size(.md).gravityY(0.5).draw();
        dvui.labelNoFmt(@src(), card.headline, .{ .ellipsize = true }, .{
            .color_text = .{ .color = theme.text_primary },
            .font = ds.fontMono(theme.font_size_sm),
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
    }
    dvui.labelNoFmt(@src(), card.summary, .{}, .{
        .color_text = .{ .color = theme.text_muted },
        .font = ds.font(theme.font_size_md),
    });
    for (card.files, 0..) |file, order| {
        var line_buffer: [220]u8 = undefined;
        const mark: []const u8 = switch (file.change) {
            .added => "+",
            .removed => "-",
            .modified => "~",
        };
        // The card's own fill is `statusWash(tint)`, so these lines sit ON
        // a tinted surface and take the lightened ink rather than the raw
        // one (dvui-ds `8fa44bc`: the pairing that is measured is
        // `onStatusSoft(base)` on the tint, never `base` on it).
        const colour: dvui.Color = switch (file.change) {
            .added => theme.accentOnSoft(),
            .removed => theme.onDangerSoft(),
            .modified => theme.text_secondary,
        };
        const line = std.fmt.bufPrint(&line_buffer, "{s} {s}  {s}", .{ mark, file.path, file.sizes }) catch file.path;
        dvui.labelNoFmt(@src(), line, .{ .ellipsize = true }, .{
            .id_extra = order,
            .color_text = .{ .color = colour },
            .font = ds.fontMono(theme.font_size_sm),
            .expand = .horizontal,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
        });
    }
    for (card.scenes, 0..) |scene, order| {
        var scene_box = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{
            .id_extra = order,
            .expand = .horizontal,
            .padding = ds.paddingXY(0, theme.space_2xs),
        });
        defer scene_box.deinit();
        var head_buffer: [200]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buffer, "{s}: {s}", .{ scene.path, scene.headline }) catch scene.path;
        dvui.labelNoFmt(@src(), head, .{ .ellipsize = true }, .{
            .color_text = .{ .color = theme.text_primary },
            .font = ds.fontMedium(theme.font_size_md),
            .expand = .horizontal,
        });
        if (scene.note.len > 0) {
            dvui.labelNoFmt(@src(), scene.note, .{ .ellipsize = true }, .{
                .color_text = .{ .color = theme.text_muted },
                .font = ds.font(theme.font_size_md),
                .expand = .horizontal,
            });
        }
        for (scene.added, 0..) |name, at| drawSceneEntityLine(@src(), "+", name, theme.accentOnSoft(), at);
        for (scene.removed, 0..) |name, at| drawSceneEntityLine(@src(), "-", name, theme.onDangerSoft(), at);
        for (scene.fields, 0..) |field, at| {
            var field_buffer: [280]u8 = undefined;
            const line = std.fmt.bufPrint(&field_buffer, "  ~ {s}: {s}", .{ field.where, field.change }) catch field.where;
            dvui.labelNoFmt(@src(), line, .{ .ellipsize = true }, .{
                .id_extra = at,
                .color_text = .{ .color = theme.text_secondary },
                .font = ds.fontMono(theme.font_size_sm),
                .expand = .horizontal,
                .padding = dvui.Rect.all(0),
                .margin = dvui.Rect.all(0),
            });
        }
    }
}

pub fn drawSceneEntityLine(src: std.builtin.SourceLocation, mark: []const u8, name: []const u8, color: dvui.Color, id_extra: usize) void {
    const theme = ds.tokens.current;
    var buffer: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "  {s} {s}", .{ mark, name }) catch name;
    dvui.labelNoFmt(src, line, .{ .ellipsize = true }, .{
        .id_extra = id_extra,
        .color_text = .{ .color = color },
        .font = ds.fontMono(theme.font_size_sm),
        .expand = .horizontal,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
    });
}
