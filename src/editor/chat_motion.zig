//! **The chat in motion**: nothing in the transcript changes in one frame.
//!
//! - The follow **glides** to the live end (`Glide`) instead of jumping.
//! - A new row **fades in** (`Fades`).
//! - A reply's words are **revealed** at a bounded rate (`Reveal`), the same
//!   for text that streams in a word at a time (Claude) and text that arrives
//!   whole (Codex), and always finish within `Reveal.window` of the last word.
//! - A reply whose words are still arriving **never jumps** (`Ratchet`): its
//!   row takes what it measured on two passes running, so a paragraph that
//!   re-flows for one pass cannot move the rows under it.
//! - An answered card **shrinks** to its summary line (`Collapse`) instead of
//!   vanishing.
//! - The **activity line** (`Activity`) says what a turn is doing, from send to
//!   its end.
//!
//! Every duration and easing is the design system's (`ds.motion`), so the chat
//! moves like the rest of the editor. Under reduced motion every one of them
//! is at its end at once. All of it is numbers against the pane's clock
//! (`Context.now`): pure, deterministic and held in tests; the drawing is in
//! `chat_transcript.zig` and `chat_activity.zig`. A running animation asks for
//! the next frame (`Motion.animating`); a still chat asks for nothing.
const std = @import("std");
const ds = @import("dvui_ds");
const conversation = @import("conversation.zig");

/// A design-system duration token (microseconds) in seconds.
pub fn seconds(token: i32) f64 {
    return @as(f64, @floatFromInt(token)) / std.time.us_per_s;
}

/// How far along `duration` seconds from `started` the clock is at `now`,
/// eased by the design system's `default` curve: 0 before, 1 at the end.
pub fn eased(started: f64, duration: f64, now: f64) f32 {
    if (!(duration > 0)) return 1;
    const linear = (now - started) / duration;
    if (!(linear > 0)) return 0;
    if (linear >= 1) return 1;
    return std.math.clamp(ds.motion.default(@floatCast(linear)), 0, 1);
}

/// The transcript's scroll as one pass drew it, logical pixels: the offset
/// its rows were laid out at, and the end the content had (its height from
/// the pass before, less the viewport).
pub const Scroll = struct {
    offset: f32 = 0,
    max: f32 = 0,
    viewport: f32 = 0,
};

/// **The follow glides.** A transcript following its live end moves to a
/// new end over `duration`, eased, from wherever it is: a reply growing a
/// line, a card arriving, a burst of fifty. Each new end starts a new glide
/// from the offset reached, timed from the frame before, so a stream that
/// moves the end every frame is followed smoothly rather than restarted from
/// rest. It only ever moves toward the end; an end that came back up (the
/// content shrank under the offset) is met at once, as the scroll container
/// would clamp it anyway.
pub const Glide = struct {
    from: f32 = 0,
    to: f32 = 0,
    started: f64 = 0,
    running: bool = false,

    pub const duration = seconds(ds.motion.normal);

    /// The whole layout moved by `by` (a row above the view changed): so do
    /// the two ends of a glide under way, which goes on as it was.
    pub fn shift(self: *Glide, by: f32) void {
        if (!self.running) return;
        self.from += by;
        self.to += by;
    }

    /// The offset to lay the transcript out at, `now`: `current` is where it
    /// rests, `target` the end it follows, `before` the previous frame's clock.
    pub fn step(self: *Glide, current: f32, target: f32, now: f64, before: f64, reduced: bool) f32 {
        if (reduced or target <= current + 0.01) {
            self.running = false;
            self.to = target;
            return target;
        }
        if (!self.running or @abs(target - self.to) > 0.01) {
            self.from = current;
            self.to = target;
            // From the frame before: the first frame of a glide already
            // moves, as a stream's every frame would otherwise be a frame
            // at rest.
            self.started = if (now > before and now - before < 0.1) before else now - 1.0 / 60.0;
            self.running = true;
        }
        const progress = eased(self.started, duration, now);
        if (progress >= 1) {
            self.running = false;
            return target;
        }
        return std.math.clamp(self.from + (self.to - self.from) * progress, current, target);
    }
};

/// **Rows fade in.** Every entry that arrives after the chat opened fades
/// from clear to whole over `duration`; the ones it opened with are whole.
/// At most `capacity` fades run at once: the oldest one past that is whole.
pub const Fades = struct {
    /// Entries before `base` are whole; null before the first `sync`.
    base: ?usize = null,
    /// When entry `base + n` arrived.
    starts: [capacity]f64 = undefined,
    count: usize = 0,

    pub const capacity = 64;
    pub const duration = seconds(ds.motion.normal);

    /// The transcript holds `entries` entries at `now`.
    pub fn sync(self: *Fades, entries: usize, now: f64) void {
        const base = self.base orelse {
            self.base = entries;
            return;
        };
        if (entries < base + self.count) {
            // Cleared, or rows taken away: what is left is whole.
            self.base = entries;
            self.count = 0;
            return;
        }
        while (self.base.? + self.count < entries) {
            if (self.count == capacity) self.dropOldest();
            self.starts[self.count] = now;
            self.count += 1;
        }
        while (self.count > 0 and now - self.starts[0] >= duration) self.dropOldest();
    }

    fn dropOldest(self: *Fades) void {
        std.mem.copyForwards(f64, self.starts[0 .. self.count - 1], self.starts[1..self.count]);
        self.count -= 1;
        self.base.? += 1;
    }

    /// How opaque entry `index` is drawn at `now`, 0 to 1.
    pub fn alpha(self: *const Fades, index: usize, now: f64) f32 {
        const base = self.base orelse return 1;
        if (index < base or index >= base + self.count) return 1;
        return eased(self.starts[index - base], duration, now);
    }

    pub fn running(self: *const Fades) bool {
        return self.count > 0;
    }
};

/// **A reply's words are revealed.** The newest reply shows its words at a
/// rate that ends `window` after the last of them arrived, and never slower
/// than `min_rate`: a whole reply (Codex) types itself out in under half a
/// second, a stream (Claude) shows each delta as smoothly as it came. The cut
/// is at a word's end, outside an open `**` or `` ` ``, so nothing is
/// reflowed by half a word or a marker that closes a frame later.
pub const Reveal = struct {
    /// The entry being revealed.
    index: ?usize = null,
    /// Bytes shown, fractional.
    shown: f64 = 0,
    /// Bytes a second.
    rate: f64 = 0,
    /// The text's length when the rate was set.
    known: usize = 0,
    /// Entries before this one are never revealed again.
    from: usize = 0,

    /// Every word arrived is shown this long after the last one, at most.
    pub const window = seconds(ds.motion.slower) * 0.9;
    /// Bytes a second, the slowest a reveal goes.
    pub const min_rate: f64 = 400;

    /// A new reply at `index` (the newest entry): the one before ends whole.
    pub fn start(self: *Reveal, index: usize) void {
        if (index < self.from) return;
        self.index = index;
        self.shown = 0;
        self.rate = 0;
        self.known = 0;
        self.from = index + 1;
    }

    /// One frame: `dt` seconds passed and the reply is `length` bytes, still
    /// `streaming` or not.
    pub fn advance(self: *Reveal, length: usize, streaming: bool, dt: f64, reduced: bool) void {
        if (self.index == null) return;
        const total: f64 = @floatFromInt(length);
        if (reduced) {
            self.shown = total;
            self.known = length;
        }
        if (length != self.known) {
            self.rate = @max(min_rate, @max(0, total - self.shown) / window);
            self.known = length;
        }
        self.shown = @min(total, self.shown + self.rate * @max(dt, 0));
        if (!streaming and self.shown >= total) self.index = null;
    }

    /// Whether entry `index` is still being revealed.
    pub fn revealing(self: *const Reveal, index: usize) bool {
        return self.index == index;
    }

    /// The part of `text` to draw for entry `index`.
    pub fn cut(self: *const Reveal, index: usize, text: []const u8) []const u8 {
        if (self.index != index) return text;
        const end: usize = @intFromFloat(@floor(@max(self.shown, 0)));
        return wordCut(text, end);
    }
};

/// `text` cut at or before byte `end`: after a word (at a space or a line's
/// end), on a UTF-8 boundary, and never inside an unclosed `**` or `` ` ``
/// (it is cut before the marker that opened it).
pub fn wordCut(text: []const u8, end: usize) []const u8 {
    if (end >= text.len) return text;
    var at = end;
    while (at > 0 and text[at - 1] != ' ' and text[at - 1] != '\n') at -= 1;
    if (at == 0) {
        // One long word: cut where a code point starts.
        at = end;
        while (at > 0 and (text[at] & 0xC0) == 0x80) at -= 1;
    }
    var shown = text[0..at];
    // An open marker is shown with the words that close it.
    while (true) {
        const bold = openMarker(shown, "**");
        const code = openMarker(shown, "`");
        const open = @min(bold orelse shown.len, code orelse shown.len);
        if (open >= shown.len) break;
        shown = shown[0..open];
    }
    return shown;
}

/// Where the last unclosed `marker` in `text` starts, or null when every one
/// is closed. A fence (```) is not three backticks.
fn openMarker(text: []const u8, marker: []const u8) ?usize {
    var open: ?usize = null;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, marker)) |found| {
        if (marker.len == 1 and std.mem.startsWith(u8, text[found..], "```")) {
            at = found + 3;
            continue;
        }
        open = if (open == null) found else null;
        at = found + marker.len;
    }
    return open;
}

/// **A live reply never jumps.** While a reply's words arrive (streamed, or
/// revealed), its row is exactly as tall as the smaller of the reply's last
/// two measures, and never shorter than it was: on the pass words land, the
/// design system's reply block still has the width of the words before
/// (it is as wide as its text), so a line that just grew wraps one word
/// early and the reply measures a line taller for that pass only. The row
/// never takes that line, so nothing under it moves, nor the end the
/// transcript follows; a line that stays shows a pass later. A new width
/// keeps the height until the reply has measured twice at it (the words
/// wrap anew). The pass the last words land wraps early too, so the row
/// lets go only once the words have stopped and the reply has measured
/// the same twice running: then it is as tall as it stays. The design system's
/// streaming caret is not drawn: it is a line of its own under the text
/// that went away in one frame when the words stopped, and the transcript
/// jumped back by it; the activity line says the reply is being written.
pub const Ratchet = struct {
    index: ?usize = null,
    width: f32 = 0,
    height: f32 = 0,
    /// The reply's measure on the pass before, if any.
    last: ?f32 = null,
    /// Whether `height` was measured at `width`.
    settled: bool = false,

    /// Entry `index` was drawn: `live` while its words arrive (after that,
    /// the row it holds is let go at its first two measures alike), in a column
    /// `width` logical px wide, the reply itself `measured` px tall on the
    /// pass before (null: not drawn then).
    pub fn note(self: *Ratchet, index: usize, live: bool, width: f32, measured: ?f32) void {
        if (self.index != index and !live) return;
        if (self.index != index) {
            self.* = .{ .index = index, .width = width };
        } else if (@abs(width - self.width) > 0.25) {
            self.* = .{ .index = index, .width = width, .height = self.height };
        }
        const height = measured orelse return;
        if (self.last) |last| {
            if (!live and @abs(last - height) < 0.01) {
                self.* = .{};
                return;
            }
            const both = @min(last, height);
            self.height = if (self.settled) @max(self.height, both) else both;
            self.settled = true;
        }
        self.last = height;
    }

    /// The height entry `index`'s row takes while its words arrive, logical
    /// px (0 until the reply has measured twice); null when it holds no row
    /// (not live, or let go).
    pub fn held(self: *const Ratchet, index: usize) ?f32 {
        return if (self.index == index) self.height else null;
    }
};

/// **An answered card shrinks.** The row of entry `index` keeps a least
/// height that falls from the card's to nothing over `duration`, so the card
/// becomes its summary line in a slide, not a cut, and the transcript under
/// a follow eases down with it.
pub const Collapse = struct {
    index: usize = 0,
    from: f32 = 0,
    started: f64 = 0,
    running: bool = false,

    pub const duration = seconds(ds.motion.normal);

    pub fn start(self: *Collapse, index: usize, height: f32, now: f64) void {
        if (!(height > 0)) return;
        self.* = .{ .index = index, .from = height, .started = now, .running = true };
    }

    /// The least height of entry `index`'s row at `now`, logical px (0: none).
    pub fn minHeight(self: *const Collapse, index: usize, now: f64, reduced: bool) f32 {
        if (!self.running or index != self.index or reduced) return 0;
        const progress = eased(self.started, duration, now);
        if (progress >= 1) return 0;
        return self.from * (1 - progress);
    }

    /// Once a frame: a collapse that reached its end is over.
    pub fn update(self: *Collapse, now: f64, reduced: bool) void {
        if (self.running and (reduced or eased(self.started, duration, now) >= 1)) self.running = false;
    }
};

/// **What a turn is doing**, from send to its end.
pub const Activity = enum {
    /// Nothing said yet, or the agent thinks between steps.
    thinking,
    /// Words of a reply are arriving.
    writing,
    /// A tool runs (its name beside).
    running,
    /// A card waits on the person.
    waiting,

    /// The line's words, `tool` the running tool's name.
    pub fn words(self: Activity, tool: []const u8, buffer: []u8) []const u8 {
        return switch (self) {
            .thinking => "Thinking\u{2026}",
            .writing => "Writing\u{2026}",
            .waiting => "Waiting for your answer",
            .running => std.fmt.bufPrint(buffer, "Running {s}\u{2026}", .{tool}) catch "Running a tool\u{2026}",
        };
    }
};

/// A tool's name as the line shows it: an MCP server's prefix taken off
/// (`zigame__run_tests` and `mcp__zigame__run_tests` are `run_tests`).
pub fn toolName(name: []const u8) []const u8 {
    if (std.mem.lastIndexOf(u8, name, "__")) |at| return name[at + 2 ..];
    return name;
}

/// Seconds as the line shows them: "4s", "1m 05s", "1h 02m".
pub fn elapsed(seconds_in: f64, buffer: []u8) []const u8 {
    const whole: u64 = if (seconds_in > 0) @intFromFloat(@floor(seconds_in)) else 0;
    if (whole < 60) return std.fmt.bufPrint(buffer, "{d}s", .{whole}) catch "";
    if (whole < 3600) return std.fmt.bufPrint(buffer, "{d}m {d:0>2}s", .{ whole / 60, whole % 60 }) catch "";
    return std.fmt.bufPrint(buffer, "{d}h {d:0>2}m", .{ whole / 3600, (whole % 3600) / 60 }) catch "";
}

/// **Shown and hidden, eased**: a value that moves toward 1 while `on` and
/// toward 0 while not, crossing in `duration`. The activity line and the
/// new-messages pill grow and fade with it.
pub const Presence = struct {
    value: f32 = 0,

    pub const duration = seconds(ds.motion.normal);

    pub fn step(self: *Presence, on: bool, dt: f64, reduced: bool) void {
        const goal: f32 = if (on) 1 else 0;
        if (reduced) {
            self.value = goal;
            return;
        }
        const travel: f32 = @floatCast(@max(dt, 0) / duration);
        self.value = if (on) @min(goal, self.value + travel) else @max(goal, self.value - travel);
    }

    /// The value through the design system's easing, for a height or alpha.
    pub fn shown(self: Presence) f32 {
        if (self.value <= 0) return 0;
        if (self.value >= 1) return 1;
        return std.math.clamp(ds.motion.default(self.value), 0, 1);
    }

    pub fn moving(self: Presence, on: bool) bool {
        return if (on) self.value < 1 else self.value > 0;
    }
};

/// Everything the chat keeps between passes to move smoothly.
pub const Motion = struct {
    /// The last pass's scroll (`Scroll`).
    scroll: Scroll = .{},
    /// The clock of this frame and of the frame before (`Context.now`).
    now: f64 = 0,
    before: f64 = 0,
    glide: Glide = .{},
    fades: Fades = .{},
    reveal: Reveal = .{},
    collapse: Collapse = .{},
    ratchet: Ratchet = .{},
    /// Whether a row was laid out before it was measured on the pass the
    /// follow's end comes from (its first pass, or a live reply held a pass):
    /// that end is not the transcript's yet, so reaching it is not arriving.
    unmeasured: bool = false,
    /// The activity line, shown while a turn runs.
    activity: Presence = .{},
    /// When the turn in flight started, on the pane's clock; null when none.
    turn_since: ?f64 = null,
    /// When it ended: the line, shrinking away, keeps its last time.
    turn_ended: ?f64 = null,
    /// The new-messages pill, shown while the person reads above new entries.
    pill: Presence = .{},
    /// How tall the pill's row was laid out on the last pass, logical px:
    /// the transcript under it is short by that much on the next one (a
    /// box sizes its children from their last pass), so its end rises by
    /// it as the pill leaves.
    pill_laid: f32 = 0,
    /// The same of the activity line and the gap over it (`chat_activity.lineHeight`).
    line_laid: f32 = 0,
    /// Entries the person has seen at the live end: more than this while
    /// they read above them shows the pill.
    seen: usize = 0,
    /// The first pass ran: rows already there are never revealed.
    synced: bool = false,
    /// Entries already looked at for a reply to reveal.
    scanned: usize = 0,
    /// When the first pass ran, and whether the follow has reached a measured
    /// end since: until then, for `opening_seconds`, the follow jumps to the
    /// end (`follow`), what the chat opened with or what fills it as it opens.
    opened: f64 = 0,
    arrived: bool = false,
    /// What the line said last, kept while it shrinks away after the turn.
    last_activity: Activity = .thinking,
    /// The kinds of the newest `kinds_kept` entries on the last pass, from
    /// entry `kinds_base`: a card that became a line since collapses.
    kinds: [kinds_kept]std.meta.Tag(conversation.Entry) = undefined,
    kinds_base: usize = 0,
    kinds_len: usize = 0,

    pub const kinds_kept = 64;

    /// Whether the clock has not moved since the chat opened: motion is time,
    /// so a chat drawn on one instant (its first frame, or a test that draws
    /// without a clock) shows every motion at its end, as under reduced motion.
    pub fn timeless(self: *const Motion) bool {
        return self.now == self.opened;
    }

    /// A new frame's clock: true on its first pass.
    pub fn tick(self: *Motion, now: f64) bool {
        if (now == self.now) return false;
        self.before = self.now;
        self.now = now;
        return true;
    }

    /// Seconds since the frame before (0 on the first).
    pub fn dt(self: *const Motion) f64 {
        return if (self.before > 0) self.now - self.before else 0;
    }

    /// How long a chat that is opening may take to reach its end by jumping:
    /// rows measured on the first frames move the end, and a session resumed
    /// as the pane opens fills it on the frames after.
    pub const opening_seconds = 1.0;

    /// The follow's next offset toward `target`, the transcript's end: it
    /// glides (`Glide`), except that a chat that is opening jumps to its end,
    /// never scrolling through what was already there, and an end more
    /// than two screens away is met one screen short and glided from there.
    /// An end measured with rows not yet measured (`unmeasured`) is not
    /// arrived at: a chat that opens keeps jumping until its end is real.
    pub fn follow(self: *Motion, current: f32, target: f32, reduced: bool) f32 {
        const opening = !self.arrived and self.now - self.opened < opening_seconds;
        const screen = self.scroll.viewport;
        const from = if (screen > 0 and target - current > 2 * screen) target - screen else current;
        const next = self.glide.step(from, target, self.now, self.before, reduced or opening);
        if (target > 0 and next >= target and !self.unmeasured) self.arrived = true;
        return next;
    }

    /// Whether anything is moving: the chat asks for the next frame.
    pub fn animating(self: *const Motion, busy: bool) bool {
        return busy or !self.settled(busy);
    }

    /// Whether nothing moves the transcript or its offset (the bar may still
    /// sweep while a turn runs): a hand reaches what it sees, as a person
    /// does once a card has glided into view.
    pub fn settled(self: *const Motion, busy: bool) bool {
        return !(self.glide.running or self.fades.running() or self.reveal.index != null or
            self.collapse.running or self.activity.moving(busy) or self.pill.value > 0 and self.pill.value < 1);
    }
};
