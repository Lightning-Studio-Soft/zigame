//! The testing harness as it appears **in the chat and in the status strip**
//! (docs/TESTING.md → "In the editor",
//! the plan "Record and replay from the overlay bar").
//!
//! Everything here is **pure**: an `api.TestRunResult`, an `[]api.EventRecord`
//! or a `SystemTimings` in, owned strings and fixed buffers out. No dvui, no
//! `Session`, no allocation while drawing — `chat_pane.zig` builds a card once,
//! when the run finishes, and borrows it every frame after that, exactly the
//! way it treats a script-error card.
//!
//! Two rules the shapes encode:
//!
//! 1. **A failure carries its own repro.** The message, the frame, the file and
//!    the tail of the event trace go into ONE prompt string, which is what "Fix
//!    it" sends and what "Copy" copies — the same shape
//!    `conversation.appendScriptError` builds, so the agent sees one kind of
//!    bug report whether it came from Lua or from a play test.
//! 2. **The tail names the entity.** The last events before an assertion carry
//!    the entity they were about; the first one that has a name is what
//!    clicking the failure selects (`context.Selection`), so "the enemy fell
//!    through the floor" puts the enemy in the inspector without a search.
const std = @import("std");
const api = @import("../ops/api.zig");
const bench = @import("../harness/bench.zig");
const perf = @import("../harness/perf.zig");
const shell_word = @import("../util/shell_word.zig");

const Allocator = std.mem.Allocator;

/// Failing cases a card shows before the rest collapse into a count line. Six
/// is what fits in a chat pane without pushing the composer off screen.
pub const max_failures: usize = 6;
/// Event-trace lines kept per failure (the runner sends up to twenty).
pub const max_tail_lines: usize = 8;
/// Rows the `/events` card shows.
pub const max_event_rows: usize = 20;
/// Longest `detail` object shown on one event row.
pub const max_detail_bytes: usize = 72;
/// Frame time (ms) over which the perf line turns warm. 16.6 ms is 60 fps.
pub const frame_budget_ms: f64 = 16.6;
/// Frames between two perf-line rebuilds. The line is formatted then and only
/// then; every other frame draws the bytes already in the buffer.
pub const perf_interval_frames: u64 = 30;

// ─── The `/test` card ───────────────────────────────────────────────────────

/// One failing case, with everything needed to act on it.
pub const Failure = struct {
    /// The case name as `test("…")` gave it.
    name: []const u8,
    /// The test file it came from.
    file: []const u8,
    /// The failing assertion.
    message: []const u8,
    /// Simulation frame it failed on.
    frame: u64,
    /// The last events before the failure, one per line, already formatted.
    tail: []const u8,
    /// The entity the tail names first, or "" — what clicking the row selects.
    entity_name: []const u8,
    /// Exactly what "Fix it" sends and "Copy" puts on the clipboard.
    prompt: []const u8,
    /// "Fix it" has been pressed for this row (immediate-mode widget state).
    fix_requested: bool = false,
    /// The tail block is unfolded.
    expanded: bool = false,
};

/// A `run_tests` answer as one chat card. A later **passing** run rewrites this
/// same entry rather than appending a second one (`markPassed`), so a red card
/// turns green where the reader last saw it.
pub const TestRun = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    duration_ms: f64 = 0,
    /// The `/test <filter>` argument, "" when the whole suite ran.
    filter: []const u8 = "",
    /// "5 passed · 1 failed in 1.2 s".
    headline: []const u8 = "",
    /// At most `max_failures` of them.
    failures: []Failure = &.{},
    /// Failures the run had beyond `max_failures`.
    more: u32 = 0,

    pub fn ok(self: *const TestRun) bool {
        return self.failed == 0;
    }
};

/// Build the card from a run. Every string is copied into `arena` (the
/// conversation's), so the caller may free the `TestRunResult` immediately.
pub fn buildTestRun(arena: Allocator, result: api.TestRunResult, filter: []const u8) Allocator.Error!TestRun {
    var card = TestRun{
        .passed = result.passed,
        .failed = result.failed,
        .skipped = result.skipped,
        .duration_ms = result.duration_ms,
        .filter = try arena.dupe(u8, filter),
    };
    card.headline = try headlineText(arena, result, filter);

    var shown: usize = 0;
    for (result.cases) |case| {
        if (case.outcome != .failed) continue;
        if (shown == max_failures) {
            card.more += 1;
            continue;
        }
        shown += 1;
    }
    if (shown == 0) return card;

    const failures = try arena.alloc(Failure, shown);
    var index: usize = 0;
    for (result.cases) |case| {
        if (case.outcome != .failed) continue;
        if (index == failures.len) break;
        failures[index] = try buildFailure(arena, case);
        index += 1;
    }
    card.failures = failures;
    return card;
}

/// Whether a new run should rewrite `previous` (the card the reader last saw)
/// rather than be appended below it: the same suite, red before, green now.
///
/// The filter has to match, or `/test coin` passing would turn a card about the
/// whole suite green — which is the one thing a status light must never do.
pub fn flipsInPlace(previous: *const TestRun, result: api.TestRunResult, filter: []const u8) bool {
    return !previous.ok() and result.failed == 0 and std.mem.eql(u8, previous.filter, filter);
}

/// Rewrite the card in place for a run that passed: the counts, the headline
/// and no failures at all. The entry keeps its place in the conversation.
pub fn markPassed(card: *TestRun, arena: Allocator, result: api.TestRunResult) Allocator.Error!void {
    card.passed = result.passed;
    card.failed = result.failed;
    card.skipped = result.skipped;
    card.duration_ms = result.duration_ms;
    card.headline = try headlineText(arena, result, card.filter);
    card.failures = &.{};
    card.more = 0;
}

fn headlineText(arena: Allocator, result: api.TestRunResult, filter: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    writeHeadline(&out.writer, result, filter) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// "5 passed · 1 failed · 2 skipped in 1.2 s (filter: coin)".
pub fn writeHeadline(writer: *std.Io.Writer, result: api.TestRunResult, filter: []const u8) std.Io.Writer.Error!void {
    if (result.passed == 0 and result.failed == 0 and result.skipped == 0) {
        try writer.writeAll("no tests found");
    } else {
        try writer.print("{d} passed", .{result.passed});
        if (result.failed > 0) try writer.print(" · {d} failed", .{result.failed});
        if (result.skipped > 0) try writer.print(" · {d} skipped", .{result.skipped});
        if (result.notLookedAt() > 0) try writer.print(" ({d} for a picture nobody looked at)", .{result.notLookedAt()});
        try writer.print(" in {d:.1} s", .{result.duration_ms / 1000.0});
    }
    if (filter.len > 0) try writer.print(" (filter: {s})", .{filter});
}

fn buildFailure(arena: Allocator, case: api.TestCaseResult) Allocator.Error!Failure {
    const tail = try tailText(arena, case.events_json);
    var prompt: std.Io.Writer.Allocating = .init(arena);
    errdefer prompt.deinit();
    writeFixPrompt(&prompt.writer, case, tail) catch return error.OutOfMemory;
    return .{
        .name = try arena.dupe(u8, case.name),
        .file = try arena.dupe(u8, case.file),
        .message = try arena.dupe(u8, case.message),
        .frame = case.frame,
        .tail = tail,
        .entity_name = try arena.dupe(u8, firstEntityName(arena, case.events_json) orelse ""),
        .prompt = try prompt.toOwnedSlice(),
    };
}

fn tailText(arena: Allocator, events_json: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    writeEventTail(arena, &out.writer, events_json, max_tail_lines) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// What the agent is asked to fix. Deliberately the same three parts as a
/// script-error prompt: the failure, the evidence, and what to do next.
pub fn writeFixPrompt(writer: *std.Io.Writer, case: api.TestCaseResult, tail: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll("Fix this failing play test:\n```\n");
    try writer.print("{s}  ({s})\n{s}\nat frame {d}\n", .{ case.name, case.file, case.message, case.frame });
    if (tail.len > 0) {
        try writer.writeAll("last events before it:\n");
        try writer.writeAll(tail);
        if (tail[tail.len - 1] != '\n') try writer.writeByte('\n');
    }
    try writer.writeAll("```\nRead the test and the scripts it exercises, fix the cause, then run the tests again.");
}

/// The last events of a failure, one `frame  kind  entity  detail` line each,
/// newest last (the order the runner recorded them). `arena` is scratch: the
/// parsed JSON dies with the call.
pub fn writeEventTail(arena: Allocator, writer: *std.Io.Writer, events_json: []const u8, max_lines: usize) std.Io.Writer.Error!void {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), events_json, .{}) catch return;
    if (parsed != .array) return;
    const items = parsed.array.items;
    const start = items.len -| max_lines;
    var written: usize = 0;
    var detail_buffer: [max_detail_bytes + 8]u8 = undefined;
    for (items[start..]) |item| {
        if (item != .object) continue;
        const row = eventRowOf(item.object) orelse continue;
        if (written > 0) try writer.writeByte('\n');
        try writer.print("{d:>6}  {s}", .{ row.frame, row.kind });
        if (row.entity.len > 0) try writer.print("  {s}", .{row.entity});
        const detail = writeDetail(&detail_buffer, item.object);
        if (detail.len > 0) try writer.print("  {s}", .{detail});
        written += 1;
    }
}

/// The first entity NAME in an event tail, or null — what clicking a failing
/// case selects. Names come from the trace, which copies them at the time the
/// event happened, so a destroyed entity still has one.
pub fn firstEntityName(arena: Allocator, events_json: []const u8) ?[]const u8 {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), events_json, .{}) catch return null;
    if (parsed != .array) return null;
    // Newest first: the event closest to the assertion is the one that matters.
    var index = parsed.array.items.len;
    while (index > 0) {
        index -= 1;
        const item = parsed.array.items[index];
        if (item != .object) continue;
        const value = item.object.get("name") orelse continue;
        if (value != .string or value.string.len == 0) continue;
        return arena.dupe(u8, clip(value.string, 64)) catch null;
    }
    return null;
}

const Row = struct { frame: u64, kind: []const u8, entity: []const u8 };

fn eventRowOf(object: std.json.ObjectMap) ?Row {
    const kind = object.get("kind") orelse return null;
    if (kind != .string) return null;
    // ⚠ `{d}` on a SIGNED integer prints a leading `+` on this Zig master, and
    // every number out of `std.json` is an `i64` — so the frame is widened here
    // rather than at the format site.
    const frame_value = object.get("frame") orelse return null;
    const frame: u64 = switch (frame_value) {
        .integer => |number| @intCast(@max(0, number)),
        else => 0,
    };
    const name = object.get("name");
    const entity: []const u8 = if (name != null and name.? == .string) name.?.string else "";
    return .{ .frame = frame, .kind = kind.string, .entity = entity };
}

/// The `detail` object as compact `{key: value}` text in `buffer`, or "" when
/// it carries nothing. The values are what a reader wants (the other body in a
/// collision, the script and line of an error), so they are printed rather than
/// summarised — cut to the buffer, which is the row's whole budget.
fn writeDetail(buffer: []u8, object: std.json.ObjectMap) []const u8 {
    const detail = object.get("detail") orelse return "";
    if (detail != .object or detail.object.count() == 0) return "";
    const map = detail.object;
    var writer = std.Io.Writer.fixed(buffer);
    writer.writeByte('{') catch return "";
    var index: usize = 0;
    var iterator = map.iterator();
    while (iterator.next()) |pair| : (index += 1) {
        if (index > 0) writer.writeAll(", ") catch break;
        writer.print("{s}: ", .{pair.key_ptr.*}) catch break;
        writeScalar(&writer, pair.value_ptr.*) catch break;
    }
    writer.writeByte('}') catch {};
    return writer.buffered();
}

fn writeScalar(writer: *std.Io.Writer, value: std.json.Value) std.Io.Writer.Error!void {
    switch (value) {
        .string => |text| try writer.writeAll(text),
        // Unsigned on purpose: `{d}` on a signed integer prints a leading `+`
        // on this Zig master, and every JSON number arrives as an `i64`.
        .integer => |number| if (number < 0)
            try writer.print("-{d}", .{@as(u64, @intCast(-number))})
        else
            try writer.print("{d}", .{@as(u64, @intCast(number))}),
        .float => |number| try writer.print("{d:.3}", .{number}),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .null => try writer.writeAll("null"),
        else => try writer.writeAll("…"),
    }
}

/// `text` cut to `max` bytes at a code-point boundary, with an ellipsis.
pub fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var cut = max;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}

// ─── The `/events` card ─────────────────────────────────────────────────────

/// One line of the events peek.
pub const EventRow = struct {
    frame: u64,
    kind: []const u8,
    /// "id name", or "" when the event is about no entity.
    entity: []const u8,
    detail: []const u8,
};

/// The last events, as the human's window into what the agent sees.
pub const EventsCard = struct {
    /// The `/events <kind>` argument, "" for every kind.
    filter: []const u8 = "",
    rows: []EventRow = &.{},
};

/// Build the card from an `events` answer (already filtered and capped by the
/// op). Strings are copied into `arena`.
pub fn buildEvents(arena: Allocator, records: []const api.EventRecord, filter: []const u8) Allocator.Error!EventsCard {
    const count = @min(records.len, max_event_rows);
    const rows = try arena.alloc(EventRow, count);
    // The op returns the most recent ones; show them oldest-first so the card
    // reads down the page the way the log drawer does.
    const start = records.len - count;
    for (records[start..], rows) |record, *row| {
        row.* = .{
            .frame = record.frame,
            .kind = try arena.dupe(u8, record.kind),
            .entity = if (record.entity_name.len > 0)
                try std.fmt.allocPrint(arena, "{s} · {d}", .{ record.entity_name, record.entity orelse 0 })
            else
                "",
            .detail = try arena.dupe(u8, clip(std.mem.trim(u8, record.detail_json, " \t\r\n"), max_detail_bytes)),
        };
    }
    return .{ .filter = try arena.dupe(u8, filter), .rows = rows };
}

// ─── The recording card ─────────────────────────────────────────────────────

/// "Recorded 412 frames → replays/2026-09-04-101530.replay".
pub const Recording = struct {
    /// Simulation frames the recording spans.
    frames: u64,
    /// Rows written (key presses and releases, plus the digest checkpoints).
    rows: usize,
    /// Project-relative path of the `.replay` file.
    path: []const u8,
    /// The Replay button has been pressed for this card.
    replay_started: bool = false,
};

/// `replays/<UTC timestamp>.replay`, project-relative, from a wall-clock
/// millisecond count. Caller frees.
pub fn replayPath(allocator: Allocator, millis: i64) Allocator.Error![]u8 {
    const secs: u64 = @intCast(@max(0, @divFloor(millis, 1000)));
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = secs };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return std.fmt.allocPrint(allocator, "replays/{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}.replay", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

// ─── Replay ─────────────────────────────────────────────────────────────────

/// A replay run's one-line verdict: `replays/x.replay reproduced: 412 frames,
/// every digest matched`, or the frame it diverged on.
pub fn writeReplayVerdict(writer: *std.Io.Writer, path: []const u8, result: api.ReplayResult) std.Io.Writer.Error!void {
    if (result.reproduced()) {
        try writer.print("{s} reproduced: {d} frames, every digest matched", .{ path, result.frames });
    } else {
        try writer.print("{s} diverged at frame {d} of {d}", .{ path, result.diverged_frame.?, result.frames });
    }
    if (result.played_on.len > 0) try writer.print(" · recorded on zigame {s}, played on {s}", .{ result.recorded_on, result.played_on });
    if (result.project_changed) try writer.writeAll(" · recorded against different project bytes");
    if (result.skipped_inputs > 0) {
        try writer.print(" · {d} input row{s} this build no longer has", .{
            result.skipped_inputs,
            if (result.skipped_inputs == 1) "" else "s",
        });
    }
}

/// The evidence a divergence card folds open: the frame, the two digests that
/// disagreed, and the one command that reproduces it. Every number comes from
/// the `replay` op — nothing here parses console output any more, which is
/// what used to make this card depend on a child process's stdout.
pub fn writeReplayDetail(writer: *std.Io.Writer, path: []const u8, result: api.ReplayResult) std.Io.Writer.Error!void {
    const frame = result.diverged_frame orelse return;
    try writer.print("frame {d}: this run computed {x:0>16}\n", .{ frame, result.diverged_digest orelse 0 });
    try writer.print("           the recording says {x:0>16}\n", .{result.expected_digest orelse 0});
    try writer.print("ran {d} frames; final digest {x:0>16}\n", .{ result.frames, result.final_digest });
    // Another version may well come out differently: that is no bug here.
    if (result.note.len > 0) try writer.print("note: {s}\n", .{result.note});
    if (result.project_changed) {
        try writer.writeAll("note: this replay was recorded against different project bytes; it may not reproduce\n");
    }
    if (result.skipped_inputs > 0) {
        try writer.print("note: {d} recorded input row(s) name something this build does not have\n", .{result.skipped_inputs});
    }
    try writer.print("reproduce with: zigame run . --replay {f} --digest", .{shell_word.ofProject(path, "<replay>")});
}

/// What "Fix it" sends for a divergence: the frame, the file and the two
/// digests, in the shape the error card already speaks.
pub fn writeReplayPrompt(writer: *std.Io.Writer, path: []const u8, result: api.ReplayResult) std.Io.Writer.Error!void {
    try writer.writeAll("Fix this non-deterministic replay:\n```\n");
    try writeReplayDetail(writer, path, result);
    try writer.writeAll("\n```\nFind what the simulation reads that is not part of the recorded state, then make it deterministic.");
}

// ─── The perf line ──────────────────────────────────────────────────────────

/// Frame time, the worst frame and the two costliest systems, in one line.
/// Written into a caller-owned fixed buffer every `perf_interval_frames`
/// frames — never per frame, and never with an allocator.
///
/// The line is **always the whole line**. A narrow pane used to drop the
/// per-system half here, which meant the strip silently said something
/// different depending on how wide the window was; the label ellipsizes
/// instead, so the text is one thing and only its tail is ever missing.
pub fn writePerfLine(buffer: []u8, timings: *const bench.SystemTimings) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    if (timings.frames == 0) {
        writer.writeAll("perf: measuring…") catch {};
        return writer.buffered();
    }
    // "sim" because this is the SIMULATION's frame time (what a game's own
    // code controls), not the editor window's — which the strip shows beside
    // it whenever there is no perf line.
    writer.print("sim {d:.1} ms · worst {d:.1}", .{ timings.frameMs(), timings.worstFrameMs() }) catch return writer.buffered();
    var ranked = topSystems(timings);
    for (ranked[0..]) |entry| {
        const system = entry orelse continue;
        writer.print(" · {s} {d:.2}", .{ system.name(), timings.msPerFrame(system) }) catch return writer.buffered();
    }
    return writer.buffered();
}

/// The two systems costing the most per frame, most expensive first. A system
/// under a microsecond is not named: at that size the number is noise and the
/// line is better spent on the two that matter.
pub fn topSystems(timings: *const bench.SystemTimings) [2]?bench.System {
    var best: [2]?bench.System = @splat(null);
    var best_ms: [2]f64 = @splat(0);
    inline for (@typeInfo(bench.System).@"enum".field_names) |name| {
        const system = @field(bench.System, name);
        const cost = timings.msPerFrame(system);
        if (cost >= 0.001) {
            if (cost > best_ms[0]) {
                best[1] = best[0];
                best_ms[1] = best_ms[0];
                best[0] = system;
                best_ms[0] = cost;
            } else if (cost > best_ms[1]) {
                best[1] = system;
                best_ms[1] = cost;
            }
        }
    }
    return best;
}

/// True when the frame time is over the 60 fps budget — what turns the perf
/// line warm.
pub fn overBudget(timings: *const bench.SystemTimings) bool {
    return overBudgetOf(timings, frame_budget_ms);
}

/// …against the project's own budget (`project.json` `perf.budget_ms`), which
/// is what the editor's strip uses since the perf overlay landed: a 30 Hz game
/// is not "over" at 20 ms.
pub fn overBudgetOf(timings: *const bench.SystemTimings, budget_ms: f64) bool {
    return timings.frames > 0 and timings.frameMs() > budget_ms;
}

// ─── The perf warning card ──────────────────────────────────────────────────

/// **A red budget line, as a chat card**:
/// the system that took the time, the entity behind it where one
/// could be named, **Select** (puts it in the inspector) and **Fix it** (one
/// agent turn carrying all of it). Built once, when the session raised the
/// warning, from `perf.Warning` — which already holds every fact, so nothing
/// here asks the world anything.
pub const PerfWarning = struct {
    /// The session's warning number: what the feed dedupes by.
    seq: u64,
    /// `scripts went over the 16.6 ms budget on 45 of the last 60 frames (…)`.
    headline: []const u8,
    /// `Tower · scripts/slow.lua · 20.0 ms a frame`, or "" when nothing could
    /// be named.
    offender: []const u8,
    /// `scripts`.
    system: []const u8,
    /// What Select selects; null when the warning names no entity.
    entity: ?perf.Entity,
    entity_name: []const u8,
    /// The frame it fired on.
    frame: u64,
    /// Exactly what "Fix it" sends and "Copy" copies.
    prompt: []const u8,
    /// "Fix it" has been pressed for this card.
    fix_requested: bool = false,
};

/// Build the card; every string is copied into `arena`.
pub fn buildPerfWarning(arena: Allocator, warning: *const perf.Warning) Allocator.Error!PerfWarning {
    var headline: std.Io.Writer.Allocating = .init(arena);
    perf.writeHeadline(&headline.writer, warning) catch return error.OutOfMemory;
    var offender: std.Io.Writer.Allocating = .init(arena);
    perf.writeOffender(&offender.writer, warning) catch return error.OutOfMemory;
    var prompt: std.Io.Writer.Allocating = .init(arena);
    writePerfPrompt(&prompt.writer, warning) catch return error.OutOfMemory;
    return .{
        .seq = warning.seq,
        .headline = headline.written(),
        .offender = offender.written(),
        .system = warning.verdict.system.name(),
        .entity = warning.entity,
        .entity_name = try arena.dupe(u8, warning.name()),
        .frame = warning.verdict.frame,
        .prompt = prompt.written(),
    };
}

/// What the agent is asked: the breach, who, where to look, and how to prove
/// the fix — the same three parts as every other Fix it prompt.
pub fn writePerfPrompt(writer: *std.Io.Writer, warning: *const perf.Warning) std.Io.Writer.Error!void {
    try writer.writeAll("The game went over its frame budget:\n```\n");
    try perf.writeHeadline(writer, warning);
    try writer.writeByte('\n');
    if (warning.name().len > 0 or warning.detail().len > 0) {
        try writer.writeAll("slowest: ");
        try perf.writeOffender(writer, warning);
        if (warning.entity) |entity| try writer.print(" (entity {d})", .{entity});
        try writer.writeByte('\n');
    }
    try writer.print("at frame {d}\n```\n", .{warning.verdict.frame});
    try writer.print(
        "Find why {s} costs so much{s}, make it cheaper without changing what the game does, then play and read get_perf until no new warning appears.",
        .{ warning.verdict.system.name(), if (warning.verdict.system == .scripts and warning.detail().len > 0) " (read the script it names)" else "" },
    );
}

// ─── Snapshot names ─────────────────────────────────────────────────────────

/// `snapshot-3` — the name the inline field starts with, so pressing Enter is
/// always a complete action.
pub fn defaultSnapshotName(buffer: []u8, index: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "snapshot-{d}", .{index}) catch "snapshot";
}

test {
    _ = @import("harness_cards_tests.zig");
    _ = @import("perf_card_tests.zig");
}
