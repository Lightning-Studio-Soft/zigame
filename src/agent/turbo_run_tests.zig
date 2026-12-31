//! Turbo mode as a session holds it (`turbo_run.zig`): a run starts with a
//! message, every answer is logged and noted for the chat, a prompt between
//! runs is refused, and the end writes the summary line — in a folder of the
//! test's own, on a clock of the test's own.
const std = @import("std");
const builtin = @import("builtin");
const turbo = @import("turbo.zig");
const turbo_run = @import("turbo_run.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

var fake_now: i64 = 1_796_912_102_000;

fn fakeClock(_: std.Io) i64 {
    return fake_now;
}

const night =
    \\{ "version": 1, "projects": ["*"], "allow": ["fetch_asset"], "code_as_you": [],
    \\  "max_minutes": 10, "max_cost_usd": 2, "max_turns": 3 }
;

test "a Turbo run: started by a message, every answer logged and noted, refused between runs, summed up at its end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];

    var loaded = try turbo.parse(allocator, "night", night, false);
    errdefer loaded.deinit(allocator);
    const mode = try turbo_run.Mode.create(allocator, io, loaded.policy, "/home/me/games/bounce", "claude", true, try allocator.dupe(u8, dir));
    defer mode.destroy();
    mode.clock = fakeClock;
    fake_now = 1_796_912_102_000;

    var buffer: [512]u8 = undefined;
    // Before any run: refused, and a question is still "decide".
    try expectEqual(turbo.Answer.refuse, mode.answer("mcp__zigame__fetch_asset", "{}", null, &buffer).answer);
    try expectEqual(turbo.Answer.decide, mode.answer("AskUserQuestion", "{}", null, &buffer).answer);

    mode.begin("skip every prompt is off for the run");
    try expect(mode.isRunning());
    try expectEqualStrings("20261210-141502-bounce", mode.runId());
    try expectEqual(turbo.Answer.allow, mode.answer("mcp__zigame__fetch_asset", "{\"url\":\"https://example.com/a.glb\"}", null, &buffer).answer);
    try expectEqual(turbo.Answer.allow, mode.answer("mcp__zigame__fetch_asset", "{\"url\":\"https://example.com/b.glb\"}", null, &buffer).answer);
    const refused = mode.answer("Bash", "{\"command\":\"rm -rf build\"}", null, &buffer);
    try expectEqual(turbo.Answer.refuse, refused.answer);
    try expect(std.mem.indexOf(u8, refused.message, "does not allow Bash") != null);
    try expectEqual(turbo.Answer.decide, mode.answer("AskUserQuestion", "{\"questions\":[]}", null, &buffer).answer);

    // The chat hears of the allowed tool once, and of every refusal and decision.
    const notes = try mode.takeNotes(allocator);
    defer turbo_run.freeNotes(allocator, notes);
    try expectEqual(@as(usize, 5), notes.len);
    try expectEqualStrings("fetch_asset", notes[0].tool);
    try expectEqual(turbo.Answer.decide, notes[1].answer);
    try expectEqual(turbo.Answer.allow, notes[2].answer);
    try expectEqualStrings("Bash", notes[3].tool);
    try expectEqualStrings("default: refused", notes[3].rule);
    try expectEqual(turbo.Answer.decide, notes[4].answer);
    const again = try mode.takeNotes(allocator);
    defer turbo_run.freeNotes(allocator, again);
    try expectEqual(@as(usize, 0), again.len);

    // A turn cut off at its step limit carries on; time runs out after it.
    fake_now += 60_000;
    try expect(mode.afterTurn(.{ .ok = false, .turn_limit = true, .cost_usd = 0.5 }).? == .go_on);
    try expectEqual(@as(?turbo.End, null), mode.overLimit());
    fake_now += 10 * 60_000;
    try expectEqual(turbo.End.time, mode.overLimit().?);
    const ended = mode.finish(.time).?;
    try expectEqual(@as(u32, 1), ended.turns);
    try expect(!mode.isRunning());
    try expectEqual(turbo.End.time, mode.status().last_end.?);
    try expectEqual(@as(?turbo.Run, null), mode.finish(.done));

    // A turn still finishing after its run ended changes nothing more.
    const late = mode.answer("mcp__zigame__fetch_asset", "{}", null, &buffer);
    try expectEqual(turbo.Answer.refuse, late.answer);
    try expect(std.mem.indexOf(u8, late.message, "has ended (time limit)") != null);
    try expectEqual(@as(?turbo.Next, null), mode.afterTurn(.{ .ok = true }));

    // The log: start, five answers in the run (the two before it are logged
    // nowhere: there was no file yet), the end, and two after.
    var name_buffer: [128]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}.jsonl", .{mode.runId()});
    const written = try tmp.dir.readFileAlloc(io, name, allocator, .limited(1 << 20));
    defer allocator.free(written);
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, written, "\n"), '\n');
    var saw_end = false;
    while (lines.next()) |line| : (count += 1) {
        if (std.mem.indexOf(u8, line, "\"reason\":\"time\"") != null) saw_end = true;
    }
    try expect(saw_end);
    try expectEqual(@as(usize, 1 + 4 + 1 + 1), count);
    try expect(std.mem.indexOf(u8, written, "\"rule\":\"no run: refused\"") != null);
    try expect(!mode.logFailed());
}

test "a run with nowhere to log still runs, and a log that cannot be written is said once" {
    // A folder under a file, anywhere; on Linux also one under /proc, where
    // `mkdir` says "no such file" though the parent is there: std's
    // createDirPath went round forever on it, inside `begin`, on the
    // editor's frame thread (turbo.makeFolders).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a-file", .data = "" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    const under_file = try std.fs.path.join(allocator, &.{ root, "a-file", "zigame-turbo" });
    defer allocator.free(under_file);
    const dirs = [_][]const u8{ under_file, "/proc/nope/zigame-turbo" };
    const count: usize = if (builtin.os.tag == .linux) 2 else 1;
    for (dirs[0..count]) |logs_dir| {
        var loaded = try turbo.parse(allocator, "night", night, false);
        errdefer loaded.deinit(allocator);
        const mode = try turbo_run.Mode.create(allocator, io, loaded.policy, "/g", "codex", false, try allocator.dupe(u8, logs_dir));
        defer mode.destroy();
        mode.clock = fakeClock;
        mode.begin("");
        var buffer: [512]u8 = undefined;
        try expectEqual(turbo.Answer.allow, mode.answer("zigame__fetch_asset", "{}", null, &buffer).answer);
        try expect(mode.logFailed());
        try expectEqual(turbo.End.done, mode.afterTurn(.{ .ok = true, .tokens = 5 }).?.end);
    }
}

test "tokens the lanes' Codex sessions spent count toward the run's limit, and only during a run" {
    var loaded = try turbo.parse(allocator, "tokens",
        \\{ "version": 1, "projects": ["*"], "allow": [], "code_as_you": [],
        \\  "max_minutes": 10, "max_tokens": 1000, "max_turns": 3 }
    , false);
    errdefer loaded.deinit(allocator);
    const mode = try turbo_run.Mode.create(allocator, io, loaded.policy, "/home/me/games/bounce", "codex", false, null);
    defer mode.destroy();
    mode.clock = fakeClock;
    fake_now = 1_796_912_102_000;

    mode.addTokens(5000); // between runs: nothing to count toward
    mode.begin("");
    try expect(mode.overLimit() == null);
    mode.addTokens(600);
    try expect(mode.overLimit() == null);
    mode.addTokens(400);
    try expectEqual(turbo.End.tokens, mode.overLimit().?);
    try expectEqual(@as(u64, 1000), mode.lastRun().tokens);
}

test "a Turbo run on a CLI that reports no money: a money limit never ends it, the turns do" {
    fake_now = 1_796_912_102_000;
    // Money alone, as a person may write it: the time and the turns are zigame's own.
    var loaded = try turbo.parse(allocator, "money", "{ \"version\": 1, \"projects\": [\"*\"], \"max_cost_usd\": 1 }", false);
    errdefer loaded.deinit(allocator);
    const mode = try turbo_run.Mode.create(allocator, io, loaded.policy, "/home/me/games/bounce", "codex", false, null);
    defer mode.destroy();
    mode.clock = fakeClock;
    mode.begin("");
    // Fifty million tokens a turn: far past one dollar at any price, and it goes on.
    var turns: u32 = 1;
    while (mode.afterTurn(.{ .ok = false, .turn_limit = true, .cost_usd = 0, .tokens = 50_000_000 }).? == .go_on) turns += 1;
    try expectEqual(turbo.default_turns, turns);
    try expectEqual(turbo.End.turns, mode.status().last_end.?);
    try expectEqual(@as(u64, 1_000_000_000), mode.lastRun().tokens);
    try expectEqual(@as(f64, 0), mode.lastRun().cost_usd);
}
