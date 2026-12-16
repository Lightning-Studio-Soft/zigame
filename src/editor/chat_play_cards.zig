//! **The play-test cards**: `/test`'s run and its failures, a perf warning, `/events`, a
//! recording, and the Keep card for edits made while playing — drawn, and their clicks
//! applied.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const conversation = @import("conversation.zig");
const checkpoint_summary = @import("checkpoint_summary.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const recording_replay_tag = chat_pane.recording_replay_tag;
const AssetsRequest = chat_pane.AssetsRequest;
const SheetRequest = chat_pane.SheetRequest;
const Followup = chat_pane.Followup;
const perf_card_tag = chat_pane.perf_card_tag;
const perf_select_tag = chat_pane.perf_select_tag;
const perf_fix_tag = chat_pane.perf_fix_tag;
const drawWrapped = chat_pane.drawWrapped;

/// `/test`'s answer. The count line is the status light — success when
/// everything passed, destructive when anything did not — and every failing
/// case below it is a row a person can act on: the message, the file and
/// the frame, the tail of the event trace behind a fold, and **Fix it**,
/// which sends the same three things to the agent as a script error does.
/// Clicking the row selects the entity the tail names.
pub fn drawTestRunCard(self: *ChatPane, card: *conversation.TestRun, index: usize) void {
    const theme = ds.tokens.current;
    const green = card.ok();
    // **A completed, healthy outcome is `success`, not the accent** (dvui-ds
    // `8fa44bc` ships the token). The accent marks the one thing you are
    // meant to reach for, so a passing run painted in it read as a selected
    // row; green says "done" and red says "look at this", which is the
    // whole point of the card being coloured at all. Panel-sized, so both
    // are `statusWash`.
    const tint = if (green) theme.success else theme.destructive;

    var box = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.statusWash(tint) },
        .color_border = .{ .color = tint },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(theme.space_sm),
    });
    defer box.deinit();

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        ds.icon(@src(), ds.Source.namedIcon("flask-conical", ds.icons.flask_conical))
            .style(if (green) .accent else .danger)
            .size(.md)
            .gravityY(0.5)
            .draw();
        dvui.labelNoFmt(@src(), card.headline, .{}, .{
            .color_text = .{ .color = tint },
            .font = ds.fontMedium(theme.font_size_md),
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
    }

    for (card.failures, 0..) |*failure, row| self.drawTestFailure(failure, index, row);
    if (card.more > 0) {
        var more_buffer: [48]u8 = undefined;
        const more = std.fmt.bufPrint(&more_buffer, "and {d} more failing case{s}", .{
            card.more,
            if (card.more == 1) "" else "s",
        }) catch "and more failing cases";
        dvui.labelNoFmt(@src(), more, .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_md),
        });
    }
}

/// One failing case inside the card above.
pub fn drawTestFailure(self: *ChatPane, failure: *conversation.TestFailure, card_index: usize, row: usize) void {
    const theme = ds.tokens.current;
    // A 4 px gap, not 2: every line of the block sits on the 4 px grid
    // (`ui_lint.grid`; the Phase 13 gate was the first to lint a failing
    // case).
    var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = card_index * 1000 + row,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .padding = ds.padding(theme.space_xs),
    });
    defer block.deinit();

    // The case name may be a sentence, so it gets its own line and may
    // ellipsize; the file and the FRAME never do — the frame is the fact
    // the whole card exists to carry.
    dvui.labelNoFmt(@src(), failure.name, .{ .ellipsize = true }, .{
        .color_text = .{ .color = theme.text_primary },
        .font = ds.fontMonoMedium(theme.font_size_sm),
        .expand = .horizontal,
    });
    var where_buffer: [96]u8 = undefined;
    const where = std.fmt.bufPrint(&where_buffer, "{s} · frame {d}", .{ failure.file, failure.frame }) catch failure.file;
    dvui.labelNoFmt(@src(), where, .{}, .{
        .color_text = .{ .color = theme.text_muted },
        .font = ds.fontMono(theme.font_size_sm),
    });
    drawWrapped(@src(), failure.message, ds.font(theme.font_size_md), theme.text_secondary);

    if (failure.tail.len > 0) {
        var toggle = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .expand = .horizontal,
            .padding = ds.paddingXY(0, theme.space_3xs),
        });
        if (dvui.clicked(toggle.data(), .{ .hover_cursor = .hand })) failure.expanded = !failure.expanded;
        if (failure.expanded) {
            ds.icon(@src(), ds.Source.namedIcon("chevron-down", ds.icons.chevron_down)).style(.muted).size(.sm).gravityY(0.5).draw();
        } else {
            ds.icon(@src(), ds.Source.namedIcon("chevron-right", ds.icons.chevron_right)).style(.muted).size(.sm).gravityY(0.5).draw();
        }
        dvui.labelNoFmt(@src(), "What happened just before", .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_md),
            .expand = .horizontal,
            .gravity_y = 0.5,
        });
        toggle.deinit();
        if (failure.expanded) {
            var trace = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .background = true,
                .color_fill = .{ .color = theme.surface_1 },
                .corners = dvui.CornerRect.round(theme.radius_sm),
                .padding = ds.padding(theme.space_xs),
            });
            defer trace.deinit();
            drawWrapped(@src(), failure.tail, ds.fontMono(theme.font_size_sm), theme.text_secondary);
        }
    }

    // The buttons in a box of their own: a row of buttons shares no column
    // with the fold's chevron row above it (`ui_lint.column`).
    var footer_wrap = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer footer_wrap.deinit();
    var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
    defer footer.deinit();
    // The newest card's first case is tagged, so a test presses the real
    // buttons (`pane_test_harness.moveToTag`) — one of each per frame.
    const tagged = row == 0 and self.test_card == card_index;
    if (failure.entity_name.len > 0) {
        var select_buffer: [96]u8 = undefined;
        const label = std.fmt.bufPrint(&select_buffer, "Select {s}", .{failure.entity_name}) catch "Select the entity";
        var select = ds.button(@src(), label).variant(.ghost).size(.sm);
        if (tagged) select = select.tag(test_select_tag);
        if (select.draw()) {
            self.queue(.{ .test_select = .{ .card = card_index, .row = row } });
        }
    }
    ds.spacer(@src());
    var fix = ds.button(@src(), if (failure.fix_requested) "Sent to the agent" else "Fix it")
        .variant(.outlined)
        .size(.sm)
        .textColor(theme.onDangerSoft())
        .disabled(failure.fix_requested or !self.agentIsRunning());
    if (tagged) fix = fix.tag(test_fix_tag);
    if (fix.draw()) {
        failure.fix_requested = true;
        self.queue(.{ .test_fix = .{ .card = card_index, .row = row } });
    }
}

/// **A perf warning**: a caution
/// wash inside a warning hairline — it is a warning, not an error — the
/// sentence the monitor wrote, the offender on its own mono line, and
/// **Select** (when an entity was named) and **Fix it**.
pub fn drawPerfWarningCard(self: *ChatPane, card: *conversation.PerfWarning, index: usize) void {
    const theme = ds.tokens.current;
    // Tags are unique in a frame, so only the NEWEST card carries them.
    const newest = card.seq == self.perf_warnings.shown_seq;
    var box = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.warningWash() },
        .color_border = .{ .color = theme.warning },
        .border = dvui.Rect.all(layout.snap(theme.border_width)),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(layout.snap(theme.space_sm)),
        .tag = if (newest) perf_card_tag else null,
    });
    defer box.deinit();

    // The words, in a body of their own: the footer's buttons are not
    // part of its grid (`ui_lint.column` compares every stacked row of a
    // container), which is how the error card is built too.
    const body_src = @src();
    var body = dvui.box(body_src, .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.snappedHeight(body_src, index, 0) },
    });
    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        ds.icon(@src(), ds.Source.namedIcon("gauge", ds.icons.gauge)).style(.muted).size(.md).gravityY(0.5).draw();
        dvui.labelNoFmt(@src(), "Over the frame budget", .{}, .{
            .color_text = .{ .color = theme.onWarningSoft() },
            .font = ds.fontMedium(theme.font_size_md),
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
    }
    drawWrapped(@src(), card.headline, ds.font(theme.font_size_md), theme.text_secondary);
    if (card.offender.len > 0) {
        dvui.labelNoFmt(@src(), card.offender, .{ .ellipsize = true }, .{
            .color_text = .{ .color = theme.text_primary },
            .font = ds.fontMono(theme.font_size_sm),
            .expand = .horizontal,
        });
    }
    body.deinit();

    var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
    });
    defer footer.deinit();
    if (card.entity != null and card.entity_name.len > 0) {
        var select_buffer: [96]u8 = undefined;
        const label = std.fmt.bufPrint(&select_buffer, "Select {s}", .{card.entity_name}) catch "Select it";
        var cell = layout.snappedCell(@src(), index);
        var select = layout.button(@src(), label, .ghost);
        if (newest) select = select.tag(perf_select_tag);
        const pressed = select.draw();
        cell.deinit();
        if (pressed) self.queue(.{ .perf_select = index });
    }
    ds.spacer(@src());
    var cell = layout.snappedCell(@src(), index);
    var fix_button = layout.button(@src(), if (card.fix_requested) "Sent to the agent" else "Fix it", .outlined)
        .disabled(card.fix_requested or !self.agentIsRunning());
    if (newest) fix_button = fix_button.tag(perf_fix_tag);
    const fix = fix_button.draw();
    cell.deinit();
    if (fix) {
        card.fix_requested = true;
        self.queue(.{ .perf_fix = index });
    }
}

/// `/events`'s answer: one mono line per event — frame, kind, entity,
/// detail — which is exactly the shape `zigame events` prints and the shape
/// the agent reads through the `events` tool.
pub fn drawEventsCard(card: *conversation.EventsCard, index: usize) void {
    const theme = ds.tokens.current;
    var box = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_3xs }, .{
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

    var header_buffer: [80]u8 = undefined;
    const header = if (card.filter.len > 0)
        std.fmt.bufPrint(&header_buffer, "last {d} {s} events", .{ card.rows.len, card.filter }) catch "events"
    else
        std.fmt.bufPrint(&header_buffer, "last {d} events", .{card.rows.len}) catch "events";
    dvui.labelNoFmt(@src(), header, .{}, .{
        .color_text = .{ .color = theme.text_muted },
        .font = ds.font(theme.font_size_md),
    });

    for (card.rows, 0..) |row, row_index| {
        var line_buffer: [200]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buffer, "{d:>6}  {s}{s}{s}{s}{s}", .{
            row.frame,
            row.kind,
            if (row.entity.len > 0) "  " else "",
            row.entity,
            if (row.detail.len > 2) "  " else "",
            if (row.detail.len > 2) row.detail else "",
        }) catch row.kind;
        dvui.labelNoFmt(@src(), line, .{ .ellipsize = true }, .{
            .id_extra = row_index,
            .color_text = .{ .color = theme.text_secondary },
            .font = ds.fontMono(theme.font_size_sm),
            .expand = .horizontal,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
        });
    }
}

/// No recording card comes after the one at `index`.
pub fn isNewestRecording(self: *const ChatPane, index: usize) bool {
    for (self.convo.entries.items[index + 1 ..]) |entry| {
        if (entry == .recording) return false;
    }
    return true;
}

/// What the overlay bar's Record button left behind: how much was captured,
/// where it went, and the two things worth doing with it — attach the path
/// to a message, or replay it headless and see whether it reproduces.
pub fn drawRecordingCard(self: *ChatPane, card: *conversation.Recording, index: usize) void {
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
        // The header in a box of its own, so the footer below — a row of
        // buttons with no column to share — is not measured against it
        // (`ui_lint.column` compares every stacked row of one container;
        // the error card is built the same way). Found by the Phase 13
        // gate, the first test to lint a recording card.
        var body = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer body.deinit();
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        ds.icon(@src(), ds.Source.namedIcon("circle-dot", ds.icons.circle_dot)).style(.accent).size(.md).gravityY(0.5).draw();
        var caption_buffer: [160]u8 = undefined;
        const caption = std.fmt.bufPrint(&caption_buffer, "Recorded {d} frames → {s}", .{ card.frames, card.path }) catch card.path;
        dvui.labelNoFmt(@src(), caption, .{ .ellipsize = true }, .{
            .color_text = .{ .color = theme.text_primary },
            .font = ds.fontMono(theme.font_size_sm),
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
    }

    var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
    defer footer.deinit();
    var rows_buffer: [40]u8 = undefined;
    // A card `/replays` listed read the header only: no row count to say.
    const rows = if (card.rows == 0) "" else std.fmt.bufPrint(&rows_buffer, "{d} rows", .{card.rows}) catch "";
    if (rows.len > 0) dvui.labelNoFmt(@src(), rows, .{}, .{
        .color_text = .{ .color = theme.text_muted },
        .font = ds.font(theme.font_size_md),
        .gravity_y = 0.5,
    });
    ds.spacer(@src());
    if (ds.button(@src(), "Attach to chat").variant(.ghost).size(.sm).draw()) {
        self.queue(.{ .recording_attach = index });
    }
    var replay = ds.button(@src(), if (card.replay_started) "Replaying…" else "Replay")
        .variant(.outlined)
        .size(.sm)
        .disabled(card.replay_started);
    // By name, for the test that presses it (`time_controls_tests.zig`):
    // the NEWEST card only, because a tag is unique in a frame.
    if (self.isNewestRecording(index)) replay = replay.tag(recording_replay_tag);
    if (replay.draw()) {
        card.replay_started = true;
        self.queue(.{ .recording_replay = index });
    }
}

/// A console card: header (command, spinner + elapsed / exit state, Stop),
/// then a fixed-height scrolling mono block of its output lines
/// (`console_card.ConsoleProcess.lockLines`, held only for the duration of
/// this draw — no per-frame allocation). Queues `.console_exited` once,
/// the first frame the process is no longer running.
/// The card Stop puts up when the human tuned something while playing
/// (`editor/preview_pane.zig` counts them; `Shell.update` hands the count
/// over). Composed from design-system pieces in the `ds.chat.checkpoint`
/// shape — hairline, caption, buttons — rather than as a bubble, because it
/// is the same kind of row: a boundary with one decision on it. There is no
/// two-button card widget in `dvui-ds` to reuse, and this phase adds no
/// design-system work.
pub fn drawPlayChangesCard(self: *ChatPane, card: *conversation.PlayChanges, index: usize) void {
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .id_extra = index,
        .expand = .horizontal,
        .margin = ds.paddingXY(0, theme.space_xs),
    });
    defer row.deinit();

    // The caption first and ONE flexible hairline last: two expanding
    // hairlines (the checkpoint card's shape) eat the row in a narrow chat
    // pane and the second button falls off the end — seen live at 316
    // logical pixels.
    var caption_buffer: [64]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "{d} change{s} while playing", .{
        card.count,
        if (card.count == 1) "" else "s",
    }) catch "Changes while playing";
    dvui.labelNoFmt(@src(), caption, .{}, .{
        .color_text = .{ .color = theme.text_muted },
        .font = ds.fontMono(theme.font_size_sm),
        .padding = ds.paddingXY(theme.space_2xs, 0),
        .gravity_y = 0.5,
    });
    // Tagged like the history rows, so a test can press the real button
    // (`pane_test_harness.moveToTag`) rather than reach past the UI.
    var keep_wrap = dvui.box(@src(), .{}, .{ .tag = keep_button_tag });
    const keep_pressed = ds.button(@src(), "Keep").variant(.accent_ghost).size(.sm).padding(ds.paddingXY(theme.space_sm, 0)).draw();
    keep_wrap.deinit();
    if (keep_pressed) {
        self.queue(.{ .play_changes = .{ .index = index, .keep = true } });
    }
    if (ds.button(@src(), "Discard").variant(.ghost).size(.sm).padding(ds.paddingXY(theme.space_sm, 0)).draw()) {
        self.queue(.{ .play_changes = .{ .index = index, .keep = false } });
    }
    var hairline = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.border_subtle },
        .min_size_content = .{ .w = 0, .h = theme.border_width },
        .gravity_y = 0.5,
    });
    hairline.deinit();
}

/// The dvui tag on the Keep card's Keep button. One card is ever on screen
/// at a time (the next Stop replaces it), so the tag stays unique.
pub const keep_button_tag = "play_changes_keep";

/// The newest `/test` card's first failing case: Select and Fix it.
pub const test_select_tag = "test-card-select";

pub const test_fix_tag = "test-card-fix";

/// The newest script error card's View script button.
pub const view_script_tag = "error-card-view-script";

/// **Take the `/assets` request**, if the command made one — `Shell.update`
/// calls this and opens the sheet on the preview. Taken once: a request the
/// shell has picked up is gone.
/// The `/input` or `/settings` sheet the chat asked for, taken once.
pub fn takeSheetRequest(self: *ChatPane) ?SheetRequest {
    const request = self.sheet_request orelse return null;
    self.sheet_request = null;
    return request;
}

pub fn takeAssetsRequest(self: *ChatPane) ?AssetsRequest {
    const request = self.assets_request orelse return null;
    self.assets_request = null;
    return request;
}

/// Stop found edits made while playing: offer them back. Called by
/// `Shell.update` with the count the preview pane collected.
pub fn offerKeepChanges(self: *ChatPane, count: u32) void {
    if (count == 0) return;
    self.convo.append(.{ .play_changes = .{ .count = count } }) catch |err| {
        log.err("keep card: {s}", .{@errorName(err)});
        return;
    };
    self.stick_to_bottom = true;
}

/// **Keep** or **Discard**, answered through the ops — `keep_play_changes`
/// and `discard_play_changes` — so the card, the MCP tool and a test settle
/// the same list the same way (the Session owns it).
/// Keep re-applies every recorded edit, in
/// the order it was made, and makes ONE `edit:` checkpoint; Discard forgets
/// the list, and the world is already what Stop restored.
pub fn applyPlayChanges(self: *ChatPane, index: usize, keep: bool) !void {
    const card = switch (self.convo.entries.items[index]) {
        .play_changes => |*value| value,
        else => return,
    };
    if (card.answered) return;
    card.answered = true;
    if (!keep) {
        const count = self.session.ops().discardPlayChanges() catch |err| {
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("Discard failed: {s}", .{@errorName(err)}));
            return;
        };
        self.convo.replaceWithSystem(index, try self.convo.ownFmt("Discarded {d} play-mode change{s}", .{
            count,
            if (count == 1) "" else "s",
        }));
        return;
    }

    const result = self.session.ops().keepPlayChanges(self.allocator) catch |err| {
        self.convo.replaceWithSystem(index, try self.convo.ownFmt("Keep failed: {s}", .{@errorName(err)}));
        return;
    };
    defer Session.freeKeptPlayChanges(self.allocator, result);
    if (result.kept == 0) {
        // The agent kept them first, a new Play started a new list, or the
        // running game destroyed everything that was tuned.
        if (result.skipped == 0) {
            self.convo.replaceWithSystem(index, "No play-mode changes left to keep");
        } else {
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("None of the {d} play-mode change{s} could be kept: what they changed is gone", .{
                result.skipped,
                if (result.skipped == 1) "" else "s",
            }));
        }
        return;
    }
    if (result.checkpoint_error) |err| {
        self.convo.replaceWithSystem(index, try self.convo.ownFmt("{s} (checkpoint failed: {s})", .{ result.summary, @errorName(err) }));
        return;
    }
    self.captureThumbnail(result.commit);
    // Keep is a thing the PERSON did, so it belongs in the ring the agent
    // answers "what did I just do" from — beside the drags, the field
    // edits and the undos.
    if (self.direct_edits) |edits| edits.note(result.summary);
    self.latest_checkpoint = index;
    self.convo.entries.items[index] = .{ .checkpoint = .{
        .label = try self.convo.ownFmt("{s} · {d} file{s}", .{ result.summary, result.files_changed, if (result.files_changed == 1) "" else "s" }),
        .files_changed = result.files_changed,
        .changes = checkpoint_summary.compute(self.session.ops(), self.allocator, self.convo.arena.allocator(), "", result.commit),
    } };
}

/// The harness followups, which work the same with or without an agent
/// behind the pane — which is how they are exercised in `--demo`.
pub fn applyHarness(self: *ChatPane, followup: Followup) !void {
    switch (followup) {
        .test_select => |where| {
            const card = self.convo.testRunAt(where.card) orelse return;
            if (where.row >= card.failures.len) return;
            const name = card.failures[where.row].entity_name;
            if (name.len == 0) return;
            const selection = self.selection orelse return;
            const entity = self.session.findEntityByName(name) orelse {
                try self.convo.appendSystemFmt("no entity called \"{s}\" in the open scene", .{name});
                return;
            };
            selection.set(entity);
            try self.convo.appendSystemFmt("Selected {s} · {d}", .{ name, entity });
        },
        .perf_select => |index| {
            const card = self.convo.perfWarningAt(index) orelse return;
            const entity = card.entity orelse return;
            const selection = self.selection orelse return;
            // The entity may be gone since the warning (a Stop restored
            // the world, a script destroyed it): say so rather than select
            // a stale id.
            if (!self.session.world.isAlive(entity)) {
                try self.convo.appendSystemFmt("{s} · {d} is not in the scene any more", .{ card.entity_name, entity });
                return;
            }
            selection.set(entity);
            try self.convo.appendSystemFmt("Selected {s} · {d}", .{ card.entity_name, entity });
        },
        .recording_attach => |index| {
            const card = switch (self.convo.entries.items[index]) {
                .recording => |*value| value,
                else => return,
            };
            self.insertIntoComposer(card.path);
        },
        .recording_replay => |index| {
            const card = switch (self.convo.entries.items[index]) {
                .recording => |*value| value,
                else => return,
            };
            // The path is copied: appending the answer moves `entries`
            // under this pointer.
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const length = @min(card.path.len, path_buffer.len);
            @memcpy(path_buffer[0..length], card.path[0..length]);
            // The run is synchronous, so "Replaying…" only has to last until
            // it returns — it used to stay for good, and the button was
            // dead after one press. Re-fetched by index: appending the
            // answer moved `entries` under `card`.
            defer switch (self.convo.entries.items[index]) {
                .recording => |*value| value.replay_started = false,
                else => {},
            };
            try self.runReplay(path_buffer[0..length]);
        },
        else => {},
    }
}

/// What "Fix it" sends for one failing case.
pub fn testPrompt(self: *ChatPane, card_index: usize, row: usize) ?[]const u8 {
    const card = self.convo.testRunAt(card_index) orelse return null;
    if (row >= card.failures.len) return null;
    const prompt = card.failures[row].prompt;
    return if (prompt.len > 0) prompt else null;
}
