//! What one turn cost and used, from the numbers the CLIs really print. The
//! lines below are captures (`stream_tests.zig` and
//! `fixtures/codex_*.jsonl` hold the same ones) — only the running totals of
//! the second Claude turn are made up, because no probe has run two paid turns
//! in one session.
const std = @import("std");
const api = @import("api.zig");
const turn_usage = @import("turn_usage.zig");
const stream = @import("stream.zig");
const codex = @import("codex.zig");

const Meter = turn_usage.Meter;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

fn expectCost(expected: ?f64, actual: ?f64) !void {
    if (expected == null or actual == null) return expectEqual(expected, actual);
    try std.testing.expectApproxEqAbs(expected.?, actual.?, 1e-9);
}

test "a fresh conversation's turns cost the steps of the running total" {
    var meter = Meter.fresh();
    // The captured first turn's `total_cost_usd`.
    try expectCost(0.2808075, meter.observe(0.2808075));
    // A second turn in the same process: the total ran on to 0.35.
    try expectCost(0.35 - 0.2808075, meter.observe(0.35));
    // A turn that cost nothing leaves the total where it was.
    try expectCost(0, meter.observe(0.35));
}

test "a resumed conversation measures from the total it had reached, and an unknown one says nothing" {
    // The saved total: the first result after a resume already carries it.
    var known = Meter.resumed(1.25);
    try expectCost(0.05, known.observe(1.30));

    // A state file that never kept the total: the first turn's cost is not
    // knowable, the second one is.
    var unknown = Meter.resumed(null);
    try expectCost(null, unknown.observe(1.30));
    try expectCost(0.02, unknown.observe(1.32));
}

test "a zeroed crash result is no information, and a reset total starts over" {
    var meter = Meter.fresh();
    _ = meter.observe(0.40);
    // "Crash/startup-error results may carry zeroed values."
    try expectCost(null, meter.observe(0));
    // …and the next real result still measures from 0.40.
    try expectCost(0.10, meter.observe(0.50));
    // A `/clear` resets the running total: the turn cost what the new one says.
    try expectCost(0.03, meter.observe(0.03));
    // An interrupted first turn in a fresh conversation reports 0 (captured):
    // that is what the CLI said it cost.
    var interrupted = Meter.fresh();
    try expectCost(0, interrupted.observe(0));
    // Nonsense is never a cost.
    try expectCost(null, interrupted.observe(-1));
    try expectCost(null, interrupted.observe(std.math.nan(f64)));
}

/// The one result event `line` yields through `parse`.
fn onlyResult(events: []const api.Event) !@FieldType(api.Event, "result") {
    for (events) |event| {
        if (event == .result) return event.result;
    }
    return error.NoResult;
}

test "captured: Claude Code's result carries the running total and the turn's main-loop tokens" {
    var events: std.ArrayList(api.Event) = .empty;
    defer {
        for (events.items) |event| stream.freeEvent(allocator, event);
        events.deinit(allocator);
    }
    // Verbatim from the 2026-09-02 probe.
    try stream.parseLine(allocator,
        \\{"type":"result","subtype":"success","is_error":false,"result":"3","num_turns":3,"total_cost_usd":0.2808075,"duration_ms":6729,"duration_api_ms":5544,"stop_reason":"end_turn","session_id":"b8ac497a","usage":{"input_tokens":115,"cache_creation_input_tokens":2048,"cache_read_input_tokens":30000,"output_tokens":124},"modelUsage":{},"permission_denials":[],"terminal_reason":"completed"}
    , &events);
    const result = try onlyResult(events.items);
    try std.testing.expectApproxEqAbs(0.2808075, result.cost_usd, 1e-12);
    try expectEqual(@as(u64, 6729), result.duration_ms);
    const usage = result.usage orelse return error.NoUsage;
    try expectEqual(@as(u64, 115 + 2048 + 30000), usage.input_tokens);
    try expectEqual(@as(u64, 30000), usage.cached_input_tokens);
    try expectEqual(@as(u64, 124), usage.output_tokens);
    // The parser never claims to know what the turn cost: that needs the
    // conversation's previous total, which only the session has.
    try expectEqual(@as(?f64, null), result.turn_cost_usd);
}

test "a Claude result with no usage block reports no tokens rather than zero" {
    var events: std.ArrayList(api.Event) = .empty;
    defer {
        for (events.items) |event| stream.freeEvent(allocator, event);
        events.deinit(allocator);
    }
    try stream.parseLine(allocator,
        \\{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":1,"session_id":"s","duration_ms":1,"total_cost_usd":0}
    , &events);
    try expectEqual(@as(?api.Usage, null), (try onlyResult(events.items)).usage);
}

/// Every line of a captured Codex turn through the parser.
fn parseCodexFixture(bytes: []const u8, events: *std.ArrayList(api.Event)) !void {
    var progress: codex.TextProgress = .{};
    defer progress.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \r\t").len == 0) continue;
        try codex.parseLine(allocator, line, &progress, allocator, 1234, "thread", events);
    }
}

test "captured: a Codex turn reports its tokens and no money" {
    var events: std.ArrayList(api.Event) = .empty;
    defer {
        for (events.items) |event| stream.freeEvent(allocator, event);
        events.deinit(allocator);
    }
    try parseCodexFixture(@embedFile("fixtures/codex_turn.jsonl"), &events);
    const result = try onlyResult(events.items);
    try expectEqual(@as(f64, 0), result.cost_usd);
    const usage = result.usage orelse return error.NoUsage;
    try expectEqual(@as(u64, 14719), usage.input_tokens);
    try expectEqual(@as(u64, 11136), usage.cached_input_tokens);
    try expectEqual(@as(u64, 5), usage.output_tokens);
    try expectEqual(@as(u64, 14724), usage.total());
}

test "captured: a resumed Codex turn re-sends the whole context, which its own tokens show" {
    var events: std.ArrayList(api.Event) = .empty;
    defer {
        for (events.items) |event| stream.freeEvent(allocator, event);
        events.deinit(allocator);
    }
    try parseCodexFixture(@embedFile("fixtures/codex_resume.jsonl"), &events);
    const usage = (try onlyResult(events.items)).usage orelse return error.NoUsage;
    try expectEqual(@as(u64, 29455), usage.input_tokens);
    try expectEqual(@as(u64, 25728), usage.cached_input_tokens);
    try expectEqual(@as(u64, 10), usage.output_tokens);
}

test "captured: a Gemini turn counts its thinking as output, and the cached part of its input" {
    const fixture = @embedFile("fixtures/gemini_plain.jsonl");
    const last = fixture[(std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, fixture, "\n"), '\n') orelse return error.OneLine) + 1 ..];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), last, .{});
    const reported = root.object.get("result").?.object.get("usage").?.object;
    const usage = turn_usage.readUsage(reported, turn_usage.gemini_fields) orelse return error.NoUsage;
    try expectEqual(@as(u64, 120), usage.input_tokens);
    try expectEqual(@as(u64, 100), usage.cached_input_tokens);
    // 8 words and 3 thoughts.
    try expectEqual(@as(u64, 11), usage.output_tokens);
}

test "captured: an Antigravity turn's input is what was sent, cached or not, and its thinking is in the output already" {
    const fixture = @embedFile("fixtures/antigravity_run.jsonl");
    const last = fixture[(std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, fixture, "\n"), '\n') orelse return error.OneLine) + 1 ..];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), last, .{});
    const reported = root.object.get("result").?.object.get("usage").?.object;
    const usage = turn_usage.readUsage(reported, turn_usage.antigravity_fields) orelse return error.NoUsage;
    try expectEqual(@as(u64, 2400), usage.input_tokens);
    try expectEqual(@as(u64, 400), usage.cached_input_tokens);
    try expectEqual(@as(u64, 70), usage.output_tokens);
    // The program's own sum of the same turn.
    try expectEqual(@as(i64, @intCast(usage.total())), reported.get("totalTokens").?.integer);
}

test "what two prompts of one turn used is their sum, and one that was not counted adds nothing" {
    const one: api.Usage = .{ .input_tokens = 10, .cached_input_tokens = 4, .output_tokens = 3 };
    const both: api.Usage = .{ .input_tokens = 20, .cached_input_tokens = 8, .output_tokens = 6 };
    try expectEqual(@as(?api.Usage, both), turn_usage.together(one, one));
    try expectEqual(@as(?api.Usage, one), turn_usage.together(null, one));
    try expectEqual(@as(?api.Usage, one), turn_usage.together(one, null));
    try expectEqual(@as(?api.Usage, null), turn_usage.together(null, null));
}

test "readUsage reports nothing for a block that names none of the fields" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"tokens\":5}", .{});
    try expectEqual(@as(?api.Usage, null), turn_usage.readUsage(root.object, turn_usage.codex_fields));
}
