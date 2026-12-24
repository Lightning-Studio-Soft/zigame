//! **The tour: what zigame can do, shown where it is.**
//!
//! A person who opens the editor for the first time sees two panes and a chat
//! box, and nothing says that the chat is where the game is made, or that zigame
//! also makes models from a photo, music, videos and matches over the network.
//! The tour says it, one bubble at a time, each beside the real control:
//!
//! - **The basics**, on the first launch: the window, in under a minute.
//! - **A chapter** for making, playing, working with the agent and sharing. A
//!   step opens the real sheet or settings page and points at the control there.
//! - **"Show me"** on one feature of the list (`Request.feature`).
//!
//! What is said and where it points is data (`tour_steps.zig`); where a bubble
//! goes is arithmetic (`tour_place.zig`); this file is the walk.
//!
//! **Anchored to the widgets' rectangles, never to coordinates.** The bubble is
//! placed each frame from the rect its target registered THIS frame (dvui tags,
//! read after both panes drew), so a resized window, a dragged split, a 175 %
//! display or a sheet that slides in moves the bubble with its target.
//! `tour_pane_tests.zig` measures every step against the real widgets in two
//! window sizes at 1.0 and 1.75, reading the same data: a new step is held as
//! soon as it is written.
//!
//! **It leaves everything as it was.** It closes the place it opened, and brings
//! back the sheet that was up before it, with what was typed there: that one is
//! put away meanwhile, never closed. A person who opens or closes a sheet
//! themselves in the middle has taken over: the tour goes and touches nothing.
//! Nothing is sent, run, downloaded or written by a step.
//!
//! **What waits for an answer comes first.** While the chat asks something (a card
//! over the conversation, a question or an approval in it, `chat_waiting.zig`) the
//! bubble keeps off the conversation, whatever it points at. While the card about
//! trusting the folder is up there is no agent and no chat box, so the tour has no
//! bubble and takes no key until it is answered. Where no agent is installed the
//! steps about it say that one is needed first (`Step.no_agent`).
//!
//! **By keyboard.** `Enter` or `→` goes on, `←` goes back, `Esc` closes; the
//! bubble's buttons are tab stops, and `Enter` on one presses it. A step takes
//! the keyboard when it comes up, from a sheet's own field too, and keeps it
//! until the person puts it somewhere else: with the caret in the chat box,
//! `Enter` sends their message, not the tour; `Esc` closes the menu they opened;
//! a key they give an action is that action's; and while the game plays, the
//! arrows steer it. A press on the bubble gives it the keys back. They are read at
//! the TOP of the frame (`claimKeys`), before any widget draws, for the reason
//! `window_keys.zig` takes its own there.
//!
//! **At a first launch it waits.** Nothing else asks for attention while somebody sets
//! up an agent and says their first sentence: the tour comes when the agent's first
//! answer is there, or when they said "Later" to the card that sets one up (`wait`,
//! `isTime`). It begins with the thing in their own picture (`tour_steps.firstLaunch`).
//!
//! **Remembered per user.** Finishing or closing it writes `tour_done` into the
//! editor's own `editor.json` (`settings.zig`), so it greets a person once, not a
//! project once. `/tour`, the help menu and the `F1` sheet start it again.
//! `ZIGAME_TOUR=0` keeps it from starting by itself (a scripted live drive),
//! `ZIGAME_TOUR=1` starts it every launch, at once (a demo); the file is untouched either
//! way.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const features = @import("../project/features.zig");
const motion = @import("motion.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const feature_door = @import("feature_door.zig");
const tour_place = @import("tour_place.zig");
const tour_steps = @import("tour_steps.zig");
const preview_pane = @import("preview_pane.zig");
const preview_sheets = @import("preview_sheets.zig");
const chat_composer = @import("chat_composer.zig");
const chat_waiting = @import("chat_waiting.zig");
const chat_pane = @import("chat_pane.zig");
const settings_catalog = @import("settings_catalog.zig");
const ChatPane = chat_pane.ChatPane;
const PreviewPane = preview_pane.PreviewPane;
const Context = @import("context.zig").Context;

pub const Step = tour_steps.Step;
pub const Request = tour_steps.Request;
pub const Rect = tour_place.Rect;
pub const Side = tour_place.Side;
pub const Placement = tour_place.Placement;
pub const place = tour_place.place;

/// A key the tour answers to — dvui's, narrowed so the state machine is
/// testable without a window.
pub const Key = enum { escape, enter, right, left };

/// How a run of the tour ended.
pub const End = enum {
    /// Its last button, or an offer it made.
    finished,
    /// `Esc`, the bubble's close button, or a person who went elsewhere.
    dismissed,
};

/// What a button of the bubble asks for, done between two frames (`follow`):
/// the panes are being drawn when it is pressed.
const Take = union(enum) {
    /// These words into the chat box.
    ask: []const u8,
    /// The page stays, ready to connect.
    connect,
    /// The sheet "What zigame can do".
    features,
};

/// What was up before the tour, and what the tour opened.
const Around = struct {
    /// The panes were looked at once since the tour began.
    entered: bool = false,
    /// The sheet that was up, to be brought back.
    away: preview_sheets.PutAway = .{},
    /// The page Settings was on.
    page: settings_catalog.Page = .appearance,
    /// The place of the step on screen.
    opened: features.Door = .none,
};

/// What a bubble leaves away where there is no room for all of it. Each leaves away
/// what those above it do as well.
const Less = enum {
    nothing,
    /// The sentence it offers. Its button still says where that goes, and the chat box
    /// shows it.
    quote,
    /// The line over its title: which walk this is, and how far.
    caption,
    /// All but the first sentence of its text.
    words,

    fn hasCaption(self: Less) bool {
        return self == .nothing or self == .quote;
    }
};

/// How many draws a step waits for the control of the place it opened, before
/// the bubble comes up without one.
const patience: u8 = 12;

/// Said when somebody asks to be shown something before the folder is trusted.
pub const after_trust = "First answer the card above, about trusting this folder. Then zigame shows it to you.";

// ─── The walk ───────────────────────────────────────────────────────────────

pub const Tour = struct {
    /// What is being shown, or null while the tour is closed.
    showing: ?Request = null,
    /// The step on screen, from 0.
    index: usize = 0,
    /// The first launch's walk is still to come (`wait`).
    due: bool = false,
    /// How the last run ended, until the shell takes it and remembers it.
    ended: ?End = null,
    around: Around = .{},
    take: ?Take = null,
    /// Counts the steps shown: each has a subwindow of its own, so that it is
    /// over the sheet that opened for it, and fades in.
    turn: usize = 0,
    /// Draws this step has waited for its control.
    waited: u8 = 0,
    /// Its control was on screen.
    arrived: bool = false,
    /// What it leaves away, and the room it had when that was decided.
    less: Less = .nothing,
    room: Rect = .{},
    /// The bubble has the keyboard, until the person puts it somewhere else.
    has_keyboard: bool = false,
    /// The chat box is empty, and a game plays (`follow`).
    blank: bool = false,
    playing: bool = false,
    /// Why this project has no undo and no history, or empty when it has them.
    no_history: []const u8 = "",
    /// What the person has to do before there is an agent to talk to.
    agent_need: chat_pane.AgentNeed = .nothing,
    /// The card about trusting the folder is up: the tour comes after it.
    held: bool = false,
    /// Something in the chat waits for an answer: the bubble keeps off it.
    chat_waits: bool = false,
    /// The step's caret (`Step.typing`) is still to be put in the chat box, and
    /// it is there now by the tour's doing.
    caret_owed: bool = true,
    caret_lent: bool = false,
    /// The bubble's subwindow while it is drawn.
    bubble_id: ?dvui.Id = null,
    /// What the step offers to connect is connected (Tripo's key is set).
    connected: bool = false,
    /// Where the bubble was drawn last frame (logical pixels, without the
    /// arrow), and which side of its target it took — what the tests measure.
    last_bubble: ?Rect = null,
    last_side: Side = .centred,
    /// The target the bubble was anchored to last frame (logical), or null
    /// when the target was not on screen and the bubble sat in the middle.
    last_target: ?Rect = null,
    /// The bubble's own box, for its height next frame: a floating subwindow
    /// is GIVEN a rect and does not grow to fit, so the height is what dvui
    /// measured the content at the frame before (the mention popup's rule).
    body_id: ?dvui.Id = null,

    /// Open the first tour on its first step (again, when it already ran).
    pub fn start(self: *Tour) void {
        self.show(.basics);
    }

    /// **Come by itself, when it is time** (`isTime`). Whatever is shown before that,
    /// asked for by hand, takes its place.
    pub fn wait(self: *Tour) void {
        self.due = true;
    }

    /// Open the tour on what was asked for.
    pub fn show(self: *Tour, request: Request) void {
        // Asked for in the middle of another walk: what that one opened is
        // still up, and still the tour's to close.
        const around: Around = if (self.isOpen()) self.around else .{};
        self.* = .{ .showing = request, .around = around, .turn = self.turn +% 1, .has_keyboard = true, .held = self.held };
    }

    pub fn isOpen(self: *const Tour) bool {
        return self.showing != null;
    }

    /// Open, and not waiting for the folder to be trusted.
    pub fn isShown(self: *const Tour) bool {
        return self.isOpen() and !self.held;
    }

    /// The step on screen.
    pub fn step(self: *const Tour) ?Step {
        const request = self.showing orelse return null;
        return request.step(self.index);
    }

    /// 1-based position, for the "2 of 4" caption.
    pub fn position(self: *const Tour) usize {
        return if (self.isOpen()) self.index + 1 else 0;
    }

    /// How many steps there are.
    pub fn count(self: *const Tour) usize {
        return if (self.showing) |request| request.count() else 0;
    }

    /// The next step; the last one's `next` finishes the tour.
    pub fn next(self: *Tour) void {
        const now = self.step() orelse return;
        if (self.index + 1 < self.count()) return self.turnTo(self.index + 1);
        if (now.onward == .features) self.take = .features;
        self.close(.finished);
    }

    /// The step before; the first step stays where it is.
    pub fn back(self: *Tour) void {
        if (!self.isOpen() or self.index == 0) return;
        self.turnTo(self.index - 1);
    }

    fn turnTo(self: *Tour, index: usize) void {
        self.index = index;
        self.turn +%= 1;
        self.waited = 0;
        self.arrived = false;
        self.less = .nothing;
        self.has_keyboard = true;
        self.caret_owed = true;
        self.last_bubble = null;
        self.last_target = null;
        self.body_id = null;
    }

    /// Close it from wherever it is.
    pub fn dismiss(self: *Tour) void {
        if (!self.isOpen()) return;
        self.close(.dismissed);
    }

    fn close(self: *Tour, how: End) void {
        self.showing = null;
        self.index = 0;
        self.ended = how;
        self.has_keyboard = false;
        self.bubble_id = null;
        self.last_bubble = null;
        self.last_target = null;
        feature_door.want(&.{});
    }

    /// Answer one key. True when the tour used it (and so the key is taken).
    pub fn press(self: *Tour, key: Key) bool {
        if (!self.isOpen()) return false;
        switch (key) {
            .escape => self.dismiss(),
            .enter, .right => self.next(),
            .left => self.back(),
        }
        return true;
    }

    /// How the tour ended since the last call, once.
    pub fn takeEnded(self: *Tour) ?End {
        const how = self.ended orelse return null;
        self.ended = null;
        return how;
    }

    // ─── Between two frames ─────────────────────────────────────────────

    /// **What the shell does for the tour between two frames**: starts what the
    /// panes asked for, opens the place of the step on screen, and once the tour
    /// is over does what its last button asked and puts everything back.
    pub fn follow(self: *Tour, chat: *ChatPane, preview: *PreviewPane) void {
        self.held = chat.trust_prompt != null;
        if (chat.takeTourRequest()) |request| self.showAsked(request, chat);
        if (preview.takeTourRequest()) |request| self.showAsked(request, chat);
        if (self.due and !self.isOpen() and isTime(chat, preview)) self.show(.first_launch);
        self.blank = chat.composerIsEmpty();
        self.playing = preview.scene.session.play_state == .playing;
        self.no_history = chat.history_problem;
        const now = self.step() orelse return self.leave(chat, preview);
        if (self.held) return;
        self.agent_need = chat.agentNeed();
        self.chat_waits = chat_waiting.waits(chat);
        if (!self.around.entered) {
            self.around = .{ .entered = true, .page = preview.settings_sheet.page, .away = preview.putAway() };
        } else if (self.wentElsewhere(preview)) {
            // Theirs now: nothing is closed and nothing is brought back.
            self.around = .{};
            return self.dismiss();
        }
        const door = now.place();
        if (!feature_door.same(door, self.around.opened)) {
            // Another page of the sheet that is up turns the page. Anything else
            // goes before the new place comes.
            const sheet = feature_door.sheetOf(door);
            if (sheet == null or sheet != feature_door.sheetOf(self.around.opened)) self.closePlace(preview);
            feature_door.open(door, preview, sheet == self.around.away.sheet);
            self.around.opened = door;
        }
        self.connected = feature_door.isConnected(door, preview);
    }

    /// Whether the first launch's walk may begin: the agent has answered once, or the
    /// person put its card aside, and nothing is being done, asked, played or typed.
    fn isTime(chat: *const ChatPane, preview: *const PreviewPane) bool {
        const settled = chat.has_answered or (chat.agent_card.folded and chat.setupNeeded());
        return settled and chat.trust_prompt == null and !chat.isBusy() and !chat_waiting.waits(chat) and
            chat.composerIsEmpty() and !preview.sheetOpen() and preview.scene.session.play_state != .playing;
    }

    /// What somebody asked for by hand, and why it is not there yet.
    fn showAsked(self: *Tour, request: Request, chat: *ChatPane) void {
        self.show(request);
        if (self.held) chat_composer.sayOnce(chat, after_trust);
    }

    /// Whether the person closed the place the tour opened, turned its page or
    /// opened another sheet.
    fn wentElsewhere(self: *const Tour, preview: *const PreviewPane) bool {
        if (feature_door.sheetOf(self.around.opened) == null) return preview.sheetOpen();
        return !feature_door.isOpen(self.around.opened, preview);
    }

    fn closePlace(self: *Tour, preview: *PreviewPane) void {
        if (feature_door.isOpen(self.around.opened, preview)) {
            // The person's own sheet keeps what they typed there.
            const theirs = feature_door.sheetOf(self.around.opened) == self.around.away.sheet;
            if (theirs) _ = preview.putAway() else preview.closeSheets();
        }
        self.around.opened = .none;
    }

    fn leave(self: *Tour, chat: *ChatPane, preview: *PreviewPane) void {
        const take = self.take;
        self.take = null;
        const around = self.around;
        if (!around.entered) return;
        defer self.around = .{};
        if (take != null and take.? == .connect) return feature_door.connect(around.opened, preview);
        self.closePlace(preview);
        preview.settings_sheet.page = around.page;
        if (take) |pressed| switch (pressed) {
            .ask => |words| {
                chat.offerWords(words);
                // They found it on the list, and are done with that.
                if (around.away.sheet == .features) return;
            },
            .features => return preview.openSheet(.features),
            .connect => unreachable,
        };
        preview.bringBack(around.away);
    }

    // ─── The frame ──────────────────────────────────────────────────────

    /// **The tour's keys, at the top of the frame** — before the composer's
    /// entry, the sheets and the preview's handler can see them. Only in the
    /// settle pass (events exist there alone), and never from a text field, a
    /// menu or a game that the person turned to. `preview_has_them`:
    /// `PreviewPane.keepsKeys`.
    pub fn claimKeys(self: *Tour, ctx: *const Context, preview_has_them: bool) void {
        if (!ctx.settle_pass or self.held or !(self.isOpen() or self.caret_lent)) return;
        const in_box = chat_composer.hasKeyboard();
        if (!in_box) self.caret_lent = false;
        const now = self.step() orelse return self.takeCaret();
        // "Type it here", and nothing is typed yet: there the keys are the tour's
        // as well.
        const waiting = in_box and self.blank and now.typing;
        if (self.bubble_id) |id| {
            // `draw` left the keyboard in the bubble. Somewhere else now, the
            // person put it there: a click, or F6. Back from photo mode there is
            // no bubble yet, and it comes up with the keyboard again.
            const is_up = dvui.currentWindow().subwindows.get(id) != null;
            self.has_keyboard = !is_up or dvui.focusedSubwindowId() == id;
            if (isUnderKeyboard(id)) return;
        }
        if (preview_has_them or (self.caret_lent and self.blank and self.playing)) {
            // They pressed Play, as the first tour tells them to: an arrow turned
            // the tour's page, and it was over before they had steered.
            if (self.has_keyboard or waiting) self.letGo();
            return;
        }
        if (!self.has_keyboard and !waiting and ctx.text_input_active) return;
        const on_button = !waiting and dvui.focusedWidgetId() != null;
        // On a control they went to by keys, Enter and the arrows are its own.
        const on_theirs = !self.has_keyboard and on_button and ds.focusVisible();
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            // They type: what comes after it is their message's.
            if (waiting and event.evt == .text) return;
            if (event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down) continue;
            if (key.mod.control() or key.mod.command() or key.mod.alt() or key.mod.shift()) continue;
            const mapped: Key = switch (key.code) {
                .escape => .escape,
                .enter, .kp_enter => .enter,
                .right => .right,
                .left => .left,
                else => continue,
            };
            if (on_theirs and mapped != .escape) continue;
            // Tab went to one of the bubble's buttons: Enter presses that one.
            if (mapped == .enter and self.has_keyboard and on_button) continue;
            if (self.press(mapped)) event.handled = true;
            if (!self.isOpen()) return;
        }
    }

    /// The keyboard to nobody: the next key is the game's, or what the preview has
    /// open. Not the chat box's, which may have had it before the tour.
    fn letGo(self: *Tour) void {
        const base = dvui.currentWindow().data().id;
        dvui.focusSubwindow(base, null);
        dvui.focusWidget(null, base, null);
        self.has_keyboard = false;
        self.caret_lent = false;
    }

    /// The step's caret out of the chat box again, unless something is written
    /// there.
    fn takeCaret(self: *Tour) void {
        if (self.caret_lent and self.blank) dvui.focusWidget(null, dvui.currentWindow().data().id, null);
        self.caret_lent = false;
    }

    /// Draw the current step's bubble over the whole window, after BOTH panes
    /// have drawn (the targets' rects are this frame's).
    pub fn draw(self: *Tour, anchors: Anchors) void {
        const now = self.step() orelse return;
        const found = anchors.find(now);
        // Nothing before `follow` has looked at the panes: that card may be up.
        if (self.held or !self.around.entered or self.waitsFor(now, found != null)) {
            self.bubble_id = null;
            self.last_bubble = null;
            self.last_target = null;
            return;
        }
        const theme = ds.tokens.current;
        const window_scale = dvui.windowRectScale();
        const panes = natural(window_scale, anchors.bounds);
        const bounds = if (self.waitingCards(window_scale)) |cards| tour_place.rightOf(cards, panes) else panes;
        const target: ?Rect = if (found) |control| natural(window_scale, control.rect) else null;
        // Another window, or a card that came or went: all of it is tried again.
        if (!std.meta.eql(bounds, self.room)) self.less = .nothing;
        self.room = bounds;

        const width = layout.snap(@min(tour_place.bubble_width, @max(0, bounds.w - 2 * tour_place.edge_margin)));
        const measured: f32 = if (self.body_id) |id| (if (dvui.minSizeGet(id)) |size| size.h else 0) else 0;
        const height = layout.snapUp(if (measured > 0) measured else tour_place.estimated_height);
        const last = if (target == null and self.arrived) self.last_bubble else null;
        const placed = if (last) |there| tour_place.stay(there, bounds, width, height) else place(target, bounds, width, height, now.sides);
        const bubble = snapRect(placed.bubble);
        // Its control stands still: a page that opened for it scrolls to it first.
        const still = if (target) |control| (if (self.last_target) |before| std.meta.eql(control, before) else false) else false;
        const too_tall = measured > bounds.h - 2 * tour_place.edge_margin;
        if (measured > 0 and (too_tall or (still and tour_place.hides(bubble, target.?)))) self.less = switch (self.less) {
            .nothing => if (self.offerOf(now) == .ask) .quote else .caption,
            .quote => .caption,
            .caption, .words => .words,
        };
        self.last_bubble = bubble;
        self.last_side = placed.side;
        self.last_target = target;
        // Each step's bubble fades in where it lands (docs/EDITOR.md → "Motion").
        const fade = motion.pageFade("tour_step", self.turn);
        defer fade.restore();

        // The subwindow covers the bubble AND its arrow, so the arrow is drawn
        // inside the clip and the mouse over it belongs to the tour.
        const arrow = layout.snap(tour_place.arrow_size);
        var outer = bubble;
        var inset: dvui.Rect = .{};
        switch (placed.side) {
            .above => {
                outer.h += arrow;
                inset.h = arrow;
            },
            .below => {
                outer.y -= arrow;
                outer.h += arrow;
                inset.y = arrow;
            },
            .left => {
                outer.w += arrow;
                inset.w = arrow;
            },
            .right => {
                outer.x -= arrow;
                outer.w += arrow;
                inset.x = arrow;
            },
            .inside, .corner, .edge, .centred => {},
        }

        var floating: dvui.FloatingWidget = undefined;
        floating.init(@src(), .{}, .{
            .id_extra = self.turn,
            .rect = .{ .x = outer.x, .y = outer.y, .w = outer.w, .h = outer.h },
            .tag = bubble_tag,
            .background = false,
        });
        defer floating.deinit();
        self.holdKeyboard(floating.data().id, now);
        if (found) |control| drawRing(control.rect, window_scale.s);

        const radius = layout.snap(theme.radius_lg);
        var frame = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .margin = inset,
        });
        {
            const border = layout.snap(theme.border_width);
            var box = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .background = true,
                .color_fill = .{ .color = theme.surface_2 },
                // A SOLID accent ring on a tonal surface: the design system's
                // "this is the thing to look at" (the welcome sheet's selected
                // card), never the accent at an alpha over a dark surface.
                .color_border = .{ .color = theme.accent },
                .border = dvui.Rect.all(border),
                .corners = dvui.CornerRect.round(radius),
                .padding = ds.padding(layout.snap(theme.space_md)),
                .box_shadow = .{
                    .color = theme.shadow_color,
                    .corners = dvui.CornerRect.round(radius),
                    .offset = .{ .x = 0, .y = theme.elevation_2_offset },
                    .fade = theme.elevation_2_fade,
                    .alpha = theme.shadow_alpha,
                },
            });
            self.body_id = box.data().id;
            self.drawContents(now, found);
            box.deinit();
        }
        frame.deinit();

        if (placed.side.hasArrow()) drawArrow(window_scale, bubble, placed, arrow, theme.accent);
    }

    /// Where the chat has its cards, while something there waits for an answer.
    fn waitingCards(self: *const Tour, window_scale: dvui.RectScale) ?Rect {
        if (!self.chat_waits) return null;
        const messages = natural(window_scale, feature_door.tagged(chat_pane.messages_tag) orelse return null);
        // As far in from the column's edges as the transcript has them.
        const margin = ds.tokens.current.space_md;
        return .{ .x = messages.x + margin, .y = messages.y, .w = messages.w - 2 * margin, .h = messages.h };
    }

    /// Whether the bubble stays away this frame: its place is not open yet, or
    /// has not drawn its control.
    fn waitsFor(self: *Tour, now: Step, found: bool) bool {
        feature_door.want(&.{});
        // It was there: scrolled away since, it is not pulled back.
        if (self.arrived) return false;
        const door = now.place();
        const pending = !feature_door.same(door, self.around.opened);
        // It may be further down its sheet, or only a part of it in sight.
        if (!pending) feature_door.want(switch (now.at) {
            .control => |names| names,
            .place => feature_door.controls(door),
            .picture, .tool, .nowhere => &.{},
        });
        self.arrived = found and !pending;
        if (!pending and (found or door == .none)) return false;
        if (self.waited >= patience) return false;
        self.waited += 1;
        dvui.refresh(null, @src(), null);
        return true;
    }

    /// The keyboard is the bubble's when the step comes up, also when the sheet
    /// under it took it as it opened, and again when the bubble is pressed: a
    /// `FloatingWidget` never focuses itself, and the picture under it leaves a
    /// press on another window alone. A step that says to type puts the caret in
    /// the chat box instead, once: what a person typed there went nowhere, and
    /// their Enter turned the page. The keyboard is the chat box's from then on,
    /// or the bubble takes it back after the first letter: with one there the box
    /// is no longer empty, and a frame has two passes.
    fn holdKeyboard(self: *Tour, id: dvui.Id, now: Step) void {
        self.bubble_id = id;
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            const mouse = event.evt.mouse;
            if (mouse.action != .press or mouse.floating_win != id) continue;
            self.has_keyboard = true;
            self.takeCaret();
            dvui.focusSubwindow(id, event.num);
        }
        // A menu that a key opened keeps it.
        if (isUnderKeyboard(id)) self.has_keyboard = false;
        if (!self.has_keyboard) return;
        if (now.typing and self.blank) {
            if (self.caret_owed and !self.playing and chat_composer.focusComposer() != null) {
                self.caret_owed = false;
                self.caret_lent = true;
            }
            if (chat_composer.hasKeyboard()) {
                self.has_keyboard = false;
                return;
            }
        }
        self.takeCaret();
        dvui.focusSubwindow(id, null);
    }

    /// What the step offers now: once it is connected, its sentence.
    fn offerOf(self: *const Tour, now: Step) tour_steps.Offer {
        return if (now.offer == .connect and self.connected) .ask else now.offer;
    }

    fn drawContents(self: *Tour, now: Step, found: ?Found) void {
        const theme = ds.tokens.current;
        self.drawHeader(now);
        if (!self.isOpen()) return;
        if (self.less.hasCaption()) wrappedText(@src(), 0, now.title, ds.fontSemibold(theme.font_size_lg), theme.text_primary);
        const text = now.words(self.agent_need);
        wrappedText(@src(), 1, if (self.less == .words) firstSentence(text) else text, ds.font(theme.font_size_md), theme.text_secondary);
        if (found) |control| if (control.behind_menu) {
            wrappedText(@src(), 2, "In a window this narrow it is behind this menu.", ds.font(theme.font_size_md), theme.text_secondary);
        };
        // On a computer without git "everything can be undone" is not so.
        if (now.about().area == .back and self.no_history.len > 0) {
            var buffer: [192]u8 = undefined;
            wrappedText(@src(), 3, std.fmt.bufPrint(&buffer, "Not in this project yet: {s}.", .{self.no_history}) catch self.no_history, ds.font(theme.font_size_md), theme.text_primary);
        }
        if (now.lines.len > 0) drawLines(now.lines);
        const offer = self.offerOf(now);
        if (offer == .ask and self.less == .nothing) drawQuote(now.about().ask);
        self.drawFooter(now, offer);
    }

    /// The caption (which walk, and how far) and the close button. The step's title
    /// is in the place of a caption that is left away.
    fn drawHeader(self: *Tour, now: Step) void {
        const theme = ds.tokens.current;
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer header.deinit();
        // Packed from the right and before the words: a long title wraps in the
        // room that is left. It squeezed the button.
        var wrap = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
        const wrap_rect = wrap.data().rectScale().r;
        const closed = ds.iconButton(@src(), "tour_close", ds.icons.x).variant(.ghost).size(.sm).tag(close_tag).draw();
        wrap.deinit();
        ds.tooltip(@src(), wrap_rect).text("Close (Esc)").draw();
        if (closed) return self.dismiss();
        if (!self.less.hasCaption()) return theme_dvui.words(@src(), now.title, .{
            .padding = dvui.Rect.all(0),
            .font = ds.fontSemibold(theme.font_size_lg),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
        });
        var buffer: [96]u8 = undefined;
        dvui.labelNoFmt(@src(), self.caption(&buffer), .{}, .{
            // On the line the title and the words under it start on.
            .padding = dvui.Rect.all(0),
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme.accent },
            .gravity_y = 0.5,
        });
    }

    /// "2 of 6 · Esc to close" on the first tour, "Making things · 2 of 5" in a
    /// chapter, and the area's name alone over a single step.
    pub fn caption(self: *const Tour, buffer: []u8) []const u8 {
        const request = self.showing orelse return "";
        const title = request.title();
        if (title.len == 0) return std.fmt.bufPrint(buffer, "{d} of {d} · Esc to close", .{ self.position(), self.count() }) catch "";
        if (self.count() == 1) return title;
        return std.fmt.bufPrint(buffer, "{s} · {d} of {d}", .{ title, self.position(), self.count() }) catch title;
    }

    /// What the step offers at the left, Back and Next at the right.
    fn drawFooter(self: *Tour, now: Step, offer: tour_steps.Offer) void {
        const theme = ds.tokens.current;
        // In a box of its own: the row is then not a second "caption, then
        // controls" row for `ui_lint.column` to line up against the header.
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        const words: []const u8 = switch (offer) {
            .none => "",
            .ask => "Put this in the chat",
            .connect => |label| label,
        };
        if (words.len > 0 and layout.button(@src(), words, .outlined).tag(offer_tag).draw()) {
            self.take = if (offer == .ask) .{ .ask = now.about().ask } else .connect;
            return self.close(.finished);
        }
        ds.spacer(@src());
        var ways = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{});
        defer ways.deinit();
        const last = self.index + 1 == self.count();
        const went_back = self.count() > 1 and layout.button(@src(), "Back", .ghost).disabled(self.index == 0).tag(back_tag).draw();
        const onward: []const u8 = if (now.onward == .features) "See what it can do" else if (last) "Done" else "Next";
        const went_on = layout.button(@src(), onward, .filled).tag(next_tag).draw();
        if (went_back) self.back();
        if (went_on) self.next();
    }
};

/// Whether the keyboard is in something that came up over the bubble: a menu or
/// a panel the person opened. The sheet of a step comes up before its bubble.
fn isUnderKeyboard(bubble: dvui.Id) bool {
    const windows = &dvui.currentWindow().subwindows;
    var over = false;
    for (windows.stack.items) |*window| {
        if (window.id == windows.focused_id) return over;
        if (window.id == bubble) over = true;
    }
    return false;
}

/// The bubble, and its buttons, by tag (the pane tests press them).
pub const bubble_tag = "tour-bubble";
pub const close_tag = "tour-close";
pub const back_tag = "tour-back";
pub const next_tag = "tour-next";
pub const offer_tag = "tour-offer";

/// What the shell does with the person's editor settings: start the tour
/// when it has never been finished or closed (`done` is `Settings.tour_done`),
/// unless the environment says otherwise (`ZIGAME_TOUR`, read by the caller:
/// `"0"` never, `"1"` always).
pub fn shouldStart(done: bool, env_value: ?[]const u8) bool {
    if (env_value) |value| {
        if (std.mem.eql(u8, value, "0")) return false;
        if (std.mem.eql(u8, value, "1")) return true;
    }
    return !done;
}

/// …and when: at once for a scripted conversation (`--demo`) and for who asked for it
/// with `ZIGAME_TOUR=1`, else after the person's own first minutes (`Tour.wait`).
pub fn open(tour: *Tour, done: bool, env_value: ?[]const u8, scripted: bool) void {
    if (!shouldStart(done, env_value)) return;
    if (scripted or std.mem.eql(u8, env_value orelse "", "1")) tour.start() else tour.wait();
}

/// …and remembers it: a tour that ended (either way) sets `done`. Answers
/// true when `done` changed, so the caller knows the file needs a write.
pub fn remember(tour: *Tour, done: *bool) bool {
    _ = tour.takeEnded() orelse return false;
    if (done.*) return false;
    done.* = true;
    return true;
}

/// `ZIGAME_TOUR` from the process environment, or null.
pub fn envValue() ?[]const u8 {
    const value = std.c.getenv("ZIGAME_TOUR") orelse return null;
    return std.mem.span(value);
}

// ─── Anchors ────────────────────────────────────────────────────────────────

/// The control a step points at, found on screen.
pub const Found = struct {
    rect: dvui.Rect.Physical,
    /// It is the tool bar's `⋯`: the chip itself has no room.
    behind_menu: bool = false,
};

/// Where a step's control is this frame (PHYSICAL pixels, as dvui tags and the
/// preview report them), and the room the bubble may use. Read after both panes
/// drew.
pub const Anchors = struct {
    /// Where the bubble may go: the two panes' rect — under the title bar and
    /// inside the window frame, so the bubble never covers either.
    bounds: dvui.Rect.Physical,
    /// The part of the picture the drawer does not cover.
    picture: ?dvui.Rect.Physical = null,

    pub fn read(bounds: dvui.Rect.Physical, picture: ?dvui.Rect.Physical) Anchors {
        return .{ .bounds = bounds, .picture = picture };
    }

    pub fn find(self: Anchors, step: Step) ?Found {
        switch (step.at) {
            .nowhere => return null,
            .place => return .{ .rect = feature_door.control(step.place()) orelse return null },
            .picture => {
                const picture = self.picture orelse return null;
                return if (picture.w > 0 and picture.h > 0) .{ .rect = picture } else null;
            },
            .control => |names| return .{ .rect = feature_door.firstTagged(names) orelse return null },
            .tool => |tool| {
                if (tool.tagName()) |name| if (feature_door.tagged(name)) |rect| return .{ .rect = rect };
                return .{ .rect = feature_door.tagged(preview_pane.Tool.overflow.tagName().?) orelse return null, .behind_menu = true };
            },
        }
    }
};

// ─── The drawing ────────────────────────────────────────────────────────────

fn natural(window_scale: dvui.RectScale, physical: dvui.Rect.Physical) Rect {
    const rect = window_scale.rectFromPhysical(physical);
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

/// Every edge of the bubble on a whole physical pixel (`ui_lint.snapped`).
fn snapRect(rect: Rect) Rect {
    return .{ .x = layout.snap(rect.x), .y = layout.snap(rect.y), .w = layout.snap(rect.w), .h = layout.snap(rect.h) };
}

/// A thin accent line around the control the bubble is about: on a sheet with
/// thirty of them the arrow alone does not say which.
fn drawRing(control: dvui.Rect.Physical, scale: f32) void {
    const theme = ds.tokens.current;
    const width = @max(1, @round(1.5 * scale));
    control.stroke(dvui.CornerRect.Physical.round(theme.radius_md * scale), .{
        .thickness = width,
        .color = .{ .color = theme.accent },
        .closed = true,
    });
}

/// The arrow: a filled triangle from the bubble's edge to the target's.
fn drawArrow(window_scale: dvui.RectScale, bubble: Rect, placed: Placement, size: f32, color: dvui.Color) void {
    const half = tour_place.arrow_half_base;
    const reach = tour_place.arrow_reach;
    const slide = tour_place.slide;
    var points: [3]dvui.Point = undefined;
    switch (placed.side) {
        .above => {
            const tip_x = slide(placed.tip_x, bubble.x + reach, bubble.right() - reach);
            points = .{ .{ .x = tip_x - half, .y = bubble.bottom() }, .{ .x = tip_x, .y = bubble.bottom() + size }, .{ .x = tip_x + half, .y = bubble.bottom() } };
        },
        .below => {
            const tip_x = slide(placed.tip_x, bubble.x + reach, bubble.right() - reach);
            points = .{ .{ .x = tip_x - half, .y = bubble.y }, .{ .x = tip_x + half, .y = bubble.y }, .{ .x = tip_x, .y = bubble.y - size } };
        },
        .left => {
            const tip_y = slide(placed.tip_y, bubble.y + reach, bubble.bottom() - reach);
            points = .{ .{ .x = bubble.right(), .y = tip_y - half }, .{ .x = bubble.right() + size, .y = tip_y }, .{ .x = bubble.right(), .y = tip_y + half } };
        },
        .right => {
            const tip_y = slide(placed.tip_y, bubble.y + reach, bubble.bottom() - reach);
            points = .{ .{ .x = bubble.x, .y = tip_y - half }, .{ .x = bubble.x, .y = tip_y + half }, .{ .x = bubble.x - size, .y = tip_y } };
        },
        .inside, .corner, .edge, .centred => return,
    }
    var builder = dvui.Path.Builder.init(dvui.currentWindow().lifo());
    defer builder.deinit();
    for (points) |point| {
        const physical = window_scale.pointToPhysical(point);
        builder.addPoint(physical);
    }
    builder.build().fillConvex(.{ .color = .{ .color = color }, .fade = 1.0 });
}

/// The list under a step's words: an icon and a few words a line.
fn drawLines(lines: []const tour_steps.Line) void {
    const theme = ds.tokens.current;
    var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
    defer column.deinit();
    for (lines, 0..) |line, index| {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = index, .expand = .horizontal });
        defer row.deinit();
        ds.icon(@src(), ds.Source.namedIcon("tour_line", line.icon)).style(.accent).size(.sm).gravityY(0.5).draw();
        // Not a label: one that is a part of a pixel too wide ends in "…".
        theme_dvui.words(@src(), line.text, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_primary },
            .padding = .{},
            .gravity_y = 0.5,
        });
    }
}

/// The sentence "Put this in the chat" is about, drawn as a message.
fn drawQuote(words: []const u8) void {
    const theme = ds.tokens.current;
    var quote = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_3 },
        .corners = dvui.CornerRect.round(layout.snap(theme.radius_md)),
        .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
    });
    defer quote.deinit();
    wrappedText(@src(), 0, words, ds.font(theme.font_size_md), theme.text_primary);
}

/// A paragraph that wraps at the bubble's width. Its height lands on a whole
/// physical pixel through dvui's own `snap_to_pixels` rounding.
fn firstSentence(text: []const u8) []const u8 {
    const stop = std.mem.find(u8, text, ". ") orelse return text;
    return text[0 .. stop + 1];
}

fn wrappedText(src: std.builtin.SourceLocation, key: usize, text: []const u8, font: dvui.Font, color: dvui.Color) void {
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
    _ = @import("tour_tests.zig");
    _ = @import("tour_pane_tests.zig");
    _ = @import("tour_first_launch_tests.zig");
    _ = @import("tour_sheets_tests.zig");
    _ = @import("tour_points_tests.zig");
}
