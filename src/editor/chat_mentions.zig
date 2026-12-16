//! **The `@` and `/` completion popup** over the composer (`mentions.zig` is its pure
//! half) and the mention chips under a sent message.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const mentions = @import("mentions.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const MentionPopup = chat_pane.MentionPopup;
const TypedAhead = chat_pane.TypedAhead;

/// Recompute `self.mention` from the composer's CURRENT text (i.e. as of
/// the end of the previous frame — the composer applies this frame's
/// keystrokes only once `ds.chat.composer` draws, later in `drawFooter`;
/// a one-frame lag here is the same trade the composer itself makes for
/// its own focus-border state). No allocation when there is no trigger.
pub fn refreshMentionState(self: *ChatPane) void {
    const raw = std.mem.sliceTo(&self.composer_buffer, 0);
    const trigger = mentions.detectTrigger(raw) orelse {
        self.clearMentionEntities();
        self.mention = null;
        return;
    };
    switch (trigger.kind) {
        .mention => self.refreshMentionEntities() catch |err| {
            log.warn("mention candidates: {s}", .{@errorName(err)});
            self.mention = null;
            return;
        },
        .command => self.clearMentionEntities(),
    }
    var popup = self.popupFor(trigger);
    // **The highlight lasts only as long as the query.** Typing moves it
    // back to the first row — which is the exact name when there is one
    // (`mentions.match_passes`) — so an arrow press made at `/s` cannot
    // leave `/screenshot` highlighted under a finished `/screens`.
    const previous_selected = if (self.mention) |old|
        (if (old.query_key == popup.query_key) old.selected else 0)
    else
        0;
    popup.selected = if (popup.count == 0) 0 else @min(previous_selected, popup.count - 1);
    self.mention = popup;
}

/// The popup `trigger` opens: its candidates, exact name first, and how
/// many matched. The `@` rows come from `mention_entities`, which
/// `refreshMentionState` keeps current while a `@` popup is open.
pub fn popupFor(self: *const ChatPane, trigger: mentions.Trigger) MentionPopup {
    var popup: MentionPopup = .{
        .kind = trigger.kind,
        .start = trigger.start,
        .query = trigger.query,
        .query_key = MentionPopup.keyOf(trigger),
    };
    switch (trigger.kind) {
        .mention => {
            popup.count = mentions.mentionCandidates(self.mention_entities, self.mention_duplicate, trigger.query, &popup.candidates);
            popup.total = mentions.mentionMatchCount(self.mention_entities, trigger.query);
        },
        .command => {
            popup.count = mentions.commandCandidates(trigger.query, &popup.candidates);
            popup.total = mentions.commandMatchCount(trigger.query);
        },
    }
    return popup;
}

/// Fill `mention_entities`/`mention_duplicate` if they are not already
/// current. `listEntities` allocates a name for every entity in the scene,
/// so it runs when the popup opens and when the entity count changed —
/// never once per keystroke.
pub fn refreshMentionEntities(self: *ChatPane) !void {
    const live = self.session.world.entityCount();
    if (self.mention_entities.len > 0 and self.mention_entity_count == live) return;
    self.clearMentionEntities();
    const list = try self.session.ops().listEntities(self.allocator);
    errdefer Session.freeEntitySummaries(self.allocator, list);
    self.mention_duplicate = try mentions.duplicateNames(self.allocator, list);
    self.mention_entities = list;
    self.mention_entity_count = live;
}

pub fn clearMentionEntities(self: *ChatPane) void {
    if (self.mention_duplicate.len > 0) {
        self.allocator.free(self.mention_duplicate);
        self.mention_duplicate = &.{};
    }
    if (self.mention_entities.len == 0) return;
    Session.freeEntitySummaries(self.allocator, self.mention_entities);
    self.mention_entities = &.{};
    self.mention_entity_count = 0;
}

/// Arrow keys move the popup's selection, Enter/Tab pick, Esc closes —
/// all marked `.handled` here, BEFORE `ds.chat.composer` draws its
/// `TextEntryWidget` later this frame, so the same keypress never also
/// moves the caret or submits the message (`dvui.eventMatch` skips an
/// already-handled event; the trick this whole popup depends on since the
/// composer's entry is private and cannot be wrapped or intercepted from
/// the outside).
///
/// Enter and Tab judge the text the composer WILL hold when it reaches
/// them — last frame's plus the letters queued in front of them this frame
/// (`TypedAhead`) — not the text the popup was built from.
pub fn consumeMentionKeys(self: *ChatPane) void {
    var ahead: TypedAhead = .init(std.mem.sliceTo(&self.composer_buffer, 0));
    for (dvui.events()) |*event| {
        if (event.handled) continue;
        switch (event.evt) {
            .text => {
                ahead.typed(event);
                continue;
            },
            .key => {},
            else => continue,
        }
        const key = event.evt.key;
        if (key.action != .down and key.action != .repeat) continue;
        const popup = &(self.mention orelse return);
        switch (key.code) {
            .up => if (popup.count > 0) {
                event.handled = true;
                popup.selected = if (popup.selected == 0) popup.count - 1 else popup.selected - 1;
            },
            .down => if (popup.count > 0) {
                event.handled = true;
                popup.selected = (popup.selected + 1) % popup.count;
            },
            .enter, .kp_enter, .tab => {
                // The popup as the entry's text will have it: rebuilt
                // when letters are queued in front of this key, with the
                // highlight back on the first row, as typing puts it.
                const judged: MentionPopup = if (ahead.pending() and !ahead.lost) judge: {
                    const trigger = mentions.detectTrigger(ahead.now()) orelse {
                        // The letters ended the word (a space): nothing
                        // is being completed, and the key is the entry's.
                        self.mention = null;
                        continue;
                    };
                    break :judge self.popupFor(trigger);
                } else popup.*;
                if (judged.count == 0) {
                    // Nothing matches what was typed: the key is the
                    // entry's, and `/histx` is sent to say it is unknown.
                    if (ahead.pending()) self.mention = null;
                    continue;
                }
                const candidate = judged.candidates[judged.selected];
                // **Enter on an exact match RUNS it.** `/test` typed in
                // full took two Enters: the first "completed" it to
                // `/test ` and the second sent it. Tab still completes —
                // that is what Tab is for.
                const exact = key.code != .tab and mentions.queryIsExact(judged.query, candidate);
                if (exact) {
                    self.mention = null;
                    continue;
                }
                event.handled = true;
                self.mention = null;
                // The pick replaces the trigger word the queued letters
                // belong to: the buffer takes them now, and the entry does
                // not apply them again.
                if (ahead.pending() and !ahead.lost) ahead.commit(&self.composer_buffer);
                self.applyPick(judged.kind, judged.start, candidate);
            },
            .escape => {
                event.handled = true;
                self.mention = null;
            },
            .backspace => if (key.mod.control() or key.mod.alt() or key.mod.command()) {
                ahead.lost = true;
            } else ahead.backspace(event),
            .delete, .left, .right, .home, .end => ahead.lost = true,
            else => if (key.mod.control() or key.mod.command()) {
                // A paste, a cut, an undo: the entry's own business, and
                // not something this can follow.
                ahead.lost = true;
            },
        }
    }
}

/// Replace the trigger token (from `start` to the end of the buffer —
/// where `detectTrigger` guarantees it runs) with the picked candidate,
/// plus a trailing space so typing continues right after it.
pub fn applyPick(self: *ChatPane, kind: mentions.TriggerKind, start: usize, candidate: mentions.Candidate) void {
    if (start >= self.composer_buffer.len) return;
    var name_buffer: [80]u8 = undefined;
    const insert_name = mentions.candidateInsertText(candidate, &name_buffer);
    const trigger_char: u8 = if (kind == .mention) '@' else '/';
    const written = std.fmt.bufPrint(self.composer_buffer[start..], "{c}{s} ", .{ trigger_char, insert_name }) catch blk: {
        // The name does not fit even without the trailing space: write as
        // much of it as the buffer has room for.
        const capacity = self.composer_buffer.len - start;
        self.composer_buffer[start] = trigger_char;
        const fit = @min(insert_name.len, capacity -| 1);
        if (fit > 0) @memcpy(self.composer_buffer[start + 1 ..][0..fit], insert_name[0..fit]);
        break :blk self.composer_buffer[start..][0 .. fit + 1];
    };
    const total = start + written.len;
    if (total < self.composer_buffer.len) @memset(self.composer_buffer[total..], 0);
}

/// The floating popup itself, anchored just above `anchor` (the footer's
/// top edge in physical pixels — the closest this pane can get to "above
/// the caret" without the composer exposing its `TextEntryWidget`) and
/// kept inside `column`, the chat column it floats over.
///
/// **Two columns, measured.** Every name is given the width of the widest
/// name shown, so every description starts on one edge, and a description
/// is cut to the room left with an ellipsis — the engine tools' one-liners
/// are their `api.tools` first sentences, longer than any built-in's, and a
/// label wider than its row is an `elided` finding (`slash_popup_tests.zig`
/// lints the popup at 1.0 and 1.75). Every length that places an edge goes
/// through `layout.snap`, and the gaps are on the 4 px grid.
pub fn drawMentionPopup(self: *ChatPane, anchor: dvui.Rect.Physical, column: dvui.Rect.Physical) void {
    // A value copy: clicking a row below calls `self.pickMention`, which
    // clears `self.mention` mid-draw, so nothing here may alias it.
    const state = self.mention orelse return;
    const theme = ds.tokens.current;
    const anchor_natural = dvui.windowRectScale().rectFromPhysical(anchor);
    const column_natural = dvui.windowRectScale().rectFromPhysical(column);
    // ⚠ **Measured, never guessed.** A `dvui.FloatingWidget` is GIVEN a rect
    // and does not grow to fit, so anything taller than the rect is clipped
    // silently: the old hard-coded 26 px per row cut every row of the `/`
    // popup top and bottom where it met the message list (gate run
    // 2026-09-04). The font is a floor, not the answer — a row is a box of
    // two labels with padding, and dvui's own min size is the only thing
    // that knows how tall that really is. So the height comes from the
    // frame BEFORE (dvui's min-size rule everywhere, one frame late), with
    // the font arithmetic as the first frame's estimate and as a floor.
    const text_height = @max(
        ds.font(theme.font_size_md).textHeight(),
        ds.fontMono(theme.font_size_sm).textHeight(),
    );
    // The "No matches" line pads with `space_xs`; a candidate row with
    // `space_2xs`.
    const row_padding = if (state.count == 0) theme.space_xs else theme.space_2xs;
    const row_height = mentions.popupRowHeight(text_height, row_padding);
    // The footer counts as a row: a `FloatingWidget` is GIVEN its height
    // and clips what does not fit, so the row that says "there is more" is
    // exactly the one that would be invisible if it were not measured.
    const drawn_rows = mentions.popupRows(state.count, state.total);
    const border = layout.snap(theme.border_width);
    const frame_padding = layout.snap(theme.space_2xs);
    const popup_height = layout.snapUp(mentions.popupHeight(drawn_rows, row_height, frame_padding, border));
    // In from the column's edges by the footer's own padding, so the popup
    // lines up with the composer under it, and never wider than the column.
    const margin = layout.snap(theme.space_md);
    const popup_width = layout.snapDown(@min(popup_max_width, column_natural.w - 2 * margin));
    // A gap on the 4 px grid above the footer; never above the column.
    const gap = layout.snap(theme.space_sm);
    const top = @max(anchor_natural.y - popup_height - gap, column_natural.y + margin);
    const rect = dvui.Rect{
        .x = layout.snap(column_natural.x + margin),
        .y = layout.snap(top),
        .w = popup_width,
        .h = popup_height,
    };

    var floating: dvui.FloatingWidget = undefined;
    floating.init(@src(), .{}, .{
        .rect = rect,
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .border = dvui.Rect.all(border),
        .color_border = .{ .color = theme.border_strong },
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(frame_padding),
    });
    defer floating.deinit();

    var list = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer list.deinit();

    if (state.count == 0) {
        dvui.labelNoFmt(@src(), "No matches", .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_md),
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_xs)),
        });
        return;
    }

    const name_font = ds.fontMono(theme.font_size_sm);
    const help_font = ds.font(theme.font_size_md);
    const row_padding_x = layout.snap(theme.space_sm);
    const row_gap = layout.snap(theme.space_sm);
    // The name column: the widest name shown, so every description starts
    // on one edge.
    var name_width: f32 = 0;
    for (state.candidates[0..state.count]) |candidate| {
        var label_buffer: [96]u8 = undefined;
        name_width = @max(name_width, name_font.textSize(popupLabel(state.kind, candidate, &label_buffer)).w);
    }
    name_width = layout.snapUp(name_width);
    // What is left for a description: the row, less the name column, the
    // gap and the padding dvui gives EVERY label on both sides (6 px —
    // measured: text fitted to the sum without it overflowed by exactly
    // two of them), less a pixel for dvui rounding a measure up to a whole
    // physical pixel.
    const label_padding = dvui.LabelWidget.defaults.paddingGet();
    const label_frame = label_padding.x + label_padding.w;
    const help_room = popup_width - 2 * border - 2 * frame_padding - 2 * row_padding_x - (name_width + label_frame) - row_gap - label_frame - 1;

    var picked: ?usize = null;
    for (state.candidates[0..state.count], 0..) |candidate, index| {
        const active = index == state.selected;
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = row_gap }, .{
            .id_extra = index,
            .expand = .horizontal,
            .background = active,
            .color_fill = .{ .color = theme.accentSoftHover() },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = ds.paddingXY(row_padding_x, layout.snap(theme.space_2xs)),
        });
        if (dvui.clicked(row.data(), .{ .hover_cursor = .hand })) picked = index;

        var label_buffer: [96]u8 = undefined;
        dvui.labelNoFmt(@src(), popupLabel(state.kind, candidate, &label_buffer), .{}, .{
            .color_text = .{ .color = theme.text_primary },
            .font = name_font,
            .gravity_y = 0.5,
            .min_size_content = .{ .w = name_width, .h = 0 },
        });
        var help_buffer: [256]u8 = undefined;
        const help = fitText(help_font, candidate.help, help_room, &help_buffer);
        if (help.len > 0) {
            dvui.labelNoFmt(@src(), help, .{}, .{
                .color_text = .{ .color = theme.text_muted },
                .font = help_font,
                .gravity_y = 0.5,
            });
        }
        row.deinit();
    }
    // The rest of the matches, named as a number rather than left out.
    const hidden = mentions.hiddenMatches(state.total, state.count);
    if (hidden > 0) {
        var more_buffer: [48]u8 = undefined;
        const more = std.fmt.bufPrint(&more_buffer, "{d} more — keep typing", .{hidden}) catch "more — keep typing";
        dvui.labelNoFmt(@src(), more, .{}, .{
            .color_text = .{ .color = theme.text_ghost },
            .font = ds.font(theme.font_size_md),
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_2xs)),
        });
    }
    if (picked) |index| {
        self.mention = null;
        self.applyPick(state.kind, state.start, state.candidates[index]);
    }
}

/// Widest the completion popup grows, logical pixels: room for the longest
/// engine tool name and a readable description beside it.
pub const popup_max_width: f32 = 440;

/// A candidate as the popup shows it: its sigil and its insert text.
pub fn popupLabel(kind: mentions.TriggerKind, candidate: mentions.Candidate, buffer: []u8) []const u8 {
    var name_buffer: [80]u8 = undefined;
    const insert_text = mentions.candidateInsertText(candidate, &name_buffer);
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ if (kind == .mention) "@" else "/", insert_text }) catch insert_text;
}

/// **`text` cut to `width` logical pixels in `font`**, ending in an
/// ellipsis when it had to be cut, written into `buffer`; "" when not even
/// the ellipsis fits. A label asks for exactly what it shows, so it never
/// asks for more than its row has.
pub fn fitText(font: dvui.Font, text: []const u8, width: f32, buffer: []u8) []const u8 {
    if (text.len == 0 or width <= 0) return "";
    if (font.textSize(text).w <= width) return text;
    const ellipsis = "…";
    const room = width - font.textSize(ellipsis).w;
    if (room <= 0) return "";
    var end: usize = 0;
    _ = font.textSizeEx(text, .{ .max_width = room, .end_idx = &end });
    end = @min(end, buffer.len - ellipsis.len);
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    while (end > 0 and (text[end - 1] == ' ' or text[end - 1] == ',')) end -= 1;
    if (end == 0) return "";
    @memcpy(buffer[0..end], text[0..end]);
    @memcpy(buffer[end..][0..ellipsis.len], ellipsis);
    return buffer[0 .. end + ellipsis.len];
}

/// Small accent badges under a sent user message, one per `@token` found
/// in `text` (up to `mentions.max_mentions`) — "mentions render as chips
/// in the sent user message". Purely
/// presentational: it shows exactly what was typed, whether or not it
/// resolved to a real entity.
pub fn drawMentionChips(text: []const u8, id_extra: usize) void {
    const theme = ds.tokens.current;
    var pos: usize = 0;
    var shown: usize = 0;
    var row: ?*dvui.BoxWidget = null;
    while (mentions.nextMentionToken(text, pos)) |token| {
        pos = token.end;
        if (shown == mentions.max_mentions) break;
        if (row == null) row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .id_extra = id_extra, .expand = .horizontal });
        dvui.labelNoFmt(@src(), token.raw, .{}, .{
            .id_extra = shown,
            // Text ON a tonal surface takes the tonal pair's ink, not the
            // accent: the accent on `accentSoft` is the pairing the design
            // system's contrast table does NOT list (dvui-ds `d800c43`).
            .color_text = .{ .color = theme.accentOnSoft() },
            .font = ds.fontMono(theme.font_size_sm),
            .background = true,
            .color_fill = .{ .color = theme.accentSoft() },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = ds.paddingXY(theme.space_xs, theme.space_3xs),
        });
        shown += 1;
    }
    if (row) |box_widget| box_widget.deinit();
}
