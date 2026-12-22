//! **The chat column's top: one slim row** (docs/EDITOR.md → "The chat").
//! Undo, Redo and the history button on the left; the agent's state beside
//! them, dim, cut to the room there is (its whole text in a tooltip); Return
//! to latest at the right while the tree is rolled back.
//!
//! The checkpoints are a **popover timeline** off the history button: each
//! one with its picture, caption and time, newest first. A click on an older
//! one plans a rollback to it (a card says what it will do; nothing changes
//! yet), a click on the one the tree is in opens `/history`, and the footer
//! opens the history's three tabs.
//!
//! The agent and its model are chosen in the picker (`chat_model_picker`),
//! from the title bar's agent caption or the composer's model pill; "Plan
//! first" is a switch in that picker.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const history_cards = @import("history_cards.zig");
const chat_history_strip = @import("chat_history_strip.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;

/// The timeline's width and its tallest, in logical pixels.
pub const popover_width: f32 = 380;
pub const popover_max_height: f32 = 440;
/// A row's picture in the timeline (16:9).
pub const row_thumb_width: f32 = 64;
pub const row_thumb_height: f32 = 36;

/// **The row.** Drawn in every mode: the agent's state is always worth a
/// glance, and Undo stays where the hand expects it.
pub fn drawTopRow(self: *ChatPane) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    // Built as the preview's tool bar is (`preview_pane.barHeight`): the two
    // make one band across the window, and whatever hangs under this row
    // (the tour's bubble) clears that bar too.
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(layout.snap(theme.space_sm), 0),
        .min_size_content = .{ .w = 0, .h = layout.snapAt(theme.chrome_toolbar_height, scale) },
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .border = ds.paddingEach(0, 0, ds.hairline(scale), 0),
        .color_border = .{ .color = theme.border_subtle },
        .tag = chat_pane.top_row_tag,
    });
    defer row.deinit();

    const has_history = !self.history.isEmpty() or self.history_problem.len > 0;
    if (has_history) {
        // One box, so the tour can point at the three together; the row's
        // full height, so its arrow lands on the row's bottom edge.
        var controls = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{
            .expand = .vertical,
            .tag = chat_pane.checkpoint_strip_tag,
        });
        self.drawUndoRedo();
        drawHistoryButton(self);
        controls.deinit();
        chat_history_strip.drawStripDivider(@src());
    }

    // Before the caption, which takes what is left and is cut to fit.
    if (self.history.rolled_back) {
        var wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
        defer wrap.deinit();
        if (layout.button(@src(), "Return to latest", .accent_ghost).tag(chat_pane.history_return_tag).draw()) {
            self.queue(.{ .history_plan = .{
                .target = .from(self.history.returnTarget() orelse ""),
                .action = .return_to_latest,
            } });
        }
    }

    var caption_buffer: [160]u8 = undefined;
    const caption = statusCaption(self, &caption_buffer);
    {
        var holder = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5 });
        const holder_rect = holder.data().rectScale().r;
        // Capped at the room the row has left (the cap is on the label's
        // content; its padding comes on top), so a long caption is cut
        // with "…" and never pushes the buttons out: its tooltip has it all.
        const padding = dvui.LabelWidget.defaults.paddingGet();
        const room = @max(0, holder.data().contentRect().w - padding.x - padding.w);
        theme_dvui.oneLine(@src(), caption, .{ .align_y = 0.5 }, .{
            .font = ds.font(theme.font_size_sm),
            .color_text = .{ .color = theme.text_ghost },
            .expand = .horizontal,
            .max_size_content = .width(room),
        });
        holder.deinit();
        ds.tooltip(@src(), holder_rect).text(caption).draw();
    }
}

/// The history button: opens the timeline, and is lit while it or `/history`
/// is open.
fn drawHistoryButton(self: *ChatPane) void {
    var wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
    const wrap_rect = wrap.data().rectScale().r;
    const lit = self.history_popover_open or self.sheet != null;
    const clicked = ds.iconButton(@src(), "open_history", ds.icons.history)
        .variant(if (lit) .accent_ghost else .ghost)
        .size(.sm)
        .tag(chat_pane.history_button_tag)
        .draw();
    wrap.deinit();
    self.history_anchor = dvui.windowRectScale().rectFromPhysical(wrap_rect);
    var tip_buffer: [160]u8 = undefined;
    const tip: []const u8 = if (self.history_problem.len > 0)
        self.history_problem
    else if (self.history.current_caption.len > 0)
        std.fmt.bufPrint(&tip_buffer, "Checkpoints — now at \"{s}\"", .{self.history.current_caption}) catch "Checkpoints"
    else
        "Checkpoints";
    // Not over the open timeline: the pointer is still on the button, and the
    // tooltip would stick out from behind the popover.
    if (!self.history_popover_open) ds.tooltip(@src(), wrap_rect).text(tip).draw();
    if (clicked) self.history_popover_open = !self.history_popover_open;
}

/// What the agent is doing, in one dim line.
pub fn statusCaption(self: *ChatPane, buffer: []u8) []const u8 {
    return switch (self.mode) {
        .demo => "scripted demo · no agent",
        .live => |agent| switch (agent.status) {
            .no_cli => "no agent CLI · see the setup card",
            .stopped => "agent stopped",
            .starting => std.fmt.bufPrint(buffer, "starting {s}…", .{agent.capabilities().display_name}) catch "starting the agent…",
            .exited => "agent exited",
            .ready => blk: {
                const caps = agent.capabilities();
                const mcp: []const u8 = if (!caps.reports_mcp_status)
                    "MCP configured"
                else if (self.mcp_connected) "MCP connected" else "MCP not connected";
                // Only a provider that reports money gets a money column;
                // one that reports tokens gets those instead.
                break :blk chat_pane.agentCaption(buffer, .{
                    .mcp = mcp,
                    .cost_usd = self.session_cost_usd,
                    .turns = self.session_turns,
                    .reports_cost = caps.reports_cost,
                    .tokens = self.session_tokens,
                });
            },
        },
    };
}

/// **The timeline**, while it is open: drawn over everything, under the
/// history button.
pub fn drawHistoryPopover(self: *ChatPane) void {
    if (!self.history_popover_open) return;
    const theme = ds.tokens.current;
    var pop = ds.popover(@src())
        .anchor(.cast(self.history_anchor))
        .width(popover_width)
        .maxHeight(popover_max_height)
        .tag(chat_pane.history_popover_tag)
        .open();
    defer pop.deinit();
    if (pop.dismissed()) self.history_popover_open = false;

    var body = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
    defer body.deinit();
    dvui.labelNoFmt(@src(), "Checkpoints", .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_secondary },
    });
    if (self.history_problem.len > 0) {
        chat_pane.drawWrapped(@src(), self.history_problem, ds.font(theme.font_size_sm), theme.text_muted);
    }
    {
        var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .{ .w = dvui.max_float_safe, .h = popover_max_height - 120 } });
        defer scroll.deinit();
        const shown = @min(self.history.rows.len, chat_pane.history_row_tags.len);
        for (self.history.rows[0..shown], 0..) |row, index| {
            if (drawTimelineRow(self, row, index)) {
                self.history_popover_open = false;
                if (row.is_current) {
                    self.queue(.{ .history_open = .checkpoints });
                } else {
                    self.queue(.{ .history_plan = .{ .target = .from(row.id), .action = .rollback } });
                }
            }
        }
    }
    {
        var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        defer footer.deinit();
        if (layout.button(@src(), "All history…", .ghost).tag(chat_pane.history_all_tag).draw()) {
            self.history_popover_open = false;
            self.queue(.{ .history_open = .checkpoints });
        }
        if (layout.button(@src(), "Versions", .ghost).draw()) {
            self.history_popover_open = false;
            self.queue(.{ .history_open = .versions });
        }
        if (layout.button(@src(), "Forks", .ghost).draw()) {
            self.history_popover_open = false;
            self.queue(.{ .history_open = .forks });
        }
        ds.spacer(@src());
        if (self.history.rolled_back) {
            if (layout.button(@src(), "Return to latest", .accent_ghost).draw()) {
                self.history_popover_open = false;
                self.queue(.{ .history_plan = .{
                    .target = .from(self.history.returnTarget() orelse ""),
                    .action = .return_to_latest,
                } });
            }
        }
    }
}

/// One checkpoint: its picture, caption and when; the one the tree is in
/// marked, one rolled back past dimmed. True when it was clicked.
fn drawTimelineRow(self: *ChatPane, row: history_cards.Row, index: usize) bool {
    const theme = ds.tokens.current;
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .id_extra = index,
        .expand = .horizontal,
        .padding = dvui.Rect.all(layout.snap(theme.space_2xs)),
        .margin = dvui.Rect.all(0),
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .background = row.is_current,
        .color_fill = .{ .color = theme.surface_3 },
        .color_fill_hover = .{ .color = theme.surface_3 },
        .tag = chat_pane.history_row_tags[index],
    });
    button.processEvents();
    button.drawBackground();
    const clicked = button.clicked();
    defer button.deinit();

    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_xs) }, .{ .expand = .horizontal });
    defer line.deinit();
    self.drawThumbnail(@src(), row.short, row_thumb_width, row_thumb_height, index);
    var text = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{ .expand = .horizontal, .gravity_y = 0.5 });
    defer text.deinit();
    {
        var title = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
        defer title.deinit();
        if (chat_history_strip.historyIcon(row.kind).resolveToTvg()) |resolved| {
            dvui.icon(@src(), resolved.name, resolved.bytes, .{
                .fill_color = .{ .color = theme.text_muted },
                .stroke_color = .{ .color = theme.text_muted },
            }, .{ .min_size_content = .{ .w = theme.icon_sm, .h = theme.icon_sm }, .gravity_y = 0.5 });
        }
        dvui.labelNoFmt(@src(), if (row.caption.len > 0) row.caption else history_cards.kindLabel(row.kind), .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = if (row.newer_than_current) theme.text_muted else theme.text_primary },
            .expand = .horizontal,
        });
    }
    var meta_buffer: [160]u8 = undefined;
    const meta = std.fmt.bufPrint(&meta_buffer, "{s} · {s}{s}", .{
        history_cards.kindLabel(row.kind),
        row.when,
        if (row.is_current) " · you are here" else if (row.newer_than_current) " · undone" else "",
    }) catch row.when;
    theme_dvui.oneLine(@src(), meta, .{ .align_y = 0.5 }, .{
        .font = ds.font(theme.font_size_sm),
        .color_text = .{ .color = theme.text_ghost },
        .expand = .horizontal,
    });
    return clicked;
}
