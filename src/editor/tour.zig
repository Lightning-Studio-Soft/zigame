//! **The tour: five tooltips on the editor's first launch**.
//!
//! A person who opens the editor for the first time sees two panes and a chat
//! box, and nothing says that the chat is where the game is made, that the
//! picture can be clicked, that every turn can be taken back, that the game
//! runs right here or where the agent and its model are chosen. Five
//! coachmarks say it, one at a time, each pointing at the real widget:
//!
//! | Step | Points at | Says |
//! | --- | --- | --- |
//! | 1 | the chat composer (`chat_pane.composer_tag`) | what to type |
//! | 2 | the picture (`PreviewPane.viewport_rect`) | click to select, drag to move |
//! | 3 | the checkpoint strip (`chat_pane.checkpoint_strip_tag`) | every turn can be undone |
//! | 4 | the Play chip (`preview-tool-play`) | Play runs it here, Stop puts it back |
//! | 5 | the title bar's agent caption (`chat_model_picker.caption_tag`), else the composer's model pill | choose the agent and its model |
//!
//! **Anchored to the widgets' rectangles, never to coordinates.** The bubble is
//! placed each frame from the rect the target registered THIS frame (dvui tags,
//! read after both panes drew), so a resized window, a dragged split, a 175 %
//! display or a narrow chat column moves the bubble with its target. `place` is
//! pure — a target, the room the bubble may use and its size in, a rect and an
//! arrow out — and `tour_tests.zig` holds it; the pane harness then measures the
//! drawn bubble against the real widgets at 1.0 and 1.75 (`tour_pane_tests.zig`).
//!
//! **Dismissable and keyboard-reachable.** `Esc` closes it, `Enter` or `→` goes
//! on (the last step's `Enter` finishes), `←` goes back; the same four are the
//! bubble's own buttons. The keys are taken at the TOP of the frame
//! (`claimKeys`), before any widget draws, for the reason `window_keys.zig` and
//! the history sheet take theirs there — and only while no text field holds the
//! keyboard, so a person who clicks into the composer and types is never
//! interrupted: `Enter` sends their message, not the tour.
//!
//! **Remembered per user, re-openable.** Finishing or closing it writes
//! `tour_done` into the editor's own `editor.json` (`settings.zig`), so it
//! greets a person once, not a project once. `/tour` in the chat and the
//! "Take the tour" button on the `F1` sheet start it again. `ZIGAME_TOUR=0`
//! keeps it from starting by itself (a scripted live drive), `ZIGAME_TOUR=1`
//! starts it every launch (a demo); the file is untouched either way.
//!
//! **Built from the design system's pieces**: the bubble is a `dvui`
//! floating subwindow — the only thing that owns the mouse over the widgets it
//! covers, as the history sheet learned — styled from `ds.tokens` the way
//! `ds.tooltip` is, with `layout.button`s. dvui-ds has a hover tooltip but no
//! coachmark (a persistent bubble with an arrow and actions), so this one lives
//! in the editor first; lifting it into the design system is noted in the
//! roadmap.
const std = @import("std");

/// The modifier's name in a hint: `Cmd` on macOS, `Ctrl` elsewhere.
const host_look = @import("host_look.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const motion = @import("motion.zig");
const layout = @import("layout.zig");
const chat_pane = @import("chat_pane.zig");
const preview_pane = @import("preview_pane.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const Context = @import("context.zig").Context;

// ─── The steps ──────────────────────────────────────────────────────────────

/// One coachmark.
pub const Step = enum(u8) {
    composer,
    preview,
    checkpoints,
    play,
    agent,

    pub const count: usize = 5;

    /// The heading.
    pub fn title(self: Step) []const u8 {
        return switch (self) {
            .composer => "Say what you want",
            .preview => "This is your game",
            .checkpoints => "Every turn can be undone",
            .play => "Press Play",
            .agent => "Choose your agent",
        };
    }

    /// The sentence under it.
    pub fn body(self: Step) []const u8 {
        return switch (self) {
            .composer => "Type what you want here, like \"make the ball bounce\" or \"add three coins\", and press Enter. The agent changes the game while you watch.",
            .preview => "Click a thing to select it and drag its handles to move it. Right-drag looks around; F frames what you picked.",
            .checkpoints => "Every turn and every edit is saved here. Undo takes the last one back; click an older one to go back to it.",
            .play => host_look.text("Play runs the game right here. Stop puts everything back the way it was. {primary}+P does the same from anywhere."),
            .agent => host_look.text("Choose your agent and model here: Claude Code, Codex or Gemini CLI, the model it uses and how hard it thinks. {primary}+Shift+M opens it from anywhere. The gear beside it opens Settings."),
        };
    }

    /// Where the bubble tries to go, in order, before it falls back to the
    /// middle of the window.
    pub fn sides(self: Step) []const Side {
        return switch (self) {
            // Above the composer, over the message list it will fill.
            .composer => &.{ .above, .right, .inside },
            // ON the picture, at its bottom edge: it is the thing being
            // described, and the middle is where the scene's objects are.
            .preview => &.{ .inside, .left },
            // Under the strip, over the conversation.
            .checkpoints => &.{ .below, .right, .inside },
            // Under the tool bar's Play chip, over the picture's top-left.
            .play => &.{ .below, .left, .right },
            // Under the title bar's caption, over the panes.
            .agent => &.{ .below, .left, .above },
        };
    }

    /// The dump tag the drawn bubble carries on this step, so a test and
    /// `zigame ui dump --pane tour` can name it.
    pub fn tagName(self: Step) []const u8 {
        return switch (self) {
            .composer => "tour-composer",
            .preview => "tour-preview",
            .checkpoints => "tour-checkpoints",
            .play => "tour-play",
            .agent => "tour-agent",
        };
    }
};

/// A key the tour answers to — dvui's, narrowed so the state machine is
/// testable without a window.
pub const Key = enum { escape, enter, right, left };

/// How a run of the tour ended.
pub const End = enum {
    /// `Done` on the last step (or `Enter` there).
    finished,
    /// `Esc`, or the bubble's close button, on any step.
    dismissed,
};

// ─── The state machine ──────────────────────────────────────────────────────

pub const Tour = struct {
    /// The step on screen, or null while the tour is closed.
    step: ?Step = null,
    /// How the last run ended, until the shell takes it and remembers it.
    ended: ?End = null,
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

    /// Open the tour on its first step (again, when it already ran).
    pub fn start(self: *Tour) void {
        self.step = .composer;
        self.ended = null;
    }

    pub fn isOpen(self: *const Tour) bool {
        return self.step != null;
    }

    /// 1-based position, for the "2 of 4" caption.
    pub fn position(self: *const Tour) usize {
        const step = self.step orelse return 0;
        return @backingInt(step) + 1;
    }

    /// The next step; the last one's `next` finishes the tour.
    pub fn next(self: *Tour) void {
        const step = self.step orelse return;
        const index = @backingInt(step);
        if (index + 1 >= Step.count) {
            self.close(.finished);
            return;
        }
        self.step = @fromBackingInt(@intCast(index + 1));
    }

    /// The step before; the first step stays where it is.
    pub fn back(self: *Tour) void {
        const step = self.step orelse return;
        const index = @backingInt(step);
        if (index == 0) return;
        self.step = @fromBackingInt(@intCast(index - 1));
    }

    /// Close it from wherever it is.
    pub fn dismiss(self: *Tour) void {
        if (self.step == null) return;
        self.close(.dismissed);
    }

    fn close(self: *Tour, how: End) void {
        self.step = null;
        self.ended = how;
        self.last_bubble = null;
        self.last_target = null;
    }

    /// Answer one key. True when the tour used it (and so the key is taken).
    pub fn press(self: *Tour, key: Key) bool {
        if (self.step == null) return false;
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

    // ─── The frame ──────────────────────────────────────────────────────

    /// **The tour's keys, at the top of the frame** — before the composer's
    /// entry, the sheets and the preview's handler can see them. Only in the
    /// settle pass (events exist there alone) and only while no text field
    /// had the keyboard last frame: typing in the composer is never taken
    /// over by the tour.
    pub fn claimKeys(self: *Tour, ctx: *const Context) void {
        if (self.step == null or !ctx.settle_pass or ctx.text_input_active) return;
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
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
            if (self.press(mapped)) event.handled = true;
            if (self.step == null) return;
        }
    }

    /// Draw the current step's bubble over the whole window, after BOTH panes
    /// have drawn (the targets' rects are this frame's).
    pub fn draw(self: *Tour, anchors: Anchors) void {
        const step = self.step orelse return;
        const theme = ds.tokens.current;
        const window_scale = dvui.windowRectScale();
        const bounds = natural(window_scale, anchors.bounds);
        const target: ?Rect = if (anchors.rectFor(step)) |physical| natural(window_scale, physical) else null;

        const width = layout.snap(@min(bubble_width, @max(0, bounds.w - 2 * edge_margin)));
        const measured: f32 = if (self.body_id) |id| (if (dvui.minSizeGet(id)) |size| size.h else 0) else 0;
        const height = layout.snapUp(if (measured > 0) measured else estimated_height);
        const placed = place(target, bounds, width, height, step.sides());
        const bubble = snapRect(placed.bubble);
        self.last_bubble = bubble;
        self.last_side = placed.side;
        self.last_target = target;
        // Each step's bubble fades in where it lands (docs/EDITOR.md → "Motion").
        const fade = motion.pageFade("tour_step", @backingInt(step));
        defer fade.restore();

        // The subwindow covers the bubble AND its arrow, so the arrow is drawn
        // inside the clip and the mouse over it belongs to the tour.
        const arrow = layout.snap(arrow_size);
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
            .inside, .centred => {},
        }

        var floating: dvui.FloatingWidget = undefined;
        floating.init(@src(), .{}, .{
            .rect = .{ .x = outer.x, .y = outer.y, .w = outer.w, .h = outer.h },
            .tag = step.tagName(),
            .background = false,
        });
        defer floating.deinit();
        // **A press on the bubble gives the tour the keys back.** A
        // `FloatingWidget` never focuses itself, and the picture under the
        // bubble leaves a press on another window alone, so without this the
        // composer would keep the keyboard and the tour would never see a key.
        const bubble_id = floating.data().id;
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            const mouse = event.evt.mouse;
            if (mouse.action == .press and mouse.floating_win == bubble_id) dvui.focusSubwindow(bubble_id, event.num);
        }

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
            self.drawContents(step);
            box.deinit();
        }
        frame.deinit();

        if (placed.side.hasArrow()) drawArrow(window_scale, bubble, placed, arrow, theme.accent);
    }

    fn drawContents(self: *Tour, step: Step) void {
        const theme = ds.tokens.current;
        {
            // The counter (with the key hint riding on it) and the close
            // button: the one "caption, then control" row in the bubble.
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
            defer header.deinit();
            var counter_buffer: [48]u8 = undefined;
            const counter = std.fmt.bufPrint(&counter_buffer, "{d} of {d} · Esc to close", .{ self.position(), Step.count }) catch "";
            dvui.labelNoFmt(@src(), counter, .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme.accent },
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            var close_wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5, .tag = close_tag });
            const closed = ds.iconButton(@src(), "tour_close", ds.icons.x).variant(.ghost).size(.sm).draw();
            close_wrap.deinit();
            if (closed) {
                self.dismiss();
                return;
            }
        }
        wrappedText(@src(), 0, step.title(), ds.fontSemibold(theme.font_size_lg), theme.text_primary);
        wrappedText(@src(), 1, step.body(), ds.font(theme.font_size_md), theme.text_secondary);
        {
            // Back and Next, packed at the right edge as ONE group inside the
            // footer: the footer then has a single child, so it is not a
            // second "caption, then controls" row for `ui_lint.column` to line
            // up against the header.
            var footer = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer footer.deinit();
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .gravity_x = 1 });
            defer row.deinit();
            const first = step == .composer;
            var back_wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5, .tag = back_tag });
            const went_back = layout.button(@src(), "Back", .ghost).disabled(first).draw();
            back_wrap.deinit();
            var next_wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5, .tag = next_tag });
            const last = @backingInt(step) + 1 == Step.count;
            const went_on = layout.button(@src(), if (last) "Done" else "Next", .filled).draw();
            next_wrap.deinit();
            if (went_back and !first) self.back();
            if (went_on) self.next();
        }
    }
};

/// The bubble's buttons, by tag (the pane tests press them).
pub const close_tag = "tour-close";
pub const back_tag = "tour-back";
pub const next_tag = "tour-next";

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

/// The four targets' rects this frame (PHYSICAL pixels, as dvui tags and the
/// preview report them), and the room the bubble may use.
pub const Anchors = struct {
    /// Where the bubble may go: the two panes' rect — under the title bar and
    /// inside the window frame, so the bubble never covers either.
    bounds: dvui.Rect.Physical,
    composer: ?dvui.Rect.Physical = null,
    preview: ?dvui.Rect.Physical = null,
    checkpoints: ?dvui.Rect.Physical = null,
    play: ?dvui.Rect.Physical = null,
    agent: ?dvui.Rect.Physical = null,

    /// Read the targets from this frame's dvui tags, and the picture from the
    /// preview (the part of it the drawer does not cover). Call after both
    /// panes drew.
    pub fn read(bounds: dvui.Rect.Physical, picture: ?dvui.Rect.Physical) Anchors {
        return .{
            .bounds = bounds,
            .composer = taggedRect(chat_pane.composer_tag),
            .preview = picture,
            .checkpoints = taggedRect(chat_pane.checkpoint_strip_tag),
            .play = taggedRect(preview_pane.Tool.play.tagName().?),
            // The title bar's caption; a frame without the bar (a headless
            // scene) has the composer's model pill, or nothing.
            .agent = taggedRect(chat_model_picker.caption_tag) orelse taggedRect(chat_pane.model_pill_tag),
        };
    }

    pub fn rectFor(self: Anchors, step: Step) ?dvui.Rect.Physical {
        const found = switch (step) {
            .composer => self.composer,
            .preview => self.preview,
            .checkpoints => self.checkpoints,
            .play => self.play,
            .agent => self.agent,
        } orelse return null;
        if (found.w <= 0 or found.h <= 0) return null;
        return found;
    }
};

/// A tag's rect when it was registered THIS frame and is visible.
fn taggedRect(name: []const u8) ?dvui.Rect.Physical {
    const found = dvui.tagGet(name) orelse return null;
    if (!found.visible) return null;
    return found.rect;
}

// ─── Placement (pure) ───────────────────────────────────────────────────────

/// Widest a bubble gets, logical pixels.
pub const bubble_width: f32 = 320;
/// The first frame's height, before dvui has measured the content.
pub const estimated_height: f32 = 150;
/// How far the bubble stays from the edge of the room it has.
pub const edge_margin: f32 = 8;
/// The gap between a bubble and its target, which the arrow spans.
pub const arrow_size: f32 = 8;
/// Half the arrow's base.
pub const arrow_half_base: f32 = 8;

/// A rectangle in logical pixels.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn centerX(self: Rect) f32 {
        return self.x + self.w / 2;
    }

    pub fn centerY(self: Rect) f32 {
        return self.y + self.h / 2;
    }

    /// Whether the two share any area (touching is not overlapping).
    pub fn overlaps(self: Rect, other: Rect) bool {
        return self.x < other.right() and other.x < self.right() and
            self.y < other.bottom() and other.y < self.bottom();
    }

    /// Whether `other` lies wholly inside this one, within `slack`.
    pub fn contains(self: Rect, other: Rect, slack: f32) bool {
        return other.x >= self.x - slack and other.y >= self.y - slack and
            other.right() <= self.right() + slack and other.bottom() <= self.bottom() + slack;
    }
};

/// Which side of its target a bubble sits on.
pub const Side = enum {
    above,
    below,
    left,
    right,
    /// On the target itself, at its bottom edge (a target much bigger than
    /// the bubble: the picture).
    inside,
    /// The target is not on screen: the middle of the room, no arrow.
    centred,

    pub fn hasArrow(self: Side) bool {
        return switch (self) {
            .above, .below, .left, .right => true,
            .inside, .centred => false,
        };
    }
};

/// Where a bubble goes.
pub const Placement = struct {
    /// The bubble, without its arrow.
    bubble: Rect,
    side: Side,
    /// The arrow's tip, ON the target's edge (meaningless without an arrow).
    tip_x: f32 = 0,
    tip_y: f32 = 0,
};

/// **Place a `width x height` bubble next to `target` inside `bounds`**, trying
/// `sides` in order. A side fits when the whole bubble lies inside `bounds`
/// (less `edge_margin`) without covering the target; along the other axis the
/// bubble centres on the target and slides to stay in bounds, and the arrow's
/// tip follows the target's centre as far as the bubble's straight edge
/// allows. No side fits, or no target: the middle of `bounds`.
pub fn place(target: ?Rect, bounds: Rect, width: f32, height: f32, sides: []const Side) Placement {
    const room: Rect = .{
        .x = bounds.x + edge_margin,
        .y = bounds.y + edge_margin,
        .w = @max(0, bounds.w - 2 * edge_margin),
        .h = @max(0, bounds.h - 2 * edge_margin),
    };
    const centred: Placement = .{
        .bubble = .{
            .x = room.x + @max(0, (room.w - width) / 2),
            .y = room.y + @max(0, (room.h - height) / 2),
            .w = width,
            .h = height,
        },
        .side = .centred,
    };
    const aim = target orelse return centred;
    for (sides) |side| {
        switch (side) {
            .above, .below => {
                const y = if (side == .above) aim.y - arrow_size - height else aim.bottom() + arrow_size;
                // A bubble under a target ABOVE the room (the title bar's
                // agent caption) may start at the room's very top: its arrow
                // spans the margin, up to the target.
                const top = if (side == .below) bounds.y else room.y;
                if (y < top or y + height > room.bottom()) continue;
                const x = slide(aim.centerX() - width / 2, room.x, room.right() - width);
                return .{
                    .bubble = .{ .x = x, .y = y, .w = width, .h = height },
                    .side = side,
                    .tip_x = slide(aim.centerX(), x + arrow_reach, x + width - arrow_reach),
                    .tip_y = if (side == .above) aim.y else aim.bottom(),
                };
            },
            .left, .right => {
                const x = if (side == .left) aim.x - arrow_size - width else aim.right() + arrow_size;
                if (x < room.x or x + width > room.right()) continue;
                const y = slide(aim.centerY() - height / 2, room.y, room.bottom() - height);
                return .{
                    .bubble = .{ .x = x, .y = y, .w = width, .h = height },
                    .side = side,
                    .tip_x = if (side == .left) aim.x else aim.right(),
                    .tip_y = slide(aim.centerY(), y + arrow_reach, y + height - arrow_reach),
                };
            },
            .inside => {
                if (aim.w < width + 2 * edge_margin or aim.h < height + 2 * edge_margin) continue;
                const x = slide(aim.centerX() - width / 2, @max(room.x, aim.x + edge_margin), @min(room.right(), aim.right() - edge_margin) - width);
                const y = aim.bottom() - edge_margin - height;
                if (y < room.y or y + height > room.bottom()) continue;
                return .{ .bubble = .{ .x = x, .y = y, .w = width, .h = height }, .side = .inside };
            },
            .centred => return centred,
        }
    }
    return centred;
}

/// How far from the bubble's corner the arrow's centre may come: the corner's
/// radius plus half the base, so the arrow always meets a straight edge.
const arrow_reach: f32 = 12 + arrow_half_base;

/// `value` kept inside `[low, high]`; when the range is empty (the bubble is
/// wider than the room) the low end wins, so the bubble starts at the edge.
fn slide(value: f32, low: f32, high: f32) f32 {
    if (high < low) return low;
    return std.math.clamp(value, low, high);
}

fn natural(window_scale: dvui.RectScale, physical: dvui.Rect.Physical) Rect {
    const rect = window_scale.rectFromPhysical(physical);
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

/// Every edge of the bubble on a whole physical pixel (`ui_lint.snapped`).
fn snapRect(rect: Rect) Rect {
    return .{ .x = layout.snap(rect.x), .y = layout.snap(rect.y), .w = layout.snap(rect.w), .h = layout.snap(rect.h) };
}

/// The arrow: a filled triangle from the bubble's edge to the target's.
fn drawArrow(window_scale: dvui.RectScale, bubble: Rect, placed: Placement, size: f32, color: dvui.Color) void {
    const half = arrow_half_base;
    var points: [3]dvui.Point = undefined;
    switch (placed.side) {
        .above => {
            const tip_x = slide(placed.tip_x, bubble.x + arrow_reach, bubble.right() - arrow_reach);
            points = .{ .{ .x = tip_x - half, .y = bubble.bottom() }, .{ .x = tip_x, .y = bubble.bottom() + size }, .{ .x = tip_x + half, .y = bubble.bottom() } };
        },
        .below => {
            const tip_x = slide(placed.tip_x, bubble.x + arrow_reach, bubble.right() - arrow_reach);
            points = .{ .{ .x = tip_x - half, .y = bubble.y }, .{ .x = tip_x + half, .y = bubble.y }, .{ .x = tip_x, .y = bubble.y - size } };
        },
        .left => {
            const tip_y = slide(placed.tip_y, bubble.y + arrow_reach, bubble.bottom() - arrow_reach);
            points = .{ .{ .x = bubble.right(), .y = tip_y - half }, .{ .x = bubble.right() + size, .y = tip_y }, .{ .x = bubble.right(), .y = tip_y + half } };
        },
        .right => {
            const tip_y = slide(placed.tip_y, bubble.y + arrow_reach, bubble.bottom() - arrow_reach);
            points = .{ .{ .x = bubble.x, .y = tip_y - half }, .{ .x = bubble.x, .y = tip_y + half }, .{ .x = bubble.x - size, .y = tip_y } };
        },
        .inside, .centred => return,
    }
    var builder = dvui.Path.Builder.init(dvui.currentWindow().lifo());
    defer builder.deinit();
    for (points) |point| {
        const physical = window_scale.pointToPhysical(point);
        builder.addPoint(physical);
    }
    builder.build().fillConvex(.{ .color = .{ .color = color }, .fade = 1.0 });
}

/// A paragraph that wraps at the bubble's width. Its height lands on a whole
/// physical pixel through dvui's own `snap_to_pixels` rounding. Until dvui-ds
/// 2629c9c `ds.snapHeightBox` fed last frame's height back as a minimum and so
/// never shrank — step 2's two lines drew in step 1's three (the capture that
/// found it, 2026-09-26); it pins nothing now, but a plain text layout needs
/// no box at all (`layout.snappedHeight` is the same rule).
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
}
