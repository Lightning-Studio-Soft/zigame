//! What the harness cards say, driven by hand over `api` results — no dvui, no
//! `Session`, no GPU. Every assertion here is on the exact text a person or the
//! agent reads.
const std = @import("std");
const cards = @import("harness_cards.zig");
const api = @import("../ops/api.zig");
const bench = @import("../harness/bench.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The shape `run_tests` returns for the platformer template's suite, with one
/// case failing and an event tail behind it.
const failing_tail =
    \\[{"frame":58,"seq":41,"kind":"input","entity":null,"name":"","detail":{"action":"jump"}},
    \\ {"frame":60,"seq":42,"kind":"collision_begin","entity":4,"name":"Player","detail":{"other":"Ground"}},
    \\ {"frame":61,"seq":43,"kind":"script_event","entity":4,"name":"Player","detail":{"event":"player:fell"}}]
;

fn failingRun() api.TestRunResult {
    const cases = [_]api.TestCaseResult{
        .{ .name = "the player runs right", .file = "play.lua", .outcome = .passed, .message = "", .frame = 30, .duration_ms = 12, .events_json = "[]" },
        .{ .name = "the player reaches the flag", .file = "play.lua", .outcome = .failed, .message = "should have reached the flag (expected 99.0000 +- 0.5000, got 4.1000)", .frame = 61, .duration_ms = 40, .events_json = failing_tail },
    };
    return .{ .passed = 1, .failed = 1, .skipped = 0, .duration_ms = 1234, .cases = &cases };
}

test "a failing run becomes a card with the frame, the file and the event tail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const card = try cards.buildTestRun(arena, failingRun(), "");
    try expect(!card.ok());
    try expectEqualStrings("1 passed · 1 failed in 1.2 s", card.headline);
    try expectEqual(@as(usize, 1), card.failures.len);

    const failure = card.failures[0];
    try expectEqualStrings("the player reaches the flag", failure.name);
    try expectEqualStrings("play.lua", failure.file);
    try expectEqual(@as(u64, 61), failure.frame);
    // The tail is rendered as rows, newest last, with the detail values.
    try expect(std.mem.indexOf(u8, failure.tail, "collision_begin") != null);
    try expect(std.mem.indexOf(u8, failure.tail, "Player") != null);
    try expect(std.mem.indexOf(u8, failure.tail, "player:fell") != null);
    // ⚠ A frame number must never print as "+61" (signed `{d}` on this master).
    try expect(std.mem.indexOf(u8, failure.tail, "+") == null);
    // Clicking the row selects the entity the tail names.
    try expectEqualStrings("Player", failure.entity_name);
    // Fix it sends the message, the frame and the tail — one bug report.
    try expect(std.mem.indexOf(u8, failure.prompt, "should have reached the flag") != null);
    try expect(std.mem.indexOf(u8, failure.prompt, "at frame 61") != null);
    try expect(std.mem.indexOf(u8, failure.prompt, "player:fell") != null);
}

test "a run that passes flips the same card green" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var card = try cards.buildTestRun(arena, failingRun(), "coin");
    try expectEqualStrings("coin", card.filter);
    try expect(std.mem.indexOf(u8, card.headline, "(filter: coin)") != null);

    const green = api.TestRunResult{ .passed = 5, .failed = 0, .skipped = 0, .duration_ms = 800, .cases = &.{} };
    // Same suite, red before, green now: the reader's card turns, no new one.
    try expect(cards.flipsInPlace(&card, green, "coin"));
    // A different filter passing says nothing about this card.
    try expect(!cards.flipsInPlace(&card, green, ""));
    // Still failing: append, so both runs stay readable.
    try expect(!cards.flipsInPlace(&card, failingRun(), "coin"));
    try cards.markPassed(&card, arena, green);
    // Green already: a second green run is its own card, not a rewrite.
    try expect(!cards.flipsInPlace(&card, green, "coin"));
    try expect(card.ok());
    try expectEqual(@as(usize, 0), card.failures.len);
    try expectEqualStrings("5 passed in 0.8 s (filter: coin)", card.headline);
}

test "the headline says how many tests asked about a picture that nobody looked at" {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const cases = [_]api.TestCaseResult{
        .{ .name = "it looks right", .file = "play.lua", .outcome = .skipped, .message = "nobody looked", .frame = 1, .duration_ms = 1, .events_json = "[]" },
    };
    // Two more were left out by the filter: they have no case.
    try cards.writeHeadline(&writer, .{ .passed = 4, .failed = 0, .skipped = 3, .duration_ms = 1200, .cases = &cases }, "");
    try expectEqualStrings("4 passed · 3 skipped (1 for a picture nobody looked at) in 1.2 s", writer.buffered());
}

test "a run with no tests says so instead of claiming success" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const empty = api.TestRunResult{ .passed = 0, .failed = 0, .skipped = 0, .duration_ms = 3, .cases = &.{} };
    const card = try cards.buildTestRun(arena_state.allocator(), empty, "");
    try expectEqualStrings("no tests found", card.headline);
}

test "more failures than the card shows are counted, not dropped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var storage: [cards.max_failures + 3]api.TestCaseResult = undefined;
    for (&storage) |*case| {
        case.* = .{ .name = "case", .file = "play.lua", .outcome = .failed, .message = "nope", .frame = 1, .duration_ms = 1, .events_json = "[]" };
    }
    const result = api.TestRunResult{ .passed = 0, .failed = storage.len, .skipped = 0, .duration_ms = 10, .cases = &storage };
    const card = try cards.buildTestRun(arena, result, "");
    try expectEqual(cards.max_failures, card.failures.len);
    try expectEqual(@as(u32, 3), card.more);
}

test "the events card reads oldest first with the entity and the detail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const records = [_]api.EventRecord{
        .{ .frame = 3, .seq = 1, .kind = "scene_load", .entity = null, .entity_name = "", .detail_json = "{\"path\":\"scenes/main.json\"}" },
        .{ .frame = 9, .seq = 2, .kind = "collision_begin", .entity = 4, .entity_name = "Player", .detail_json = "{\"other\":\"Ground\"}" },
    };
    const card = try cards.buildEvents(arena_state.allocator(), &records, "collision_begin");
    try expectEqualStrings("collision_begin", card.filter);
    try expectEqual(@as(usize, 2), card.rows.len);
    try expectEqual(@as(u64, 3), card.rows[0].frame);
    try expectEqualStrings("", card.rows[0].entity);
    try expectEqualStrings("Player · 4", card.rows[1].entity);
    try expectEqualStrings("{\"other\":\"Ground\"}", card.rows[1].detail);
}

test "the events card keeps the most recent rows when there are too many" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var records: [cards.max_event_rows + 5]api.EventRecord = undefined;
    for (&records, 0..) |*record, index| {
        record.* = .{ .frame = index, .seq = index, .kind = "input", .entity = null, .entity_name = "", .detail_json = "{}" };
    }
    const card = try cards.buildEvents(arena_state.allocator(), &records, "");
    try expectEqual(cards.max_event_rows, card.rows.len);
    // The five oldest fell off the front, not the newest off the back.
    try expectEqual(@as(u64, 5), card.rows[0].frame);
    try expectEqual(@as(u64, records.len - 1), card.rows[card.rows.len - 1].frame);
}

test "the perf line names the frame, the worst frame and the two costliest systems" {
    var timings: bench.SystemTimings = .{};
    timings.add(.scripts, 1_700_000);
    timings.add(.physics, 900_000);
    timings.add(.audio, 1_000);
    timings.endFrame(3_100_000);
    timings.add(.scripts, 1_700_000);
    timings.add(.physics, 900_000);
    timings.endFrame(20_000_000);

    var buffer: [128]u8 = undefined;
    const line = cards.writePerfLine(&buffer, &timings);
    try expectEqualStrings("sim 11.6 ms · worst 20.0 · scripts 1.70 · physics 0.90", line);
    // The colour follows the MEAN, not one bad frame: 11.6 ms is inside the
    // 60 fps budget even though the worst frame was 20 ms, and a status light
    // that goes red on any single stall is a light nobody reads.
    try expect(!cards.overBudget(&timings));

    // The whole line, at every pane width: a narrow status strip ELLIPSIZES it
    // (the label's own job), so the text never depends on the window size.

    const ranked = cards.topSystems(&timings);
    try expectEqual(bench.System.scripts, ranked[0].?);
    try expectEqual(bench.System.physics, ranked[1].?);
    // `audio` cost a microsecond: real, and not worth one of the two slots.
    try expect(ranked[0].? != .audio and ranked[1].? != .audio);
}

test "the perf line turns warm once the average frame is over the budget" {
    var timings: bench.SystemTimings = .{};
    timings.add(.scripts, 18_000_000);
    timings.endFrame(20_000_000);
    try expect(cards.overBudget(&timings));
    var buffer: [128]u8 = undefined;
    try expectEqualStrings("sim 20.0 ms · worst 20.0 · scripts 18.00", cards.writePerfLine(&buffer, &timings));
}

test "the perf line says nothing has been measured rather than printing zeros" {
    const timings: bench.SystemTimings = .{};
    var buffer: [128]u8 = undefined;
    try expectEqualStrings("perf: measuring…", cards.writePerfLine(&buffer, &timings));
    try expect(!cards.overBudget(&timings));
}

test "a divergence card is built from the replay op's own numbers" {
    const diverged: api.ReplayResult = .{
        .frames = 600,
        .diverged_frame = 412,
        .diverged_digest = 0x0011223344556677,
        .expected_digest = 0x9a3c1f0e77b21d04,
        .final_digest = 0x0011223344556677,
        .digests = &.{},
        .project_changed = true,
        .skipped_inputs = 2,
    };
    try expect(!diverged.reproduced());

    var verdict_buffer: [256]u8 = undefined;
    var verdict = std.Io.Writer.fixed(&verdict_buffer);
    try cards.writeReplayVerdict(&verdict, "replays/x.replay", diverged);
    try expectEqualStrings(
        "replays/x.replay diverged at frame 412 of 600 · recorded against different project bytes · 2 input rows this build no longer has",
        verdict.buffered(),
    );

    var detail_buffer: [768]u8 = undefined;
    var detail = std.Io.Writer.fixed(&detail_buffer);
    try cards.writeReplayDetail(&detail, "replays/x.replay", diverged);
    const detail_text = detail.buffered();
    // Both digests, in full: "it differs" is not evidence, two numbers are.
    try expect(std.mem.indexOf(u8, detail_text, "this run computed 0011223344556677") != null);
    try expect(std.mem.indexOf(u8, detail_text, "the recording says 9a3c1f0e77b21d04") != null);
    try expect(std.mem.indexOf(u8, detail_text, "different project bytes") != null);
    try expect(std.mem.indexOf(u8, detail_text, "--replay replays/x.replay") != null);
    detail = .fixed(&detail_buffer);
    try cards.writeReplayDetail(&detail, "replays/one & two.replay", diverged);
    try expect(std.mem.endsWith(u8, detail.buffered(), "--replay \"replays/one & two.replay\" --digest"));

    var prompt_buffer: [1024]u8 = undefined;
    var prompt = std.Io.Writer.fixed(&prompt_buffer);
    try cards.writeReplayPrompt(&prompt, "replays/x.replay", diverged);
    try expect(std.mem.indexOf(u8, prompt.buffered(), "frame 412") != null);
    try expect(std.mem.indexOf(u8, prompt.buffered(), "make it deterministic") != null);
}

test "a run that reproduced says so in one line and has no detail to fold open" {
    const clean: api.ReplayResult = .{
        .frames = 412,
        .diverged_frame = null,
        .diverged_digest = null,
        .expected_digest = null,
        .final_digest = 0xaabbccddeeff0011,
        .digests = &.{},
        .project_changed = false,
        .skipped_inputs = 0,
    };
    try expect(clean.reproduced());

    var verdict_buffer: [256]u8 = undefined;
    var verdict = std.Io.Writer.fixed(&verdict_buffer);
    try cards.writeReplayVerdict(&verdict, "replays/x.replay", clean);
    try expectEqualStrings("replays/x.replay reproduced: 412 frames, every digest matched", verdict.buffered());

    var detail_buffer: [256]u8 = undefined;
    var detail = std.Io.Writer.fixed(&detail_buffer);
    try cards.writeReplayDetail(&detail, "replays/x.replay", clean);
    try expectEqualStrings("", detail.buffered());
}

test "a recording of another zigame's says who made it and who played it, in the verdict and in what Fix it sends" {
    var elsewhere: api.ReplayResult = .{
        .frames = 600,
        .diverged_frame = null,
        .diverged_digest = null,
        .expected_digest = null,
        .final_digest = 1,
        .digests = &.{},
        .project_changed = false,
        .skipped_inputs = 0,
        .recorded_on = "1.0.0",
        .played_on = "1.1.0",
        .note = "recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: zigame 1.0.0 is not on this computer",
    };
    var buffer: [768]u8 = undefined;
    var verdict = std.Io.Writer.fixed(&buffer);
    try cards.writeReplayVerdict(&verdict, "replays/x.replay", elsewhere);
    try expectEqualStrings("replays/x.replay reproduced: 600 frames, every digest matched · recorded on zigame 1.0.0, played on 1.1.0", verdict.buffered());
    elsewhere.diverged_frame = 3;
    var prompt = std.Io.Writer.fixed(&buffer);
    try cards.writeReplayPrompt(&prompt, "replays/x.replay", elsewhere);
    try expect(std.mem.indexOf(u8, prompt.buffered(), "note: recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: zigame 1.0.0 is not on this computer\n") != null);
}

test "a replay path is a UTC timestamp under replays/" {
    const path = try cards.replayPath(std.testing.allocator, 1_757_000_000_000);
    defer std.testing.allocator.free(path);
    try expect(std.mem.startsWith(u8, path, "replays/"));
    try expect(std.mem.endsWith(u8, path, ".replay"));
    try expectEqual(@as(usize, "replays/20260904-150000.replay".len), path.len);
}

test "the snapshot field opens on a name that is already a complete action" {
    var buffer: [32]u8 = undefined;
    try expectEqualStrings("snapshot-1", cards.defaultSnapshotName(&buffer, 1));
    try expectEqualStrings("snapshot-12", cards.defaultSnapshotName(&buffer, 12));
}
