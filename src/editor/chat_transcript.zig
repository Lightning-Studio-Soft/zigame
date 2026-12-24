//! **The transcript**: the message list, drawing only the entries in view
//! (`transcript_window.zig`), each entry in its row, and the thinking, plan-checklist and
//! error cards.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const agent_card = @import("agent_card.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const conversation = @import("conversation.zig");
const prompt_chips = @import("prompt_chips.zig");
const trust_card = @import("trust_card.zig");
const update_notice = @import("update_notice.zig");
const whats_new = @import("whats_new.zig");
const chat_waiting = @import("chat_waiting.zig");
const approval_card = @import("approval_card.zig");
const checkpoint_summary = @import("checkpoint_summary.zig");
const transcript_window = @import("transcript_window.zig");
const chat_links = @import("chat_links.zig");
const chat_documents = @import("chat_documents.zig");
const Context = @import("context.zig").Context;
const chat_pane = @import("chat_pane.zig");
const chat_subagents = @import("chat_subagents.zig");
const chat_activity = @import("chat_activity.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_runs = @import("chat_runs.zig");
const transcript_scroll = @import("transcript_scroll.zig");
const ChatPane = chat_pane.ChatPane;
const thinking_tag = chat_pane.thinking_tag;
const messages_tag = chat_pane.messages_tag;
const unstick_grace_seconds = chat_pane.unstick_grace_seconds;
const drawWrapped = chat_pane.drawWrapped;
const drawComparisonCard = ChatPane.drawComparisonCard;
const drawEventsCard = ChatPane.drawEventsCard;
const view_script_tag = ChatPane.view_script_tag;
const slash_request_prefix = ChatPane.slash_request_prefix;
const drawMentionChips = ChatPane.drawMentionChips;

pub fn drawMessages(self: *ChatPane, ctx: *Context) void {
    const theme = ds.tokens.current;
    const fresh = chat_activity.syncMotion(self, ctx);
    // dvui's scroll container reports its whole content height as its minimum
    // size; this box caps what the column sees so the composer keeps its room.
    var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .max_size_content = .{ .w = dvui.max_float_safe, .h = 25 },
        .tag = messages_tag,
    });
    defer viewport.deinit();
    // The scroll area in a box of its own, capped the same way, so the row
    // under it (the New messages button) keeps its room.
    var holder = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .max_size_content = .{ .w = dvui.max_float_safe, .h = 25 },
    });
    // The area is the transcript's own to move (`transcript_scroll.zig`): the
    // bar, the wheel and the keys ask, `placeTranscript` writes.
    self.scroll_bar.viewport = .{ .y = self.scroll.bar_wrote, .h = self.scroll.bar.viewport };
    self.scroll_bar.virtual_size = .{ .h = self.scroll.bar.height };
    var scroll = ds.scrollArea(@src()).expand(.both).owned(&self.scroll_info, &self.scroll_bar).draw();
    const info = scroll.sa.si;
    const container = &scroll.sa.scroll.?;
    const area = scroll.sa.data().rectScale().r;

    // A wheel turned up over the transcript is a person reading, even where it
    // turns a list inside a card and not the transcript itself.
    for (dvui.events()) |*event| {
        if (event.evt != .mouse) continue;
        const mouse = event.evt.mouse;
        switch (mouse.action) {
            .wheel_y => |ticks| if (ticks > 0 and area.contains(mouse.p)) {
                self.stick_to_bottom = false;
                self.unstuck_until = ctx.now + unstick_grace_seconds;
            },
            else => {},
        }
    }

    const focused_before = dvui.lastFocusedIdInFrame();
    // What stands over the conversation, in a box of its own: how tall it is
    // on this pass says where the first row starts (`placeTranscript`).
    var above_drawn = false;
    {
        var above = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            // ⚠ `ds.padding`, never a raw `dvui.Rect.all` — an inset is
            // what positions everything after it, and a value that is a
            // fraction of a physical pixel at 175 % is inherited by every
            // child, every sibling and every edge below them (dvui-ds
            // `12198d5` pins that as a test: the same button inside a box
            // padded `Rect.all(5)` reports `snapped`, inside `ds.padding(5)`
            // it does not).
            .padding = ds.paddingEach(theme.space_md, theme.space_md, 0, theme.space_md),
        });
        defer above.deinit();
        defer above_drawn = above.packed_children > 0;
        for (std.enums.values(chat_waiting.Standing)) |card| drawStanding(self, ctx, card);
        // The project's example prompts, while nothing has been written —
        // at the TOP of the list, where the empty state is read first. At
        // the bottom they were the last child of a list that had just
        // grown, which dvui squeezes for a frame while the scroll area
        // catches up: a 23-pixel chip under the hit target
        // (`provider_picker_tests.zig`, 2026-09-26).
        // (Not under the trust card: nothing can be sent until it is answered.
        // Nor while an agent is still to be set up: there is nobody to send them to.)
        if (self.trust_prompt == null and !self.setupNeeded() and prompt_chips.shouldShow(self.hasUserMessage(), self.composerIsEmpty())) {
            const has_prompts = self.promptsCome(ctx.now);
            // (Under the setup card the card alone says who is ready, and has the button.)
            const newcomer = if (self.settings_store) |store| !store.current.tour_done else false;
            if (self.mode == .live and !self.setupCardShown()) if (agent_card.drawReady(&self.agent_card, self.mode.live, newcomer, has_prompts)) |other| self.queue(.{ .switch_provider = other });
            if (has_prompts) switch (prompt_chips.draw(&self.example_prompts)) {
                .none => {},
                .prompt => |index| self.fillComposer(self.example_prompts.get(index)),
                .features => self.sheet_request = .{ .which = .features },
            };
        }
    }
    const padding = ds.paddingEach(if (above_drawn) theme.space_sm else 0, theme.space_md, theme.space_md, theme.space_md);
    placeTranscript(self, info, container, container.nextVirtualSize.h + padding.y, scroll.bar_held, fresh);
    {
        var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal, .padding = padding });
        defer list.deinit();
        self.transcript_list = list.data().id;
        // The newest console and sign-in cards carry the tags (unique in a
        // frame).
        self.newest_console = null;
        for (self.convo.entries.items, 0..) |entry, index| switch (entry) {
            .console => self.newest_console = index,
            else => {},
        };
        self.drawEntries(area);
        // The Blender steps under way, under the latest entry: where the
        // agent is working.
        self.blender_jobs_card.draw(self.session);
        // What the turn is doing, under everything it did.
        chat_activity.drawActivity(self);
    }

    // **A keyboard in the transcript is a person reading it** (Phase 16):
    // Tab onto an earlier card scrolls it into view, and following the
    // stream would yank it away a frame later — the wheel's rule, for the
    // key. The KEYBOARD leaving the transcript (Tab, F6) goes back to the
    // live end. ⚠ A pointer press is not the keyboard leaving: it ends
    // "the last input was a key" (`ds.focusVisible`) wherever it lands,
    // and a click on a card the person had scrolled up to — the setup
    // card's Install — snapped the chat to the bottom and took Confirm
    // install off screen (the clean-account live gate, 2026-09-27).
    //
    // Only a key that MOVES the keyboard is that person. A chat can open where
    // the keyboard already is (the next chat's card where the last one's was
    // answered with Enter): nobody put it there, so the chat opens at its end,
    // its request's buttons in view.
    const keyboard: ?dvui.Id = if (ds.focusVisible()) dvui.lastFocusedIdInFrameSince(focused_before) else null;
    if (keyboard) |id| {
        const moved = if (self.transcript_focus) |before| before != id else false;
        if (moved or !self.stick_to_bottom) {
            self.stick_to_bottom = false;
            self.unstuck_until = ctx.now + unstick_grace_seconds;
        }
    } else if (self.keyboard_in_transcript and ds.focusVisible()) {
        self.stick_to_bottom = true;
    }
    self.keyboard_in_transcript = keyboard != null;
    self.transcript_focus = keyboard orelse .zero;
    answerHomeEnd(self, container);
    scroll.deinit();
    holder.deinit();
    chat_activity.drawNewMessages(self);
    // A chat in motion asks for the next frame; a still one for nothing. Nor
    // is it still while rows out of sight are being measured, or the bar's
    // thumb is on its way.
    if (self.motion.animating(self.isBusy()) or self.transcript_heights.guessing or self.scroll.bar.moving) dvui.refresh(null, @src(), null);
}

/// One of the cards over the conversation, when it is up. What each is for, and
/// whether it wants an answer: `chat_waiting.Standing`.
fn drawStanding(self: *ChatPane, ctx: *Context, card: chat_waiting.Standing) void {
    switch (card) {
        .trust => if (self.trust_prompt) |prompt| {
            const provider = switch (self.mode) {
                .live => |agent| agent.provider,
                .demo => null,
            };
            if (trust_card.draw(prompt, provider)) |choice| self.queue(.{ .trust = choice });
        },
        .versions => update_notice.drawQuestion(self),
        .news => whats_new.draw(self),
        .setup => self.drawFirstRun(ctx),
        .git => {
            const comes = self.git_card.comes(self);
            if (self.git_card.draw(self)) |click| self.queue(.{ .git_setup = click });
            if (comes) {
                self.stick_to_bottom = false;
                self.unstuck_until = ctx.now + unstick_grace_seconds;
            }
        },
        .blender => switch (self.blender_card.draw(ctx.now)) {
            .none => {},
            .install => self.queue(.blender_install),
            .check_again => self.queue(.blender_check_again),
            .close => self.queue(.blender_close),
        },
        // One per job whose steps run in the background.
        .tripo => self.tripo_card.draw(self.session),
    }
}

/// **Put the transcript where it goes on this pass**, before its rows are
/// laid out (`transcript_scroll.zig`): the rows' heights as dvui measured them
/// on the pass before, where each is now, and the offset that keeps what is
/// read in place or follows the end. `top` is where the first row starts,
/// logical px from the content's top, and `held` whether a hand is on the bar.
///
/// The offset is **on the pixel grid**: everything in a scroll area is drawn
/// at `position - offset`, so a fractional one takes every card, row and
/// border in the transcript off the physical pixels at once (0.29 of a pixel,
/// and the whole column is soft at 175 %).
fn placeTranscript(self: *ChatPane, info: *dvui.ScrollInfo, container: *dvui.ScrollContainerWidget, top: f32, held: bool, fresh: bool) void {
    const scale = dvui.windowNaturalScale();
    const gap = ds.tokens.current.space_sm;
    const entries = self.convo.entries.items;
    const rows: TranscriptRows = .{ .pane = self };
    const heights = &self.transcript_heights;
    // Calls to one tool in a row are one card (`chat_runs.zig`).
    self.runs.sync(self.allocator, entries, rows) catch {};
    self.transcript_kept = heights.sync(self.allocator, entries.len, info.viewport.w, scale);
    // What every row measured on the pass before; a row that was not drawn
    // keeps the height it measured when it last was.
    if (self.transcript_column) |column| for (0..heights.slice().len) |index| {
        if (dvui.minSizeGet(column.extendId(entryRowSrc(), index))) |size| heights.note(index, size.h);
    };
    holdReplies(self);
    // A long chat reopened: all but its newest rows are guessed, and measured
    // a few at a time (`Heights.plan`).
    if (entries.len - heights.first_new > drawn_at_once) {
        for (entries[heights.first_new .. entries.len - drawn_at_once], heights.first_new..) |*entry, index| {
            heights.guess(index, guessedHeight(entry, info.viewport.w));
        }
    }
    // A strip that gained a picture (or lost some to an opened run) is as tall
    // as its pictures make it, drawn or not; a card that becomes a strip
    // shrinks to it (`chat_motion.Collapse`).
    for (0..heights.slice().len) |index| {
        const had = self.runs.changed(index) orelse continue;
        const strip = self.runs.stripAt(index) orelse continue;
        if (had == 1 and heights.shownBefore(index)) chat_activity.collapseRow(self, index);
        heights.stale(index);
        if (self.transcript_room > 0) heights.guess(index, chat_pictures.stripHeight(self, strip, self.transcript_room));
    }
    // What is under the rows (the steps under way) is as tall as it was on the pass
    // before; the rows, and the line that says what the turn is doing, are as tall
    // as they are on this one. dvui only knows the whole of the pass before, and an end that is a pass
    // late is a view past the end of rows that just got shorter.
    const rows_end = heights.lay(top, gap, rows);
    var content = info.virtual_size.h;
    if (self.transcript_column) |column| if (dvui.minSizeGet(column)) |rows_before| {
        const under = content - self.transcript_top - rows_before.h;
        const line = chat_activity.lineHeight(self) - self.motion.line_laid;
        const whole = rows_end + @max(0, under + line);
        // Less than a pixel is rounding: dvui's own number, which it clamps to.
        if (@abs(whole - content) * scale >= 1) content = whole;
    };
    self.transcript_top = top;
    // dvui takes an offset past the end it knows back up, a little a pass, which
    // would read as the person scrolling.
    info.virtual_size.h = content;
    // dvui lays a box out by what was in it on the pass before. Told what is in
    // these two on this one, it squeezes no row that just came or grew, and what
    // is under rows that got shorter comes up with them.
    if (self.transcript_kept) {
        if (self.transcript_column) |column| rememberHeight(column, rows_end - top);
        if (self.transcript_list) |list| rememberHeight(list, content - container.nextVirtualSize.h);
    }
    const input: transcript_scroll.Input = .{
        .offset = info.offset(.vertical),
        .max = @max(0, content - info.viewport.h),
        .viewport = info.viewport.h,
        .heights = heights,
        .gap = gap,
        .returning = chat_activity.leaving(self),
        // The trust card is read from its top: the bottom of a long one is its
        // buttons, and the list above them is what the person must see before
        // choosing. And a chat in which nothing was said has no end to follow: it is
        // read from who is ready and what to try first.
        .may_follow = self.trust_prompt == null and self.convo.entries.items.len > 0,
        .reduced = chat_activity.reduced(self),
        .scale = scale,
    };
    const offset = self.scroll.place(input, rows, &self.motion, &self.stick_to_bottom, &self.unstuck_until, self.scroll_bar.viewport.y, held);
    if (heights.rowAt(offset, gap, rows)) |near| heights.plan(near, rows);
    self.scroll.showBar(input, self.stick_to_bottom, if (fresh) self.motion.dt() else 0);
    info.viewport.y = offset;
    // Where dvui draws the rows from: it took the offset when the area was
    // made, before it was placed.
    container.frame_viewport.y = offset;
    self.motion.unmeasured = false;
    self.motion.scroll = .{ .offset = offset, .max = input.max, .viewport = input.viewport };
}

/// The height dvui gives widget `id` when it is made again.
fn rememberHeight(id: dvui.Id, height: f32) void {
    if (dvui.currentWindow().min_sizes.getPtr(id)) |size| size.h = @max(0, height);
}

/// A reply whose words still arrive takes what it measured on two passes running
/// (`chat_motion.Ratchet`), which its row's own measure does not say. Asked
/// before the rows are laid out: a row that takes a line more than the layout
/// has takes everything under it down for a pass.
fn holdReplies(self: *ChatPane) void {
    const column = self.transcript_column orelse return;
    const ratchet = &self.motion.ratchet;
    for (self.convo.entries.items, 0..) |*entry, index| {
        if (entry.* != .assistant) continue;
        const live = entry.assistant.streaming or self.motion.reveal.revealing(index);
        if (!live and ratchet.index != index) continue;
        const row_id = column.extendId(entryRowSrc(), index);
        const measured: ?f32 = if (dvui.minSizeGet(row_id.extendId(replySrc(), index))) |size| size.h else null;
        ratchet.note(index, live, self.transcript_room, measured);
        if (dvui.minSizeGet(row_id) == null) continue;
        if (ratchet.held(index)) |height| self.transcript_heights.note(index, height);
    }
}

/// Whether an entry's card is open, for the kinds a person opens.
fn isOpen(entry: *const conversation.Entry) bool {
    return switch (entry.*) {
        .tool => |tool| tool.expanded,
        .thinking => |thinking| thinking.expanded,
        .err => |failure| failure.expanded,
        .checkpoint => |checkpoint| checkpoint.expanded,
        else => false,
    };
}

/// How many rows that arrive in one pass are drawn on it, the newest ones:
/// more than a tall window shows.
const drawn_at_once = 64;

/// About how tall an entry's row will be, before it was ever drawn: only the
/// scroll bar's length shows it, until the row is measured.
fn guessedHeight(entry: *const conversation.Entry, width: f32) f32 {
    const theme = ds.tokens.current;
    const line = @as(f32, @floatFromInt(theme.font_size_md)) * 1.5;
    return switch (entry.*) {
        .user => |user| line * wrappedLines(user.text, width) + 2 * theme.space_sm,
        .assistant => |*assistant| line * wrappedLines(assistant.shown(), width),
        .system => |system| line * (wrappedLines(system.text, width) + if (system.question.len > 0) wrappedLines(system.question, width) + 1 else 0),
        .screenshot => |*shot| chat_pictures.cardHeight(shot, width),
        else => layout.control_height + theme.space_sm,
    };
}

/// About how many lines `text` takes in a column `width` wide.
fn wrappedLines(text: []const u8, width: f32) f32 {
    // A letter of the body font is about half as wide as it is tall.
    const letters = @max(8, width / (@as(f32, @floatFromInt(ds.tokens.current.font_size_md)) * 0.5));
    var count: f32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |one| count += @max(1, @ceil(@as(f32, @floatFromInt(one.len)) / letters));
    return count;
}

/// Home and End, for a person in the transcript: its top, and its end, which
/// it follows again. After the cards, whose own fields use both keys.
fn answerHomeEnd(self: *ChatPane, container: *dvui.ScrollContainerWidget) void {
    const focus = dvui.lastFocusedIdInFrameSince(container.last_focus);
    for (dvui.events()) |*event| {
        if (event.handled or event.evt != .key) continue;
        const key = event.evt.key;
        if (key.action != .down or (key.code != .home and key.code != .end)) continue;
        if (!dvui.eventMatch(event, .{ .id = container.data().id, .focus_id = focus, .r = container.data().borderRectScale().r })) continue;
        event.handle(@src(), container.data());
        self.scroll.asked = if (key.code == .home) .top else .end;
        dvui.refresh(null, @src(), container.data().id);
    }
}

/// One entry of the transcript, in a row of its own.
///
/// ⚠ **The row box is what makes the transcript's rhythm the transcript's.**
/// Some design-system cards carry a vertical margin of their own (the
/// checkpoint's is `space_xs`), so the gap a person sees between two entries
/// was the list's gap PLUS whichever margins met there — 14 px after a
/// checkpoint, 8 px everywhere else, and no number the editor chose. With a
/// row box the list's gap is the only spacing the editor owns, and a card's
/// margin is the design system's business, inside the row.
/// **A chat card on the pixel grid.**
///
/// A card's height is its content's, and its content's height is its fonts'
/// — so at 175 % the bottom edge lands on a fraction of a physical pixel and
/// every edge under it inherits the blur (`ui_lint.snapped`; the plan and
/// the question card were the last two findings left in the editor's own
/// files). The design system rounds a height it is GIVEN (`planCard.height`)
/// but cannot round one it computes, so the pane hands it one: this cell
/// asks for last frame's height rounded UP to a whole physical pixel, and
/// the card `.expand(.both)`s into it.
///
/// Two frames to settle, which an immediate-mode layout pays anyway, and a
/// fixed point after that: a snapped height rounds up to itself.
///
/// Under dvui's `snap_to_pixels` (the default) dvui rounds the measure
/// itself and nothing is fed back: the measure includes the minimum it was
/// given, so feeding it back could only grow, and a card that shrank kept
/// its tallest height (`layout.snappedHeight`).
pub fn snappedCell(src: std.builtin.SourceLocation, id_extra: usize) *dvui.BoxWidget {
    const id = dvui.Id.extendId(dvui.parentGet().data().id, src, id_extra);
    const wanted: f32 = if (dvui.snapToPixels()) 0 else if (dvui.minSizeGet(id)) |size| layout.snapUp(size.h) else 0;
    return dvui.box(src, .{}, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = wanted },
    });
}

/// **The entries, drawing only the ones in view** (`transcript_window.zig`).
/// `viewport` is
/// the scroll area's rect on screen, physical.
///
/// The entries sit in a column of their own so its content top is where
/// the first row starts; every row's height comes from dvui's measure of
/// it on the pass before (`minSizeGet`), remembered for the passes it is
/// not drawn, and a run of entries out of sight becomes one spacer exactly
/// as tall as they were. The column's height, the scroll bar and every
/// visible row's position are therefore what drawing all of them gives.
pub fn drawEntries(self: *ChatPane, viewport: dvui.Rect.Physical) void {
    const entries = self.convo.entries.items;
    self.transcript_drawn = 0;
    if (entries.len == 0) return;
    // A reply's words are asked about again once anything new arrived (a
    // file the agent just wrote becomes a link).
    self.links_cache.follow(entries.len);
    const theme = ds.tokens.current;
    var column = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
    defer column.deinit();
    self.transcript_column = column.data().id;
    self.transcript_room = column.data().contentRect().w;
    self.reply_pictures.follow(self);
    const content = column.data().contentRectScale();
    const scale = if (content.s > 0) content.s else 1;
    if (self.draw_whole_transcript or !self.transcript_kept) {
        for (entries, 0..) |*entry, index| {
            if (self.runs.hidden(index)) continue;
            self.drawEntry(entry, index);
            self.transcript_drawn += 1;
        }
        return;
    }
    var walker: transcript_window.Walker = .{
        .heights = self.transcript_heights.slice(),
        .top = content.r.y,
        .gap = theme.space_sm,
        .scale = scale,
        .band = .aroundBy(viewport.y, viewport.h, transcript_window.bandMargin(scale)),
    };
    const rows: TranscriptRows = .{ .pane = self };
    while (walker.next(rows)) |step| switch (step) {
        .draw => |index| {
            self.drawEntry(&entries[index], index);
            self.transcript_drawn += 1;
        },
        .spacer => |run| {
            // dvui lays a box out at the larger of the size it is given and the
            // one it had: a spacer known by its place alone kept its old height
            // for a pass whenever it shrank (the reader scrolled up, a card above
            // folded), and everything under it dropped and came back. Another
            // height is another spacer.
            const height_bits: u32 = @bitCast(run.height);
            var spacer = dvui.box(@src(), .{}, .{
                .id_extra = run.first *% 0x10001 +% height_bits,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = run.height },
            });
            spacer.deinit();
        },
    };
}

/// Which entries may go undrawn while out of sight: the ones nothing is
/// waiting on. A card a person answers (an approval, a question, a plan,
/// a confirmation, a console, the Keep card, a test run, a recording, a
/// perf warning), a reply still streaming, and the newest card that
/// carries a tag a test or the tour aims at are always drawn.
pub const TranscriptRows = struct {
    pane: *const ChatPane,

    pub fn canSkip(self: TranscriptRows, index: usize) bool {
        const pane = self.pane;
        // One of the rows measured out of sight on this pass.
        if (pane.transcript_heights.planned(index)) return false;
        return switch (pane.convo.entries.items[index]) {
            .user, .system, .tool, .screenshot, .todo, .events, .comparison => true,
            .assistant => |assistant| !assistant.streaming,
            .thinking => pane.newest_thinking != index,
            .err => pane.latest_script_card != index,
            .checkpoint => pane.latest_checkpoint != index,
            .approval, .question, .plan, .console, .play_changes, .test_run, .recording, .history_confirm, .perf_warning => false,
        };
    }

    /// A call folded into an earlier call's closed card has no row, nor has a
    /// picture in an earlier one's strip.
    pub fn hidden(self: TranscriptRows, index: usize) bool {
        return self.pane.runs.hidden(index);
    }

    /// A tool call may join a run of calls to its tool, except a subagent's
    /// card (`chat_subagents.zig`): its group stands alone.
    pub fn folds(self: TranscriptRows, index: usize) bool {
        const pane = self.pane;
        return switch (pane.convo.entries.items[index]) {
            .tool => |tool| tool.id.len == 0 or pane.subagents.byParent(tool.id) == null,
            else => false,
        };
    }
};

/// Where an entry's row is made: one location, so `drawEntries` can name
/// the id dvui gives the row it is about to draw.
pub fn entryRowSrc() std.builtin.SourceLocation {
    return @src();
}

/// Where a reply's message is made, in its row: one location, so
/// `drawEntry` can name it and read what the reply itself measured
/// (`chat_motion.Ratchet`), which its row may not show.
fn replySrc() std.builtin.SourceLocation {
    return @src();
}

/// An entry's row.
///
/// **Measured, not shown, on a pass dvui does not know it.** dvui lays a row
/// out before it knows its insides' sizes, and a reply on its first pass is a
/// line taller than it settles at (its text block's width is not known yet):
/// whatever a new row asked for then, the transcript's end, the one a follow
/// scrolls to, took back a pass later, once per row, and a stream of rows
/// shook the transcript. So a row dvui does not know (new, or a spacer on the
/// pass before) is exactly as tall as it last measured, 0 when it is new, for
/// that pass: the rows after it sit where the spacer said they would, its
/// insides are measured and clipped away (`drawEntry`), and it takes its own
/// height on the next pass.
///
/// **Not under Reduced motion** (`hidesFirstPass`): nothing glides there for
/// that pass to steady. It would only hold the follow back a pass, so the
/// cards above the new row reach their place a pass later, and a click aimed
/// at one as the row arrives misses (`time_controls_tests.zig`,
/// `gate13_tests.zig`, `checkpoint_summary_tests.zig`). The row reports what
/// it measured on its first pass, and the follow meets the end on the next.
pub fn entryRow(self: *const ChatPane, index: usize) *dvui.BoxWidget {
    const src = entryRowSrc();
    const remembered = self.transcript_heights.slice();
    if (dvui.minSizeGet(dvui.parentGet().data().id.extendId(src, index)) == null) {
        const height: f32 = if (index < remembered.len) remembered[index] else 0;
        return dvui.box(src, .{ .dir = .vertical }, .{
            .id_extra = index,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = if (hidesFirstPass(self)) height else dvui.max_float_safe },
        });
    }
    // A reply whose words still arrive is exactly as tall as it measured on
    // two passes running (`chat_motion.Ratchet`), its insides clipped.
    if (self.motion.ratchet.held(index)) |height| return dvui.box(src, .{ .dir = .vertical }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
    });
    // An answered card shrinks to its line rather than vanishing
    // (`chat_motion.Collapse`), snapped so the rows under it stay on the grid.
    const collapsing = layout.snapUp(self.motion.collapse.minHeight(index, self.motion.now, chat_activity.reduced(self)));
    return dvui.box(src, .{ .dir = .vertical }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = @max(layout.snappedHeight(src, index, 0), collapsing) },
    });
}

/// Whether a row dvui does not know yet is held at its remembered height and
/// clipped for that pass (`entryRow`): only while the chat moves.
fn hidesFirstPass(self: *const ChatPane) bool {
    return !chat_activity.reduced(self);
}

fn drawToolCard(self: *ChatPane, tool: *conversation.Tool, index: usize) void {
    var card = ds.chat.toolCard(@src(), tool.name, tool.summary, tool.status)
        .details(tool.details)
        .expanded(&tool.expanded)
        .idExtra(index);
    // The file the call names opens in the document sheet.
    var opened = false;
    if (tool.path.len > 0) card = card.link(tool.path, &opened);
    card.draw();
    if (opened) self.queue(.{ .open_document = tool.path });
}

/// **A run of calls to one tool, folded** (`chat_runs.zig`): one card,
/// "set_component ×452 · 140 entities", its dot working while the newest
/// call runs. Several tools that play and look are "playtest ×14 · step ×6,
/// screenshot ×6, …". A click opens the run: each call is a row of its own again,
/// under this card, and the transcript's window draws the ones in sight.
/// Opening it stops the follow, so the rows it opens stay where they are.
fn drawRunCard(self: *ChatPane, run: chat_runs.Run) void {
    const entries = self.convo.entries.items;
    const first = &entries[run.first].tool;
    const newest = &entries[run.last].tool;
    const tally = self.runs.tally(self.allocator, entries, run);
    var parts_buffer: [160]u8 = undefined;
    const about = if (tally.mixed) self.runs.parts(entries, run, &parts_buffer) else newest.summary;
    var title_buffer: [128]u8 = undefined;
    var summary_buffer: [160]u8 = undefined;
    var details_buffer: [64]u8 = undefined;
    const details = std.fmt.bufPrint(&details_buffer, "{d} calls, the newest last", .{run.count}) catch "";
    var open = self.runs.isOpen(run.first);
    const was_open = open;
    ds.chat.toolCard(@src(), chat_runs.title(if (tally.mixed) chat_runs.play_name else first.name, run.count, &title_buffer), chat_runs.summary(tally, about, &summary_buffer), tally.status)
        .details(details)
        .expanded(&open)
        .idExtra(run.first)
        .draw();
    if (open == was_open) return;
    self.runs.toggle(self.allocator, run.first) catch return;
    if (open) {
        self.stick_to_bottom = false;
        self.unstuck_until = self.motion.now + unstick_grace_seconds;
    }
}

/// **A lane's group** (`chat_subagents.zig`):
/// the lane's colour as the dot its view's label shows, the
/// card, and **View**, which focuses its view (`chat_subagents.joinViews`).
/// The design system's tool card has no colour and one link, so the row is
/// put together here.
fn drawLaneGroup(self: *ChatPane, tool: *conversation.Tool, index: usize, group: chat_subagents.Groups.LaneCard) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const gap = layout.snapAt(theme.space_xs, scale);
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .horizontal, .padding = .{}, .id_extra = index });
    defer line.deinit();
    // The dot and View sit on the card's header line: its height is the
    // card's own, collapsed, from the frame before (ds's tool card says it
    // nowhere), so an opened card leaves them on its header.
    const header = dvui.dataGet(null, line.data().id, "_zg_header", f32) orelse layout.control_height;
    const dot = layout.snapAt(8, scale);
    {
        var mark = dvui.box(@src(), .{}, .{
            .min_size_content = .{ .w = dot, .h = dot },
            .max_size_content = .{ .w = dot, .h = dot },
            .margin = .{ .y = layout.snapAt((header - dot) / 2, scale) },
            .background = true,
            .color_fill = .{ .color = self.subagents.colours.of(group.lane) },
            .corners = dvui.CornerRect.round(dot / 2),
            .gravity_y = 0,
            .id_extra = index,
        });
        mark.deinit();
    }
    // The link before the card, at the row's end, so the card takes what is left.
    {
        var right = dvui.box(@src(), .{}, .{
            .gravity_x = 1,
            .margin = .{ .y = layout.snapAt(@max(0, header - layout.control_height) / 2, scale) },
            .padding = .{},
            .id_extra = index,
        });
        defer right.deinit();
        var link = layout.button(@src(), "View", .ghost)
            .icon("chat_lane_view", ds.icons.eye)
            .iconFirst()
            .idExtra(index);
        if (group.view_tag) |tag| link = link.tag(tag);
        if (link.draw()) self.subagents.wantView(self.allocator, group.lane);
    }
    {
        var middle = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{}, .id_extra = index });
        defer middle.deinit();
        drawToolCard(self, tool, index);
        if (!tool.expanded and middle.data().rect.h > 0) dvui.dataSet(null, line.data().id, "_zg_header", middle.data().rect.h);
    }
}

/// A reply's Markdown. A project file it names is a link to the document sheet.
fn drawReply(self: *ChatPane, text: []const u8, index: usize) void {
    const links: chat_links.Links = .{ .project = &self.session.project, .cache = &self.links_cache };
    var clicked: []const u8 = "";
    ds.chat.message(replySrc(), .assistant, text)
        .paths(links.filter())
        .images(chat_pictures.resolver(self))
        .clicked(&clicked)
        .idExtra(index)
        .draw();
    if (clicked.len == 0) return;
    // Copied: a streaming reply's buffer may move before the click is applied.
    if (self.convo.own(clicked)) |target| self.queue(.{ .open_document = target }) else |_| {}
}

pub fn drawEntry(self: *ChatPane, entry: *conversation.Entry, index: usize) void {
    // A row that just arrived fades in (`chat_motion.Fades`).
    const fade = if (chat_activity.reduced(self)) 1 else self.motion.fades.alpha(index, self.motion.now);
    const alpha_before: ?f32 = if (fade < 1) dvui.alpha(fade) else null;
    defer if (alpha_before) |alpha| dvui.alphaSet(alpha);
    var row = self.entryRow(index);
    defer row.deinit();
    // A row laid out at a height it did not measure (`entryRow`) shows only
    // that much of itself; one not measured yet makes the transcript's end
    // provisional (`chat_motion.Motion.unmeasured`).
    const first_pass = dvui.minSizeGet(row.data().id) == null;
    self.transcript_heights.drew(index, first_pass, row.data().rectScale().r.y);
    const held = self.motion.ratchet.held(index);
    if (first_pass or held == @as(f32, 0)) self.motion.unmeasured = true;
    const clip_before: ?dvui.Rect.Physical = if ((first_pass and hidesFirstPass(self)) or held != null) dvui.clip(row.data().borderRectScale().r) else null;
    defer if (clip_before) |clip| dvui.clipSet(clip);
    const open_before = isOpen(entry);
    defer if (!open_before and isOpen(entry)) self.scroll.personOpened();
    switch (entry.*) {
        .user => |user| {
            ds.chat.message(@src(), .user, user.text).idExtra(index).draw();
            drawMentionChips(user.text, index);
        },
        // Its words are revealed at a bounded rate (`chat_motion.Reveal`).
        // No streaming caret: the design system draws it as a line under
        // the text that goes in one frame when the words stop, and the
        // transcript jumped back by it; the activity line says "Writing…".
        .assistant => |*assistant| drawReply(self, self.motion.reveal.cut(index, assistant.shown()), index),
        .system => |system| if (system.answer) {
            // What was asked, then the answer: a message and its reply.
            var exchange = dvui.box(@src(), .{ .dir = .vertical, .gap = ds.tokens.current.space_sm }, .{ .expand = .horizontal });
            defer exchange.deinit();
            if (system.question.len > 0) ds.chat.message(@src(), .user, system.question).draw();
            drawReply(self, system.text, index);
        } else {
            const theme = ds.tokens.current;
            drawWrapped(@src(), system.text, ds.font(theme.font_size_sm), theme.text_muted);
        },
        .tool => |*tool| {
            if (self.subagents.laneOfCard(tool.id)) |group| {
                drawLaneGroup(self, tool, index, group);
            } else if (self.runs.runAt(index)) |run| {
                drawRunCard(self, run);
                if (self.runs.isOpen(index)) drawToolCard(self, tool, index);
            } else {
                drawToolCard(self, tool, index);
            }
        },
        .approval => |*approval| {
            // A `/` command's own confirmation has nobody to tell "what
            // you want instead": no note field under it.
            const note = !std.mem.startsWith(u8, approval.request_id, slash_request_prefix);
            const choice = approval_card.draw(@src(), self.convo.arena.allocator(), approval, .{ .id_extra = index, .note = note });
            if (choice != .none and approval.choice == .none) {
                approval.choice = choice;
                // The card shrinks to its answer (`chat_motion.Collapse`).
                chat_activity.collapseRow(self, index);
                self.queue(.{ .approval = .{ .index = index, .choice = choice } });
            }
        },
        .question => |*question| {
            var cell = snappedCell(@src(), index);
            const submitted = ds.chat.questionCard(@src(), question.questions, question.selections[0..question.questions.len])
                .other(question.words[0..question.questions.len])
                .note(if (question.expired) ChatPane.expired_question_note else "")
                .expand(.both)
                .idExtra(index)
                .draw();
            cell.deinit();
            if (submitted and !question.submitted) {
                question.submitted = true;
                chat_activity.collapseRow(self, index);
                self.queue(.{ .question = index });
            }
        },
        .screenshot => |screenshot| {
            // Never wider than the row: a picture at its natural size is
            // narrowed to the column, never drawn past it.
            const room = dvui.parentGet().data().contentRect().w;
            if (self.runs.stripAt(index)) |strip| {
                chat_pictures.drawStrip(self, strip, room);
            } else if (ds.chat.screenshotCard(@src(), chat_pictures.title(&screenshot), screenshot.image).maxWidth(chat_documents.cardWidth(room)).idExtra(index).draw()) {
                self.queue(.{ .screenshot = index });
            }
        },
        .plan => |*plan| {
            var cell = snappedCell(@src(), index);
            const choice = ds.chat.planCard(@src(), plan.title, plan.body).expand(.both).idExtra(index).draw();
            cell.deinit();
            // One verdict per card: the answer goes back to the CLI once.
            if (choice != .none and plan.choice == .none) {
                plan.choice = choice;
                chat_activity.collapseRow(self, index);
                self.queue(.{ .plan = .{ .index = index, .choice = choice } });
            }
        },
        .err => |*err| self.drawErrorCard(err, index),
        .checkpoint => |*checkpoint| {
            // One cell, so what changed sits directly under the row, 4 px
            // below the box that holds the row AND its own 6 px margins —
            // measured from the row itself, the gap was 6 + whatever was
            // added, which is off the 4 px grid at one scale or the other.
            var cell = dvui.box(@src(), .{ .dir = .vertical, .gap = ds.tokens.current.space_2xs }, .{ .id_extra = index, .expand = .horizontal });
            defer cell.deinit();
            var holder = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            const undo = ds.chat.checkpoint(@src(), checkpoint.label).idExtra(index).draw();
            holder.deinit();
            if (undo) self.queue(.{ .undo = index });
            // What changed, in words, and the list it opens (empty: nothing drawn).
            checkpoint_summary.draw(@src(), checkpoint.changes, &checkpoint.expanded, index, self.latest_checkpoint == index);
        },
        .console => |*console| self.drawConsoleCard(console, index),
        .play_changes => |*card| self.drawPlayChangesCard(card, index),
        .test_run => |*card| self.drawTestRunCard(card, index),
        .events => |*card| drawEventsCard(card, index),
        .recording => |*card| self.drawRecordingCard(card, index),
        .history_confirm => |*card| self.drawHistoryConfirmCard(card, index),
        .comparison => |*card| drawComparisonCard(card, index),
        .perf_warning => |*card| self.drawPerfWarningCard(card, index),
        .thinking => |*thinking| self.drawThinkingCard(thinking, index),
        .todo => |*todo| drawTodoCard(todo, index),
    }
}

/// The agent's reasoning, **collapsed to one row** by default — a brain
/// icon, "Thinking", the reasoning's title and a chevron — because it is
/// not the answer and the chat pane is narrow. A click anywhere on the card
/// opens it to the whole text (markdown) and closes it again. Built from
/// the design system's pieces the way `ds.chat.toolCard` is (its surface,
/// its border, its row), not a tool card: a thinking step has no status.
pub fn drawThinkingCard(self: *ChatPane, thinking: *conversation.Thinking, index: usize) void {
    const theme = ds.tokens.current;
    var card = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .color_border = .{ .color = theme.border_subtle },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .tag = if (self.newest_thinking == index) thinking_tag else null,
    });
    defer card.deinit();
    if (dvui.clicked(card.data(), .{ .hover_cursor = .hand })) thinking.expanded = !thinking.expanded;

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .padding = ds.paddingXY(theme.space_sm, theme.space_xs),
        });
        defer header.deinit();
        ds.icon(@src(), ds.Source.namedIcon("brain", ds.icons.brain)).style(.muted).size(.sm).gravityY(0.5).draw();
        dvui.labelNoFmt(@src(), "Thinking", .{}, .{
            .color_text = .{ .color = theme.text_secondary },
            .font = ds.fontMedium(theme.font_size_md),
            .gravity_y = 0.5,
        });
        // The title takes the leftover width and ellipsizes (one line).
        dvui.labelNoFmt(@src(), thinking.title, .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_md),
            .expand = .horizontal,
            .gravity_y = 0.5,
        });
        if (thinking.expanded) {
            ds.icon(@src(), ds.Source.namedIcon("chevron-down", ds.icons.chevron_down)).style(.muted).size(.sm).gravityY(0.5).draw();
        } else {
            ds.icon(@src(), ds.Source.namedIcon("chevron-right", ds.icons.chevron_right)).style(.muted).size(.sm).gravityY(0.5).draw();
        }
    }
    if (!thinking.expanded) return;
    var body = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = ds.paddingEach(0, theme.space_sm, theme.space_sm, theme.space_sm),
    });
    defer body.deinit();
    ds.chat.markdown(@src(), thinking.body).idExtra(index).draw();
}

/// The agent's plan as a **checklist**: "Plan", how many steps are done,
/// then one row per step — a filled check for a done step (and its text
/// muted: finished work recedes), an empty circle for one still to do.
/// Read-only on purpose: the plan is the agent's, and ticking a box here
/// would change nothing it does. The same card follows every update.
pub fn drawTodoCard(todo: *conversation.Todo, index: usize) void {
    const theme = ds.tokens.current;
    var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .color_border = .{ .color = theme.border_subtle },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .padding = ds.paddingXY(theme.space_sm, theme.space_xs),
    });
    defer card.deinit();

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        ds.icon(@src(), ds.Source.namedIcon("list-checks", ds.icons.list_checks)).style(.muted).size(.sm).gravityY(0.5).draw();
        dvui.labelNoFmt(@src(), "Plan", .{}, .{
            .color_text = .{ .color = theme.text_secondary },
            .font = ds.fontMedium(theme.font_size_md),
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
        var count_buffer: [40]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buffer, "{d} of {d} done", .{ todo.doneCount(), todo.items.len }) catch "";
        dvui.labelNoFmt(@src(), count, .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_sm),
            .gravity_y = 0.5,
        });
    }
    for (todo.items, 0..) |item, row| {
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .id_extra = row, .expand = .horizontal });
        defer line.deinit();
        if (item.done) {
            ds.icon(@src(), ds.Source.namedIcon("circle-check", ds.icons.circle_check)).style(.accent).size(.sm).draw();
        } else {
            ds.icon(@src(), ds.Source.namedIcon("circle", ds.icons.circle)).style(.muted).size(.sm).draw();
        }
        var text = dvui.textLayout(@src(), .{ .break_lines = true }, .{
            .id_extra = row,
            .expand = .horizontal,
            .background = false,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = if (item.done) theme.text_muted else theme.text_primary },
        });
        defer text.deinit();
        text.addText(item.text, .{});
    }
}

/// One failure, as a card in the `ds.chat.errorCard` family (destructive
/// tint and border, alert icon, mono location, "Fix it" in destructive
/// outline). The design-system widget draws message + location + Fix it
/// only; a script failure also carries an entity, a phase, a traceback to
/// expand and a Copy button, so the pane composes those from the same
/// tokens until `dvui-ds`'s `error_card` grows them.
/// The leading icon column of an error card: the alert icon and the details
/// chevron share it, so the card reads as two rows of one grid rather than
/// as two rows that happen to start with a picture.
pub const error_lead_width: f32 = 20;

pub fn drawErrorCard(self: *ChatPane, entry: *conversation.Error, index: usize) void {
    const theme = ds.tokens.current;
    const grouped = entry.grouped > 0;

    var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        // `.both`, so the card fills the transcript row it is in: the row
        // rounds its content up to a whole physical pixel (`snappedRow`) and
        // a card that only expands sideways stops a fraction short of it,
        // which is its own bottom edge off the grid.
        .expand = .both,
        .background = true,
        // The wash, not the chip-sized mix: a column with two error cards
        // in it was the loudest thing on screen (dvui-ds `8fa44bc`,
        // `danger_wash_mix`). The border stays the base red, so the card is
        // a calm tint inside a red hairline.
        .color_fill = .{ .color = theme.dangerWash() },
        .color_border = .{ .color = theme.destructive },
        .border = dvui.Rect.all(layout.snap(theme.border_width)),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(layout.snap(theme.space_sm)),
    });
    defer card.deinit();

    // The card's body: the message row and the details toggle share ONE
    // leading column (`error_lead_width`), so the chevron sits under the
    // alert icon and the text under the text. The footer is not part of
    // that grid, which is why it is a sibling of this box rather than of
    // these rows (`ui_lint.column` compares every stacked row of a
    // container, and a row of buttons has no column to share).
    const body_src = @src();
    var body = dvui.box(body_src, .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        // Rounded up to a physical pixel, so the footer under it starts on
        // one: the message inside is as tall as its font says.
        .min_size_content = .{ .w = 0, .h = layout.snappedHeight(body_src, index, 0) },
    });
    {
        const row_src = @src();
        var row = dvui.box(row_src, .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .id_extra = index,
            .expand = .horizontal,
            // The message is as many lines as it is; the row rounds that up
            // to a physical pixel so the details toggle under it starts on
            // one.
            .min_size_content = .{ .w = 0, .h = layout.snappedHeight(row_src, index, 0) },
        });
        defer row.deinit();
        {
            // A box the full height of the row, with the icon at ITS top:
            // the icon belongs beside the first line of the message, not on
            // the centre line of a five-line traceback, and a child that
            // fills its row is not asked to be centred in it.
            var lead = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .vertical,
                .min_size_content = .{ .w = error_lead_width, .h = 0 },
                .max_size_content = .{ .w = error_lead_width, .h = dvui.max_float_safe },
            });
            defer lead.deinit();
            ds.icon(@src(), ds.Source.namedIcon("circle-alert", ds.icons.circle_alert)).style(.danger).size(.md).gravityY(0).draw();
        }

        var text = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer text.deinit();
        if (entry.location) |location| {
            dvui.labelNoFmt(@src(), location, .{}, .{
                .color_text = .{ .color = theme.text_primary },
                .font = ds.fontMonoMedium(theme.font_size_md),
            });
            if (entry.context.len > 0) {
                dvui.labelNoFmt(@src(), entry.context, .{}, .{
                    .color_text = .{ .color = theme.text_muted },
                    .font = ds.font(theme.font_size_sm),
                });
            }
            drawWrapped(@src(), entry.message, ds.font(theme.font_size_md), theme.text_secondary);
        } else {
            dvui.labelNoFmt(@src(), entry.message, .{}, .{
                .color_text = .{ .color = theme.text_primary },
                .font = ds.fontMedium(theme.font_size_md),
            });
        }
    }

    if (entry.details.len > 0) {
        var toggle = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .padding = ds.paddingXY(0, theme.space_2xs),
        });
        if (dvui.clicked(toggle.data(), .{ .hover_cursor = .hand })) entry.expanded = !entry.expanded;
        {
            // The same leading column as the message row above it.
            var lead = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .min_size_content = .{ .w = error_lead_width, .h = 0 },
                .max_size_content = .{ .w = error_lead_width, .h = dvui.max_float_safe },
                .gravity_y = 0.5,
            });
            defer lead.deinit();
            if (entry.expanded) {
                ds.icon(@src(), ds.Source.namedIcon("chevron-down", ds.icons.chevron_down)).style(.muted).size(.sm).gravityY(0.5).draw();
            } else {
                ds.icon(@src(), ds.Source.namedIcon("chevron-right", ds.icons.chevron_right)).style(.muted).size(.sm).gravityY(0.5).draw();
            }
        }
        dvui.labelNoFmt(@src(), if (grouped) "The failures" else entry.details_label, .{}, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_sm),
            .expand = .horizontal,
            .gravity_y = 0.5,
        });
        toggle.deinit();

        if (entry.expanded) {
            var block = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .background = true,
                .color_fill = .{ .color = theme.surface_0 },
                .corners = dvui.CornerRect.round(theme.radius_sm),
                .padding = ds.padding(theme.space_sm),
            });
            defer block.deinit();
            drawWrapped(@src(), entry.details, ds.fontMono(theme.font_size_sm), theme.text_secondary);
        }
    }
    body.deinit();

    var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .id_extra = index,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
    });
    defer footer.deinit();
    if (entry.script != null) {
        // The read-only script view on the failing line,
        // in a snapped cell like Fix it.
        var view_cell = layout.snappedCell(@src(), index);
        var view = layout.button(@src(), "View script", .ghost).expand(.horizontal);
        if (self.latest_script_card == index) view = view.tag(view_script_tag);
        const view_pressed = view.draw();
        view_cell.deinit();
        if (view_pressed) self.queue(.{ .view_script = index });
    }
    ds.spacer(@src());
    if (!grouped) {
        if (self.agentIsRunning()) {
            // In a cell of its own: a label button is as wide as its text,
            // and a fractional width puts every button after it in the row
            // off the pixel grid. The cell rounds the width up and the
            // button fills it.
            var cell = layout.snappedCell(@src(), index);
            const fix = layout.button(@src(), if (entry.fix_requested) "Sent to the agent" else "Fix it", .outlined)
                .textColor(theme.onDangerSoft())
                .disabled(entry.fix_requested)
                .expand(.horizontal)
                .draw();
            cell.deinit();
            if (fix) {
                entry.fix_requested = true;
                self.queue(.{ .fix = index });
            }
        } else {
            // No agent to send it to: the button says so and the pane's own
            // "Restart agent" affordance sits next to it.
            _ = layout.button(@src(), "Fix it", .outlined).disabled(true).draw();
            if (self.mode == .live and self.mode.live.available()) {
                if (layout.button(@src(), "Restart agent", .ghost).draw()) self.queue(.restart);
            }
        }
    }
    if (layout.button(@src(), if (grouped) "Copy all" else "Copy", .ghost).draw()) {
        self.queue(.{ .copy_error = index });
    }
}
