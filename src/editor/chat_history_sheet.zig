//! **The history sheet** (`/history`) over the message list: the Checkpoints, Versions and
//! Forks tabs, the kept-aside sets, each row's badges, What changed and inline name fields.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const history_cards = @import("history_cards.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const checkpoint_summary = @import("checkpoint_summary.zig");
const Context = @import("context.zig").Context;
const chat_pane = @import("chat_pane.zig");
const git_card = @import("git_card.zig");
const ChatPane = chat_pane.ChatPane;
const confirm_window_seconds = chat_pane.confirm_window_seconds;
const thumb_row_min = chat_pane.thumb_row_min;
const thumb_row_max = chat_pane.thumb_row_max;
const sheet_max_width = chat_pane.sheet_max_width;
const NamingKind = chat_pane.NamingKind;
const HistorySheet = chat_pane.HistorySheet;
const historyIcon = ChatPane.historyIcon;

/// The whole history over the message list: three tabs (checkpoints,
/// versions, forks), a filter, and per-row actions. A transient sheet
/// (D10 — never chrome), closed by Esc, its own `×` or the strip's button.
pub fn drawHistorySheet(self: *ChatPane, ctx: *Context, column: dvui.Rect.Physical, scene: ds.GlassSceneHandle) void {
    const theme = ds.tokens.current;
    const sheet = if (self.sheet) |*value| value else return;

    // ⚠ **A subwindow, not a panel drawn later.** dvui hands an event to
    // the first widget that MATCHES in draw order, so a box drawn over the
    // message list is painted above it and clicked below it: every chat
    // message is a `dvui.textLayout`, which takes `.press` (and the mouse
    // capture) for text selection, so Save version, Fork and Compare never
    // fired — while their tooltips appeared perfectly, because a
    // `.position` event is claimed by nobody. A subwindow changes the
    // routing itself: `windowFor(mouse_pt)` tags each mouse event with the
    // topmost subwindow under the pointer and `eventMatch` refuses it to
    // every widget outside that one. Same shape as the mention popup.
    self.sheet_subwindow = dvui.subwindowCurrentId();
    const natural = dvui.windowRectScale().rectFromPhysical(column);
    const margin = theme.space_sm;
    const rect: dvui.Rect = .{
        .x = natural.x + margin,
        .y = natural.y + margin,
        .w = @min(@max(natural.w - margin * 2, 0), sheet_max_width),
        .h = @max(natural.h - margin * 2, 0),
    };
    // The sheet FILLS the column inside a margin rather than sizing itself:
    // a scroll area reports its whole content height as its minimum, so a
    // box that sized to its children grew past the column and ran off the
    // bottom edge, with one row visible and the actions out of reach (seen
    // live at 731x411 logical). `.expand = .both` plus the capped viewport
    // below is the same pair `drawMessages` uses. `ds.glass` with a rect IS
    // the `FloatingWidget` this used to build by hand — plus the frosted
    // surface, the hairline and the top edge highlight.
    var panel = ds.glass(@src())
        .rect(rect)
        .scene(scene)
        .gap(theme.space_sm)
        .padding(layout.snap(theme.space_md))
        .radius(theme.radius_lg)
        .draw();
    defer panel.deinit();
    if (panel.floater) |floating| self.focusSheet(floating);

    {
        // One control height, like the other sheets' headers: taller, the
        // close button sat half a physical pixel off the title's centre
        // line at 175 % (`ui_lint` row_centre).
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
        defer header.deinit();
        dvui.labelNoFmt(@src(), "History", .{}, .{
            .font = ds.fontMedium(theme.font_size_lg),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
        });
        var branch_buffer: [96]u8 = undefined;
        const branch = if (self.history_missing) "" else std.fmt.bufPrint(&branch_buffer, "on {s}", .{self.history.branch}) catch "";
        dvui.labelNoFmt(@src(), branch, .{ .ellipsize = true }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme.text_ghost },
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
        if (ds.iconButton(@src(), "close_history", ds.icons.x).variant(.ghost).size(.sm).draw()) {
            self.sheet = null;
            return;
        }
    }

    if (self.history_missing) return self.drawNoHistory(.sheet);

    drawTabs(sheet);

    if (sheet.searched != sheet.tab) {
        sheet.searched = sheet.tab;
        sheet.search.reset();
    }
    const many = switch (sheet.tab) {
        .checkpoints => self.history.rows.len,
        .versions => self.versions.len,
        .forks => self.forks.len,
    };
    sheet.search.draw(@src(), many, .{
        .tag = history_filter_tag,
        .clear_tag = history_clear_tag,
        .always = sheet.tab == .checkpoints,
        .placeholder = switch (sheet.tab) {
            .checkpoints => "Search by caption, id, file or badge",
            .versions => "Search versions",
            .forks => "Search forks",
        },
    });

    // dvui's scroll container reports its whole content height as its
    // minimum size; this box caps what the list can claim so the sheet
    // keeps its own bounds (the same trick, and the same reason, as the
    // message list's viewport).
    var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .max_size_content = .{ .w = dvui.max_float_safe, .h = 25 },
    });
    defer viewport.deinit();
    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(0, theme.space_2xs),
    });
    defer list.deinit();
    switch (sheet.tab) {
        .checkpoints => self.drawCheckpointRows(sheet),
        .versions => self.drawVersionRows(sheet, ctx),
        .forks => self.drawForkRows(sheet),
    }
}

/// Said while git makes the first checkpoint, on the card about Git too.
pub const beginning_words = "Git is taking in every file of the project, which can take minutes for a big one. Go on working: Undo and checkpoints are there once it is done.";

/// **A project without a history** (docs/HISTORY.md → "A project without a
/// history"), in the place of its checkpoints: what one is good for, and the
/// button that begins it. Nothing begins one by itself. While git takes the
/// files in, what is going on in the button's place.
///
/// Without a Git that works there is nothing to begin one with: what is wrong with it,
/// and the way to the card that sets it up (`git_card.zig`).
pub fn drawNoHistory(self: *ChatPane, at: enum { sheet, popover }) void {
    const theme = ds.tokens.current;
    var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
    defer column.deinit();
    const begins = self.session.history_start.busy();
    const needs_git = !begins and git_card.GitCard.isNeeded(self);
    if (needs_git) {
        // It begins small, as every reason that may stand behind a colon (`historyProblemText`).
        const small = self.history_problem;
        const said = std.fmt.allocPrint(dvui.currentWindow().arena(), "{c}{s}", .{ std.ascii.toUpper(small[0]), small[1..] }) catch small;
        theme_dvui.words(@src(), said, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        });
    } else {
        theme_dvui.words(@src(), if (begins) "This project's history is beginning." else "This project has no history yet.", .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        });
        theme_dvui.words(@src(), if (begins)
            beginning_words
        else
            "Start one, and everything that changes from then on can be undone and rolled back. What is in the project now is the first checkpoint.", .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        });
    }
    if (!begins) {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = .{ .x = layout.snap(layout.text_inset) },
        });
        defer row.deinit();
        if (needs_git) {
            const tag = if (at == .sheet) git_card.sheet_tag else git_card.strip_tag;
            if (layout.button(@src(), "Set up Git", .filled).tag(tag).draw()) {
                self.history_popover_open = false;
                self.sheet = null;
                self.queue(.{ .git_setup = .show });
            }
        } else {
            const tag = if (at == .sheet) chat_pane.history_start_tag else chat_pane.history_popover_start_tag;
            if (layout.button(@src(), "Start one", .filled).tag(tag).draw()) self.queue(.history_start);
        }
    }
    if (!needs_git and self.history_start_problem.len > 0) theme_dvui.words(@src(), self.history_start_problem, .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme.onDangerSoft() },
    });
}

/// **The sheet's tabs, whole at any width.** Where the column is narrower
/// than the row, the row scrolls sideways (Material's scrollable tabs)
/// rather than cutting the last caption: at 1.0 with the
/// interface at 150 % the column was 4 px short and "Forks" read "For…"
/// (`ui_lint.wordsCut`). A tab Tab moves to scrolls into view, as any widget
/// dvui focuses does inside its scroll area.
fn drawTabs(sheet: *HistorySheet) void {
    var tab_index: usize = switch (sheet.tab) {
        .checkpoints => 0,
        .versions => 1,
        .forks => 2,
    };
    const labels = [_][]const u8{ "Checkpoints", "Versions", "Forks" };
    {
        var row = dvui.scrollArea(@src(), .{
            .horizontal = .auto,
            .vertical = .none,
            .horizontal_bar = .auto_overlay,
            .vertical_bar = .hide,
        }, .{ .expand = .horizontal, .background = false });
        defer row.deinit();
        _ = ds.tabs(@src(), &tab_index, &labels).draw();
    }
    sheet.tab = switch (tab_index) {
        0 => .checkpoints,
        1 => .versions,
        else => .forks,
    };
}

/// Give the sheet's subwindow the keyboard: dvui sends a key to the
/// FOCUSED subwindow's focused widget, and a `FloatingWidget` does not
/// focus itself, so without this the filter and the version-name field
/// could never be typed in. On the frame it opens, and on any press inside
/// it afterwards — which is exactly what dvui's own floating window does,
/// and it leaves a click OUTSIDE the sheet free to give the column its
/// keyboard back (dvui focuses the base window on an unclaimed click).
pub fn focusSheet(self: *ChatPane, floating: *dvui.FloatingWidget) void {
    _ = self;
    const id = floating.data().id;
    if (dvui.firstFrame(id)) {
        dvui.focusSubwindow(id, null);
        return;
    }
    const rect = floating.data().rectScale().r;
    for (dvui.events()) |*event| {
        if (event.evt != .mouse) continue;
        const mouse = event.evt.mouse;
        if (mouse.action != .press or !rect.contains(mouse.p)) continue;
        dvui.focusSubwindow(id, event.num);
    }
}

/// Esc, taken at the very top of `draw` — before the composer's entry and
/// before the sheet's own filter, since `dvui.eventMatch` skips a handled
/// event and that is the only lever over a widget we cannot wrap.
///
/// **One owner per key, innermost first**: an open "Save version" field
/// closes, then the search's words go, then the sheet closes. The completion
/// popup outranks them all: it is the smaller, more immediate thing Esc is for,
/// and it is drawn later in the frame, so it could not defend itself here.
pub fn consumeSheetKeys(self: *ChatPane) void {
    const sheet = if (self.sheet) |*value| value else return;
    // The table itself is pure and tested (`history_cards.escapeOwner`), so
    // "who closes first" cannot drift between the code and the doc.
    const owner = history_cards.escapeOwner(.{
        .popup_open = self.mention != null,
        .sheet_open = true,
        .field_open = sheet.naming != null,
    });
    switch (owner) {
        .nobody, .popup => return,
        .name_field, .sheet => {},
    }
    for (dvui.events()) |*event| {
        if (event.handled or event.evt != .key) continue;
        const key = event.evt.key;
        if (key.action != .down or key.code != .escape) continue;
        event.handled = true;
        switch (owner) {
            .name_field => {
                sheet.naming = null;
                sheet.name_focused = false;
            },
            .sheet => if (!sheet.search.clear()) {
                self.sheet = null;
            },
            else => {},
        }
        return;
    }
}

/// The checkpoint rows: thumbnail, caption, badges, meta, and the four
/// actions — **Roll back here**, **Save version**, **Fork from here**,
/// **Compare with current**.
pub fn drawCheckpointRows(self: *ChatPane, sheet: *HistorySheet) void {
    const theme = ds.tokens.current;
    const query = sheet.search.text();
    const kept = self.drawAsideRows(query);
    var indices: [history_cards.max_sheet_rows]usize = undefined;
    const count = history_cards.filter(&self.history, query, &indices);
    const taken = sheet.search.settle(count);
    if (count == 0) {
        if (query.len > 0) {
            search_field.nothing(@src(), if (kept == 0 and self.aside.len > 0) "checkpoint or kept file" else "checkpoint", query);
            return drawOlderLine(self);
        }
        theme_dvui.words(@src(), if (self.history_problem.len > 0) self.history_problem else "No checkpoints yet.", .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_muted },
        });
        return;
    }
    for (indices[0..count], 0..) |index, slot| {
        const row = self.history.rows[index];
        // Only asks: the card says what changes, and waits for an answer.
        if (taken == slot and !row.is_current) self.queue(.{ .history_plan = .{ .target = .from(row.id), .action = .rollback } });
        self.drawCheckpointRow(sheet, index, slot);
    }
    drawOlderLine(self);
}

/// The line under the checkpoints when the sheet read only the newest of them.
pub const older_tag = "history.older";

/// **Where the reading stopped**: an older checkpoint is still there, though neither
/// the list nor its search has it.
fn drawOlderLine(self: *ChatPane) void {
    if (!self.history.older) return;
    const theme = ds.tokens.current;
    const words = std.fmt.comptimePrint("Only the newest {d} are listed and searched. Ask the agent for an older one, or run zigame history --limit {d}.", .{ history_cards.list_limit, 10 * history_cards.list_limit });
    theme_dvui.words(@src(), words, .{
        .tag = older_tag,
        .font = ds.font(theme.font_size_sm),
        .color_text = .{ .color = theme.text_muted },
        .padding = ds.paddingXY(theme.space_xs, theme.space_xs),
    });
}

/// The first kept-aside sets that are left, by their place on the sheet.
pub const aside_tags = [_][]const u8{ "history.aside-1", "history.aside-2" };

/// What all of them take, over the first.
pub const aside_total_tag = "history.aside-total";

/// The kept-aside sets, above the checkpoints: a rollback that kept files
/// instead of deleting them leaves them under `.zigame/aside/<id>/`, and a
/// set nobody can see is a set nobody restores. **Restore** and **Delete** go
/// through the same confirmation card everything else does, and each row says
/// what it takes on the disk: none is deleted by itself. The words typed look for
/// them too: one stays after each such rollback, so they can be many. Returns how
/// many are left. The keys go through the checkpoints only: Enter restores nothing.
pub fn drawAsideRows(self: *ChatPane, query: []const u8) usize {
    const theme = ds.tokens.current;
    var shown: usize = 0;
    if (query.len == 0 and self.aside_total.len > 0) theme_dvui.words(@src(), self.aside_total, .{
        .tag = aside_total_tag,
        .font = ds.font(theme.font_size_sm),
        .color_text = .{ .color = theme.text_muted },
        .padding = ds.paddingXY(theme.space_xs, theme.space_3xs),
    });
    for (self.aside, 0..) |set, slot| {
        if (!history_cards.asideMatches(set, query)) continue;
        defer shown += 1;
        // Made like a checkpoint's row: what it is, then what it takes, then its files, each on a
        // line of its own, and the buttons under them. Beside the words they left them so little of
        // a chat of the usual width that a set to delete read "1 file that was i…", without a name.
        var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = slot,
            .tag = if (shown < aside_tags.len) aside_tags[shown] else null,
            .expand = .horizontal,
            .background = true,
            // A tinted ROW, not a panel: chip-sized, so the accent's own
            // derived pair rather than a status wash (dvui-ds `d800c43`).
            .color_fill = .{ .color = theme.accentSoft() },
            .color_border = .{ .color = theme.accent },
            .border = dvui.Rect.all(theme.border_width),
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.padding(theme.space_xs),
        });
        defer block.deinit();
        {
            var top = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer top.deinit();
            ds.icon(@src(), ds.Source.namedIcon("aside-row", ds.icons.archive_restore)).style(.accent).size(.md).gravityY(0.5).draw();
            var text = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{ .expand = .horizontal, .gravity_y = 0.5 });
            defer text.deinit();
            theme_dvui.words(@src(), set.summary, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme.text_primary },
            });
            // The FILL's ink, never the neutral ladder's: the placeholder grey
            // on this tonal blue was 1.08:1, nearly invisible (the clean-account
            // live gate, 49-history-crate.png; `contrast_tests.zig` holds every
            // text on a highlight to 4.5:1 in both palettes now).
            // One line, as in a checkpoint's row: only the id at its end is ever cut.
            var meta_buffer: [120]u8 = undefined;
            const meta = std.fmt.bufPrint(&meta_buffer, "{s} · {s} · {s}", .{ set.size, set.when, set.id }) catch set.id;
            theme_dvui.oneLine(@src(), meta, .{}, .{
                .font = ds.font(theme.font_size_sm),
                .color_text = .{ .color = theme.accentOnSoft() },
                .expand = .horizontal,
            });
            // File paths, one line: the card that asks before a deletion lists them.
            theme_dvui.oneLine(@src(), set.files, .{}, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme.accentOnSoft() },
                .expand = .horizontal,
            });
        }
        var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer actions.deinit();
        if (ds.button(@src(), "Restore").variant(.outlined).size(.sm).draw()) {
            self.queue(.{ .history_restore_aside = .from(set.id) });
        }
        if (ds.button(@src(), "Delete").variant(.outlined).size(.sm).draw()) {
            self.queue(.{ .history_delete_aside = .from(set.id) });
        }
    }
    return shown;
}

pub fn drawCheckpointRow(self: *ChatPane, sheet: *HistorySheet, index: usize, slot: usize) void {
    const theme = ds.tokens.current;
    const row = self.history.rows[index];
    const tint: dvui.Color = if (row.is_current) theme.accent else theme.border_subtle;

    // 4 px between the row's parts, on the lint's grid (at 2 px the actions
    // and an open "What changed" list each sat off it).
    var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = slot,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .color_border = .{ .color = tint },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(theme.space_xs),
    });
    defer block.deinit();
    sheet.search.mark(slot, block.data());

    {
        var top = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer top.deinit();
        // Two fifths of the row, so a narrow column keeps room for the words.
        const picture_width = layout.snap(std.math.clamp(top.data().contentRect().w * 0.4, thumb_row_min, thumb_row_max));
        self.drawThumbnail(@src(), row, picture_width, layout.snap(picture_width * 9 / 16), slot);
        var text = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{ .expand = .horizontal, .gravity_y = 0.5 });
        defer text.deinit();
        {
            var caption_row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
            defer caption_row.deinit();
            ds.icon(@src(), historyIcon(row.kind))
                .style(if (row.is_current) .accent else if (row.newer_than_current) .muted else .secondary)
                .size(.sm)
                .gravityY(0.5)
                .draw();
            // What the checkpoint says it did wraps: cut to a line it read
            // "zigame: new project from te…" in a 241 px column
            // (`ui_lint.wordsCut`, 2026-12-11).
            theme_dvui.words(@src(), row.caption, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = if (row.newer_than_current) theme.text_muted else theme.text_primary },
                .gravity_y = 0.5,
            });
        }
        var meta_buffer: [200]u8 = undefined;
        const meta = std.fmt.bufPrint(&meta_buffer, "{s} · {s} · {s}{s}", .{
            row.when,
            if (row.files_text.len > 0) row.files_text else "no files",
            row.short,
            if (row.newer_than_current) " · rolled back past" else "",
        }) catch row.short;
        // One line in every row, what a person reads first: the row's
        // border, icon and caption colour already say whether it is the one
        // you are on or one rolled back past, so its tail may go under the
        // "…" in a narrow column.
        theme_dvui.oneLine(@src(), meta, .{}, .{
            .font = ds.font(theme.font_size_sm),
            .color_text = .{ .color = theme.text_ghost },
            .expand = .horizontal,
        });
        if (row.files_detail.len > 0) {
            // File paths, one line: the whole list is under the row's What
            // changed.
            theme_dvui.oneLine(@src(), row.files_detail, .{}, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme.text_muted },
                .expand = .horizontal,
            });
        }
        drawRowBadges(row);
    }
    // What this checkpoint changed, when its **What changed** is open.
    if (rowChangesOpen(sheet, row)) checkpoint_summary.drawList(@src(), self.row_changes, slot);

    // The inline name field replaces the actions while it is open, so the
    // row never has two things to press Enter on.
    if (sheet.naming) |naming| {
        if (std.mem.eql(u8, naming.slice(), row.short)) {
            self.drawVersionField(sheet, row);
            return;
        }
    }

    var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
    defer actions.deinit();
    if (!row.is_current) {
        if (ds.button(@src(), "Roll back").variant(.outlined).size(.sm).draw()) {
            self.queue(.{ .history_plan = .{ .target = .from(row.id), .action = .rollback } });
        }
    } else {
        dvui.labelNoFmt(@src(), "the tree is here", .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.accent },
            .gravity_y = 0.5,
        });
    }
    ds.spacer(@src());
    {
        var wrap = dvui.box(@src(), .{}, .{ .tag = rowTag(slot, history_row_changes_tag) });
        const wrap_rect = wrap.data().rectScale().r;
        const open = rowChangesOpen(sheet, row);
        const clicked = ds.iconButton(@src(), "row_changes", ds.icons.file_diff).variant(if (open) .accent_ghost else .ghost).size(.sm).draw();
        wrap.deinit();
        ds.tooltip(@src(), wrap_rect).text("What changed — this checkpoint against the one before it").draw();
        if (clicked) self.toggleRowChanges(sheet, row, index);
    }
    {
        var wrap = dvui.box(@src(), .{}, .{ .tag = rowTag(slot, "history_row_version") });
        const wrap_rect = wrap.data().rectScale().r;
        const clicked = ds.iconButton(@src(), "row_version", ds.icons.tag).variant(.ghost).size(.sm).draw();
        wrap.deinit();
        ds.tooltip(@src(), wrap_rect).text("Save version — name this checkpoint so it can be found again").draw();
        if (clicked) {
            // The field opens holding the checkpoint's own caption, so
            // pressing Enter straight away is a complete action — and it
            // opens FOCUSED with that caption selected, so typing replaces
            // it (`drawVersionField`).
            openNameField(sheet, row, .version);
        }
    }
    {
        var wrap = dvui.box(@src(), .{}, .{ .tag = rowTag(slot, "history_row_fork") });
        const wrap_rect = wrap.data().rectScale().r;
        const clicked = ds.iconButton(@src(), "row_fork", ds.icons.git_branch).variant(.ghost).size(.sm).draw();
        wrap.deinit();
        ds.tooltip(@src(), wrap_rect).text("Fork from here — name a branch off this checkpoint without moving the main line").draw();
        // The same field Save version opens: a fork is named by the person
        // (the Phase 16 gate's "name the fork"), not after the caption
        // behind their back.
        if (clicked) openNameField(sheet, row, .fork);
    }
    {
        var wrap = dvui.box(@src(), .{}, .{ .tag = rowTag(slot, "history_row_compare") });
        const wrap_rect = wrap.data().rectScale().r;
        const clicked = ds.iconButton(@src(), "row_compare", ds.icons.git_compare).variant(.ghost).size(.sm).draw();
        wrap.deinit();
        ds.tooltip(@src(), wrap_rect).text("Compare with current — what differs between this checkpoint and where you are").draw();
        if (clicked) self.queue(.{ .history_compare = .from(row.id) });
    }
}

/// The dvui tag a test aims the pointer at, on the FIRST row only â a tag
/// must be unique in a frame. It costs one hash-map entry per frame and it
/// buys the only kind of test that can prove one of these buttons is
/// REACHABLE by the mouse rather than merely wired up
/// (`history_sheet_tests.zig`; the three of them were dead for two gate
/// runs while every model behind them passed).
pub fn rowTag(slot: usize, comptime name: []const u8) ?[]const u8 {
    return if (slot == 0) name else null;
}

/// The first `/history` row's **What changed** button.
pub const history_row_changes_tag = "history_row_changes";

/// The `/history` Checkpoints tab's filter field.
pub const history_filter_tag = "history-filter";
/// The button that clears the search of any of the three tabs.
pub const history_clear_tag = "history-filter-clear";

pub fn rowChangesOpen(sheet: *const HistorySheet, row: history_cards.Row) bool {
    const open = sheet.changes_open orelse return false;
    return std.mem.eql(u8, open.slice(), row.id);
}

/// **What changed** on a `/history` row: open its list (one `summary_only`
/// compare against the commit before it, read-only) or close it. The
/// oldest checkpoint of a complete list has no parent, so it is compared
/// with the empty tree — everything in it was added.
pub fn toggleRowChanges(self: *ChatPane, sheet: *HistorySheet, row: history_cards.Row, index: usize) void {
    if (rowChangesOpen(sheet, row)) {
        sheet.changes_open = null;
        return;
    }
    const is_first = index + 1 == self.history.rows.len and !self.history.older;
    const base = if (is_first) checkpoint_summary.empty_tree else "";
    self.row_changes = checkpoint_summary.compute(self.session.ops(), self.allocator, self.history_arena.allocator(), base, row.id);
    sheet.changes_open = .from(row.id);
}

/// Open the row's inline name field for `kind`, holding the checkpoint's
/// own caption (`drawVersionField` focuses it with the caption selected).
pub fn openNameField(sheet: *HistorySheet, row: history_cards.Row, kind: NamingKind) void {
    sheet.naming = .from(row.short);
    sheet.naming_kind = kind;
    sheet.name = @splat(0);
    sheet.name_focused = false;
    _ = history_cards.defaultVersionName(&sheet.name, row.caption);
}

/// The version and fork badges a checkpoint carries.
pub fn drawRowBadges(row: history_cards.Row) void {
    if (row.versions.len == 0 and row.forks.len == 0) return;
    const theme = ds.tokens.current;
    var badges = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
    defer badges.deinit();
    for (row.versions, 0..) |name, order| {
        _ = ds.badge(@src(), name).variant(.accent).idExtra(order).draw();
    }
    for (row.forks, 0..) |name, order| {
        _ = ds.badge(@src(), name).variant(.neutral).idExtra(1000 + order).draw();
    }
}

/// **Save version**'s inline field, opened already holding the
/// checkpoint's own caption so Enter is a complete action.
///
/// ⚠ **A field that opens must TAKE the keyboard, and focused is not
/// selected** (the rule the drawer's `F2` rename paid for —
/// `inspect_drawer.textFieldEx`). Without the focus the keystrokes go to
/// whatever else is listening; without the selection the first letter typed
/// lands in FRONT of the caption that is already there. dvui applies focus
/// at the end of a frame, so this asks every frame until the widget says it
/// has it — asking is idempotent.
pub fn drawVersionField(self: *ChatPane, sheet: *HistorySheet, row: history_cards.Row) void {
    const theme = ds.tokens.current;
    var field = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
    defer field.deinit();

    const style = ds.textInput(@src(), &sheet.name).size(.sm).expand(.horizontal);
    // The focus ring is the accent itself; see `inspect_drawer.textFieldEx`.
    const border = if (sheet.name_focused) theme.accent else theme.border_input;
    var entry: dvui.TextEntryWidget = undefined;
    entry.init(@src(), .{
        .text = .{ .buffer = &sheet.name },
        .placeholder = if (sheet.naming_kind == .fork) "fork name" else "version name",
        .placeholder_color = theme.text_ghost,
        .focus_border = false,
    }, style.inputOpts(border));
    if (!sheet.name_focused) {
        dvui.focusWidget(entry.data().id, null, null);
        entry.textLayout.selection.selectAll();
    }
    // Enter commits, and the field's own event loop is where it has to be
    // taken: a focused text entry is handed the key first, and a handler
    // downstream of it would be dead. Esc is NOT read here —
    // `consumeSheetKeys` took it at the top of the frame and closes the
    // field first (see its comment). Two handlers for one key is how a key
    // stops meaning one thing.
    var committed = false;
    for (dvui.events()) |*event| {
        if (!entry.matchEvent(event)) continue;
        if (event.evt == .key) {
            const key = event.evt.key;
            const is_enter = key.code == .enter or key.code == .kp_enter;
            if (is_enter and (key.action == .down or key.action == .repeat)) {
                event.handle(@src(), entry.data());
                if (key.action == .down) committed = true;
                continue;
            }
        }
        entry.processEvent(event);
    }
    entry.draw();
    sheet.name_focused = if (dvui.focusedWidgetId()) |id| id == entry.data().id else false;
    entry.deinit();

    // Both buttons are drawn whatever Enter did: `or` short-circuits, and a
    // control that is not drawn on a frame is a control that jumps.
    // On the field's centre line: the entry is a control tall, the two
    // buttons small (4 px above it at 175 % before the Phase 16 gate).
    const confirmed = ds.iconButton(@src(), "version_confirm", ds.icons.check).variant(.accent_ghost).size(.sm).gravityY(0.5).draw();
    const cancelled = ds.iconButton(@src(), "version_cancel", ds.icons.x).variant(.ghost).size(.sm).gravityY(0.5).draw();
    if (committed or confirmed) {
        self.queue(switch (sheet.naming_kind) {
            .version => .{ .history_save_version = .from(row.id) },
            .fork => .{ .history_fork = .from(row.id) },
        });
        sheet.naming = null;
        sheet.name_focused = false;
        return;
    }
    if (cancelled) {
        sheet.naming = null;
        sheet.name_focused = false;
    }
}

/// The Versions tab: every named version, with **Roll back here**,
/// **Compare with current** and **Delete** (the checkpoint stays).
pub fn drawVersionRows(self: *ChatPane, sheet: *HistorySheet, ctx: *Context) void {
    const theme = ds.tokens.current;
    if (self.versions.len == 0) {
        dvui.labelNoFmt(@src(), "No named versions yet. A checkpoint's tag button names one.", .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_muted },
            .expand = .horizontal,
        });
        return;
    }
    var left = list_find.order(sheet.search.text(), history_cards.VersionRow, self.versions, versionEntry);
    const taken = sheet.search.settle(left.count());
    var position: usize = 0;
    while (left.next()) |slot| : (position += 1) {
        const version = self.versions[slot];
        var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = slot,
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.padding(theme.space_xs),
            .tag = rowTag(position, first_version_tag),
        });
        defer block.deinit();
        sheet.search.mark(position, block.data());
        {
            var top = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
            defer top.deinit();
            ds.icon(@src(), ds.Source.namedIcon("version-row", ds.icons.tag)).style(.accent).size(.sm).gravityY(0.5).draw();
            dvui.labelNoFmt(@src(), version.name, .{ .ellipsize = true }, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme.text_primary },
                .expand = .horizontal,
                .gravity_y = 0.5,
            });
        }
        var meta_buffer: [200]u8 = undefined;
        const meta = std.fmt.bufPrint(&meta_buffer, "{s} · {s} · \"{s}\"", .{
            version.commit_short,
            version.when,
            version.caption,
        }) catch version.commit_short;
        dvui.labelNoFmt(@src(), meta, .{ .ellipsize = true }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme.text_ghost },
            .expand = .horizontal,
        });
        var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer actions.deinit();
        // Only asks: the card says what changes, and waits for an answer.
        if (ds.button(@src(), "Roll back").variant(.outlined).size(.sm).draw() or taken == position) {
            self.queue(.{ .history_plan = .{ .target = .from(version.commit), .action = .rollback } });
        }
        if (ds.button(@src(), "Compare").variant(.ghost).size(.sm).draw()) {
            self.queue(.{ .history_compare = .from(version.commit) });
        }
        ds.spacer(@src());
        const armed = if (sheet.delete_armed) |ref|
            std.mem.eql(u8, ref.slice(), version.slug) and ctx.now < sheet.delete_armed_until
        else
            false;
        if (ds.button(@src(), if (armed) "Confirm delete" else "Delete")
            .variant(if (armed) .danger else .ghost)
            .size(.sm)
            .draw())
        {
            if (armed) {
                self.queue(.{ .history_delete_version = .from(version.slug) });
                sheet.delete_armed = null;
            } else {
                sheet.delete_armed = .from(version.slug);
                sheet.delete_armed_until = ctx.now + confirm_window_seconds;
            }
        }
    }
    if (position == 0) search_field.nothing(@src(), "version", sheet.search.text());
}

/// The first row of the Versions and of the Forks tab.
pub const first_version_tag = "history-version";
pub const first_fork_tag = "history-fork";

/// What the search reads of a version, and of a fork.
fn versionEntry(row: *const history_cards.VersionRow) list_find.Entry {
    return .{ .name = row.name, .about = row.caption, .also = row.commit_short, .place = row.slug };
}

fn forkEntry(row: *const history_cards.ForkRow) list_find.Entry {
    return .{ .name = row.name, .group = row.lane, .about = row.tip_caption, .also = row.tip_short, .place = row.branch };
}

/// The Forks tab: every fork with its ahead/behind, **Switch** (through
/// the confirmation card), **Make this the main line**, **Keep both** and
/// **Compare with current**, each with the one line that says what it does.
pub fn drawForkRows(self: *ChatPane, sheet: *HistorySheet) void {
    const theme = ds.tokens.current;
    if (self.forks.len == 0) {
        dvui.labelNoFmt(@src(), "No forks yet. Fork from a checkpoint to try something without moving the main line.", .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_muted },
            .expand = .horizontal,
        });
        return;
    }
    const query = sheet.search.text();
    // Not one of the forks: it is there while nothing is searched for.
    if (query.len == 0) self.drawMainLineRow();
    var left = list_find.order(query, history_cards.ForkRow, self.forks, forkEntry);
    const taken = sheet.search.settle(left.count());
    var position: usize = 0;
    while (left.next()) |slot| : (position += 1) {
        const entry = self.forks[slot];
        // 4 px between a row's lines, like a checkpoint row's: at 2 px
        // (`space_3xs`) each one sat off the lint's grid at 175 %.
        var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = slot,
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
            .color_border = .{ .color = if (entry.is_current) theme.accent else theme.border_subtle },
            .border = dvui.Rect.all(theme.border_width),
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.padding(theme.space_xs),
            .tag = rowTag(position, first_fork_tag),
        });
        defer block.deinit();
        sheet.search.mark(position, block.data());
        {
            var top = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
            defer top.deinit();
            ds.icon(@src(), ds.Source.namedIcon("fork-row", ds.icons.git_branch))
                .style(if (entry.is_current) .accent else .secondary)
                .size(.sm)
                .gravityY(0.5)
                .draw();
            dvui.labelNoFmt(@src(), entry.name, .{ .ellipsize = true }, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme.text_primary },
                .expand = .horizontal,
                .gravity_y = 0.5,
            });
            _ = ds.badge(@src(), entry.ahead_behind)
                .variant(if (entry.ahead > 0 or entry.behind > 0) .accent else .neutral)
                .idExtra(slot)
                .draw();
        }
        var meta_buffer: [220]u8 = undefined;
        // A lane's kept copy says so: the limit may delete it, never the
        // person's own (`lanes/keep.zig`).
        const meta = std.fmt.bufPrint(&meta_buffer, "{s}{s}{s}{s} · {s} \"{s}\"{s}", .{
            entry.branch,
            if (entry.lane.len > 0) " · lane copy" else "",
            if (entry.uploaded.len > 0) ", uploaded to " else "",
            entry.uploaded,
            entry.tip_short,
            entry.tip_caption,
            if (entry.is_current) " · you are on it" else "",
        }) catch entry.branch;
        dvui.labelNoFmt(@src(), meta, .{ .ellipsize = true }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme.text_ghost },
            .expand = .horizontal,
        });
        theme_dvui.words(@src(), if (entry.is_current)
            "Make main line: this fork becomes the main line; the old one is kept as a fork of its own. Keep both: nothing changes — both lines stay."
        else
            "Switch moves the working tree to this fork through the same confirmation card a rollback uses.", .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_muted },
        });

        var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer actions.deinit();
        if (!entry.is_current) {
            if (ds.button(@src(), "Switch").variant(.outlined).size(.sm).draw() or taken == position) {
                self.queue(.{ .history_plan = .{ .target = .from(entry.slug), .action = .switch_fork } });
            }
        } else {
            if (ds.button(@src(), "Make main line").variant(.outlined).size(.sm).draw()) {
                self.queue(.{ .history_make_main = .from(entry.slug) });
            }
        }
        if (ds.button(@src(), "Keep both").variant(.ghost).size(.sm).draw()) {
            self.queue(.{ .history_keep_both = .from(entry.slug) });
        }
        ds.spacer(@src());
        if (ds.button(@src(), "Compare").variant(.ghost).size(.sm).draw()) {
            self.queue(.{ .history_compare = .from(entry.branch) });
        }
    }
    if (position == 0) search_field.nothing(@src(), "fork", query);
}

/// **The main line, above the forks**: where every fork is measured from,
/// and — once the tree is on a fork — the way back. Switch plans the same
/// `switch_to` the fork rows plan, naming the main line by its branch
/// (`History.switchBranch`), so coming back passes through the same
/// confirmation card. Found by the Phase 16 gate: "switch between the two"
/// had a door one way only.
pub fn drawMainLineRow(self: *ChatPane) void {
    if (self.main_line.len == 0) return;
    const theme = ds.tokens.current;
    const on_it = std.mem.eql(u8, self.history.branch, self.main_line);
    var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .color_border = .{ .color = if (on_it) theme.accent else theme.border_subtle },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(theme.space_xs),
    });
    defer block.deinit();
    {
        var top = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer top.deinit();
        ds.icon(@src(), ds.Source.namedIcon("main-line-row", ds.icons.git_commit_vertical))
            .style(if (on_it) .accent else .secondary)
            .size(.sm)
            .gravityY(0.5)
            .draw();
        dvui.labelNoFmt(@src(), "Main line", .{ .ellipsize = true }, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme.text_primary },
            .expand = .horizontal,
            .gravity_y = 0.5,
        });
    }
    var meta_buffer: [160]u8 = undefined;
    const meta = std.fmt.bufPrint(&meta_buffer, "{s}{s}", .{
        self.main_line,
        if (on_it) " · you are on it" else "",
    }) catch self.main_line;
    dvui.labelNoFmt(@src(), meta, .{ .ellipsize = true }, .{
        .font = ds.fontMono(theme.font_size_sm),
        .color_text = .{ .color = theme.text_ghost },
        .expand = .horizontal,
    });
    theme_dvui.words(@src(), if (on_it)
        "Every fork below is measured against this line."
    else
        "Switch comes back to the main line through the same confirmation card; the fork stays as it is.", .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme.text_muted },
    });
    if (on_it) return;
    var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .expand = .horizontal });
    defer actions.deinit();
    if (ds.button(@src(), "Switch").variant(.outlined).size(.sm).draw()) {
        self.queue(.{ .history_plan = .{ .target = .from(self.main_line), .action = .switch_fork } });
    }
    ds.spacer(@src());
    if (ds.button(@src(), "Compare").variant(.ghost).size(.sm).draw()) {
        self.queue(.{ .history_compare = .from(self.main_line) });
    }
}
