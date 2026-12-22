//! **A turn is always visibly alive.** From send to the turn's end the chat
//! shows a thin bar moving along the top of the composer and one line under
//! the newest entry: "Thinking… · 12s", "Writing…", "Running run_tests…",
//! "Waiting for your answer". Read from what the session's events already
//! folded into the transcript (`chat_fold.zig`), no protocol of its own.
//! Under reduced motion the bar stands still.
//!
//! Also here: the frame's motion bookkeeping (`syncMotion`: rows fading in,
//! words revealed, the line and the pill shown or hidden) and the
//! **new-messages pill**, shown under the transcript while the person reads
//! above entries that arrived since; it takes them to the live end.
//!
//! Functions of `ChatPane`, called from `chat_transcript.zig` and
//! `chat_composer.zig`; the numbers are `chat_motion.zig`'s.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const conversation = @import("conversation.zig");
const chat_motion = @import("chat_motion.zig");
// Not `motion`: `syncMotion` keeps a local by that name.
const editor_motion = @import("motion.zig");
const theme_dvui = @import("theme_dvui.zig");
const Context = @import("context.zig").Context;
const ChatPane = @import("chat_pane.zig").ChatPane;

/// The activity line's tag (`zigame ui dump`, tests).
pub const activity_tag = "chat.activity";
/// The new-messages pill's tag.
pub const new_messages_tag = "chat.new-messages";

/// How far back from the newest entry a card still waiting is looked for.
const waiting_lookback = 24;
/// One sweep of the bar across the composer, seconds.
const bar_period: f64 = 1.6;

/// Whether the chat moves at all: not under Reduced motion (the editor's
/// setting, or a pane test that leaves `harness.motion` off: `motion.zig`),
/// nor on a clock that has not moved since the chat opened
/// (`chat_motion.Motion.timeless`).
pub fn reduced(self: *const ChatPane) bool {
    return editor_motion.reduced() or self.motion.timeless();
}

/// **The frame's motion**, once per pass before the transcript is drawn:
/// the clock, the rows that arrived (they fade in; a reply among them is
/// revealed), the reveal's words, the line and the pill.
/// True on a frame's first pass.
pub fn syncMotion(self: *ChatPane, ctx: *const Context) bool {
    const motion = &self.motion;
    const fresh = motion.tick(ctx.now);
    const entries = self.convo.entries.items;
    const still = reduced(self);
    motion.fades.sync(entries.len, ctx.now);
    collapseReplaced(self);
    if (!motion.synced or entries.len < motion.scanned) {
        // The chat as it opened (or was cleared): nothing in it is revealed
        // again, and nothing in it is news for the pill.
        motion.reveal = .{ .from = entries.len };
        motion.scanned = entries.len;
        motion.seen = entries.len;
        motion.opened = ctx.now;
        motion.arrived = false;
        motion.synced = true;
    }
    // The newest reply among the entries that arrived since the last pass is
    // revealed (a demo reveals its own words).
    if (self.mode == .live) {
        var index = entries.len;
        while (index > motion.scanned) {
            index -= 1;
            if (entries[index] == .assistant) {
                motion.reveal.start(index);
                break;
            }
        }
    }
    motion.scanned = entries.len;
    if (!fresh) return false;
    const dt = motion.dt();
    if (motion.reveal.index) |index| {
        if (index < entries.len and entries[index] == .assistant) {
            const assistant = &entries[index].assistant;
            motion.reveal.advance(assistant.shown().len, assistant.streaming, dt, still);
        } else motion.reveal.index = null;
    }
    motion.collapse.update(ctx.now, still);
    const busy = self.isBusy();
    if (busy and (motion.turn_since == null or motion.turn_ended != null)) {
        motion.turn_since = ctx.now;
        motion.turn_ended = null;
    }
    if (!busy and motion.turn_since != null and motion.turn_ended == null) motion.turn_ended = ctx.now;
    motion.activity.step(busy, dt, still);
    if (self.stick_to_bottom) motion.seen = entries.len;
    // Under a hand on the scroll bar it neither comes nor goes: the track would
    // get longer or shorter under the pointer, and the thumb with it.
    if (self.scroll.grab == null) motion.pill.step(!self.stick_to_bottom and entries.len > motion.seen, dt, still);
    return true;
}

/// **A card answered shrinks to its line** (`chat_motion.Collapse`): its row
/// keeps the height it last measured and gives it up over the normal
/// duration. Called where the answer is taken, before the next pass lays the
/// row out small.
pub fn collapseRow(self: *ChatPane, index: usize) void {
    const heights = self.transcript_heights.slice();
    if (index >= heights.len) return;
    if (self.motion.collapse.running and self.motion.collapse.index == index) return;
    self.motion.collapse.start(index, heights[index], self.motion.now);
}

/// A card the pane turned into a line since the last pass (an expired card's
/// note, an undo confirmed) collapses as an answered one does: the newest
/// `Motion.kinds_kept` entries' kinds are compared with the last pass's.
fn collapseReplaced(self: *ChatPane) void {
    const motion = &self.motion;
    const entries = self.convo.entries.items;
    const base = entries.len -| chat_motion.Motion.kinds_kept;
    for (base..entries.len) |index| {
        const kind = std.meta.activeTag(entries[index]);
        if (index >= motion.kinds_base and index < motion.kinds_base + motion.kinds_len) {
            const before = motion.kinds[index - motion.kinds_base];
            if (before != kind and kind == .system) collapseRow(self, index);
        }
    }
    for (base..entries.len) |index| motion.kinds[index - base] = std.meta.activeTag(entries[index]);
    motion.kinds_base = base;
    motion.kinds_len = entries.len - base;
}

/// What the turn in flight is doing, or null when none is.
pub const Now = struct {
    kind: chat_motion.Activity,
    /// The running tool's name (`.running`).
    tool: []const u8 = "",
};

pub fn activityNow(self: *const ChatPane) ?Now {
    if (!self.isBusy()) return null;
    const entries = self.convo.entries.items;
    var index = entries.len;
    var looked: usize = 0;
    var running: ?[]const u8 = null;
    while (index > 0 and looked < waiting_lookback) : (looked += 1) {
        index -= 1;
        switch (entries[index]) {
            .question => |question| if (!question.submitted and !question.expired) return .{ .kind = .waiting },
            .approval => |approval| if (approval.choice == .none) return .{ .kind = .waiting },
            .plan => |plan| if (plan.choice == .none) return .{ .kind = .waiting },
            .tool => |tool| if (running == null and tool.status == .running) {
                running = tool.name;
            },
            else => {},
        }
    }
    if (self.streaming_index != null or self.motion.reveal.index != null) return .{ .kind = .writing };
    if (running) |name| return .{ .kind = .running, .tool = chat_motion.toolName(name) };
    return .{ .kind = .thinking };
}

/// How tall the activity line is on this pass with the gap over it, logical px:
/// 0 when it is not there.
pub fn lineHeight(self: *const ChatPane) f32 {
    const shown = self.motion.activity.shown();
    if (shown <= 0) return 0;
    return layout.snapUp(layout.control_height * shown) + ds.tokens.current.space_sm;
}

/// How much of the transcript's foot is on its way out, logical px: the New
/// messages row, and the activity line once the turn is over. The end comes up
/// by it, so a follow goes no further than where the end will be.
pub fn leaving(self: *const ChatPane) f32 {
    return pillHeight(self) + if (self.isBusy()) 0 else lineHeight(self);
}

/// **The activity line**, under the newest entry: a spinner, what the turn
/// does and how long it has run. It grows in when a turn starts and shrinks
/// away after it ends, over the design system's normal duration.
pub fn drawActivity(self: *ChatPane) void {
    self.motion.line_laid = lineHeight(self);
    const shown = self.motion.activity.shown();
    if (shown <= 0) return;
    const theme = ds.tokens.current;
    const now = activityNow(self);
    if (now) |value| self.motion.last_activity = value.kind;
    var tool_buffer: [96]u8 = undefined;
    const tool = if (now) |value| value.tool else "";
    const words = (if (now) |value| value.kind else self.motion.last_activity).words(tool, &tool_buffer);
    var time_buffer: [24]u8 = undefined;
    const since = self.motion.turn_since orelse self.motion.now;
    // The time stops when the turn ends, while the line shrinks away.
    const time = chat_motion.elapsed((self.motion.turn_ended orelse self.motion.now) - since, &time_buffer);

    const height = layout.control_height;
    const room = layout.snapUp(height * shown);
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = room },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = room },
        .tag = activity_tag,
    });
    defer row.deinit();
    const clip = dvui.clip(row.data().contentRectScale().r);
    defer dvui.clipSet(clip);
    const alpha = dvui.alpha(shown);
    defer dvui.alphaSet(alpha);
    {
        var lane = dvui.box(@src(), .{ .dir = .vertical }, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 0, .h = height } });
        defer lane.deinit();
        if (reduced(self)) {
            const dot = layout.snap(8);
            var mark = dvui.box(@src(), .{}, .{
                .gravity_y = 0.5,
                .min_size_content = .{ .w = dot, .h = dot },
                .background = true,
                .corners = .all(dot / 2),
                .color_fill = .{ .color = theme.accent },
            });
            mark.deinit();
        } else {
            ds.loader(@src()).size(.sm).style(.accent).draw();
        }
    }
    var line_buffer: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buffer, "{s} \u{b7} {s}", .{ words, time }) catch words;
    // One line: a long tool name ends in "…" rather than wrapping the row.
    theme_dvui.oneLine(@src(), line, .{}, .{
        .gravity_y = 0.5,
        .font = ds.font(theme.font_size_sm),
        .color_text = .{ .color = theme.text_muted },
    });
}

/// **The bar**: a thin segment sweeping along the composer's top edge while
/// a turn runs (still, under reduced motion), fading in and out with the
/// activity line. Drawn over the edge; it takes no room. Its colours are the
/// design system's opaque accent pair, the fade an opacity over the whole
/// bar: a translucent accent over the dark surface goes murky
/// (`theme_accent_tests.zig`).
pub fn drawActivityBar(self: *const ChatPane, edge: dvui.Rect.Physical) void {
    const shown = self.motion.activity.shown();
    if (shown <= 0 or !(edge.w > 0)) return;
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const thickness = @round(2 * (if (scale > 0) scale else 1));
    const bar: dvui.Rect.Physical = .{ .x = edge.x, .y = edge.y, .w = edge.w, .h = thickness };
    const fade = ds.withOpacity(shown);
    defer fade.restore();
    if (reduced(self)) {
        bar.fill(.{}, .{ .color = .{ .color = theme.accent } });
        return;
    }
    // A segment a third as wide as the edge, entering at the left and
    // leaving at the right, eased so it lingers at neither end.
    const since = self.motion.turn_since orelse self.motion.now;
    const phase: f32 = @floatCast(@mod(self.motion.now - since, bar_period) / bar_period);
    const width = edge.w / 3;
    const start = edge.x - width + (edge.w + width) * ds.motion.inOut(phase);
    const left = @max(edge.x, start);
    const right = @min(edge.x + edge.w, start + width);
    if (right <= left) return;
    bar.fill(.{}, .{ .color = .{ .color = theme.accentSoft() } });
    const segment: dvui.Rect.Physical = .{ .x = left, .y = edge.y, .w = right - left, .h = thickness };
    segment.fill(.{}, .{ .color = .{ .color = theme.accent } });
}

/// The New messages row's height, shown in full, logical px.
fn pillFullHeight() f32 {
    return layout.control_height + 2 * ds.tokens.current.space_xs;
}

/// How much the New messages row shortens the transcript this pass, logical
/// px: its height laid out on the pass before. The transcript's end rises
/// by it as the row leaves.
pub fn pillHeight(self: *const ChatPane) f32 {
    return self.motion.pill_laid;
}

/// **New messages**: while the person reads above entries that arrived since,
/// a pill under the transcript says so; it takes them to the live end, and
/// grows in and away over the normal duration.
pub fn drawNewMessages(self: *ChatPane) void {
    const shown = self.motion.pill.shown();
    // Whole pixels: the transcript gives it no fraction of one, and the end it
    // follows to is counted from this.
    const height = if (shown > 0) layout.snapUp(pillFullHeight() * shown) else 0;
    self.motion.pill_laid = height;
    if (shown <= 0) return;
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        .tag = new_messages_tag,
    });
    defer row.deinit();
    const clip = dvui.clip(row.data().contentRectScale().r);
    defer dvui.clipSet(clip);
    const alpha = dvui.alpha(shown);
    defer dvui.alphaSet(alpha);
    var center = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
    defer center.deinit();
    if (layout.button(@src(), "New messages", .outlined).icon("chat_new_messages", ds.icons.arrow_down).draw()) {
        self.stick_to_bottom = true;
        self.unstuck_until = 0;
    }
}
