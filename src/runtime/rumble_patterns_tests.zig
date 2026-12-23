//! Tests for the named rumble patterns (`runtime/rumble_patterns.zig`).
const std = @import("std");
const patterns = @import("rumble_patterns.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// `rows` (JSON) read into a table: the table and what was wrong.
fn readRows(rows: []const u8) !struct { patterns.Table, ?struct { usize, patterns.Wrong } } {
    const parsed = try std.json.parseFromSlice([]const std.json.Value, allocator, rows, .{});
    defer parsed.deinit();
    var table: patterns.Table = .{};
    const wrong = patterns.read(&table, parsed.value);
    return .{ table, if (wrong) |found| .{ found[0], found[1] } else null };
}

test "every pattern of the engine is short, whole and called by a name" {
    const table: patterns.Table = .{};
    for (&patterns.ready, 0..) |*pattern, index| {
        try expect(patterns.isName(pattern.name));
        try expect(pattern.about.len > 0 and pattern.beats.len >= 1 and pattern.beats.len <= patterns.max_beats);
        const whole = patterns.sum(pattern.beats);
        try expect(whole.seconds > 0 and whole.seconds <= 2);
        try expect(whole.low > 0 or whole.high > 0);
        // It ends in the hand, not in a pause nobody feels.
        const last = pattern.beats[pattern.beats.len - 1];
        try expect(last.low > 0 or last.high > 0);
        try expectEqual(pattern.beats.ptr, table.find(pattern.name).?.ptr);
        for (patterns.ready[0..index]) |*other| try expect(!std.mem.eql(u8, other.name, pattern.name));
    }
    try expectEqual(@as(?[]const patterns.Beat, null), table.find("cannon"));
}

test "a project's pattern is read, and takes the place of the engine's of the same name" {
    const table, const wrong = try readRows(
        \\[{"name":"cannon","beats":[[1,0.6,0.15],[0,0,0.05],[0.4,0.1,0.3,0,1]]},{"name":"hit","beats":[[0.2,0.2,0.1]]}]
    );
    try expect(wrong == null);
    const cannon = table.find("cannon").?;
    try expectEqual(@as(usize, 3), cannon.len);
    try expectEqual(patterns.Beat{ .low = 1, .high = 0.6, .seconds = 0.15 }, cannon[0]);
    try expectEqual(patterns.Beat{ .low = 0.4, .high = 0.1, .seconds = 0.3, .right = 1 }, cannon[2]);
    try expectEqual(@as(f32, 0.2), table.find("hit").?[0].low);
    try expect(table.find("explosion") != null);
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try table.writeNames(&writer);
    try std.testing.expectStringStartsWith(writer.buffered(), "cannon, hit, tap, bump, hurt, ");
}

test "a row that is no pattern is left out, and the first one is named with why" {
    for ([_]struct { []const u8, patterns.Wrong }{
        .{ "[3]", .not_a_row },
        .{ "[{\"beats\":[[1,1,0.1]]}]", .name },
        .{ "[{\"name\":\"0.8\",\"beats\":[[1,1,0.1]]}]", .name },
        .{ "[{\"name\":\"a name\",\"beats\":[[1,1,0.1]]}]", .name },
        .{ "[{\"name\":\"far_too_long_for_a_pattern\",\"beats\":[[1,1,0.1]]}]", .name },
        .{ "[{\"name\":\"cannon\"}]", .no_beats },
        .{ "[{\"name\":\"cannon\",\"beats\":[]}]", .no_beats },
        .{ "[{\"name\":\"cannon\",\"beats\":[[1,1]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[1,1,0.1,1]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[1,1,0]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[1,1,2.5]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[1.5,1,0.1]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[-1,1,0.1]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[\"1\",1,0.1]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[1,1,1e999]]}]", .beat },
        .{ "[{\"name\":\"cannon\",\"beats\":[[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1],[1,1,0.1]]}]", .too_many_beats },
    }) |case| {
        const table, const wrong = try readRows(case[0]);
        errdefer std.debug.print("{s}\n", .{case[0]});
        try expectEqual(@as(usize, 0), wrong.?[0]);
        try expectEqual(case[1], wrong.?[1]);
        try expectEqual(@as(usize, 0), table.slice().len);
        try expect(wrong.?[1].describe().len > 0);
    }
    const table, const wrong = try readRows(
        \\[{"name":"one","beats":[[1,1,0.1]]},{"name":"one","beats":[[1,1,0.2]]},7,{"name":"two","beats":[[1,1,0.1]]}]
    );
    try expectEqual(@as(usize, 1), wrong.?[0]);
    try expectEqual(patterns.Wrong.twice, wrong.?[1]);
    try expectEqual(@as(usize, 2), table.slice().len);
    try expectEqual(@as(f32, 0.1), table.find("one").?[0].seconds);

    var many: std.Io.Writer.Allocating = .init(allocator);
    defer many.deinit();
    try many.writer.writeByte('[');
    for (0..patterns.max_patterns + 1) |index| try many.writer.print("{s}{{\"name\":\"p{d}\",\"beats\":[[1,1,0.1]]}}", .{ if (index == 0) "" else ",", index });
    try many.writer.writeByte(']');
    const full, const last = try readRows(many.written());
    try expectEqual(patterns.Wrong.too_many, last.?[1]);
    try expectEqual(patterns.max_patterns, full.slice().len);
}

const frame: f32 = 1.0 / 60.0;

test "the beats follow each other at their time, each once, and the pattern is over" {
    var player: patterns.Player = .{};
    var out: [patterns.Player.max_playing]patterns.Began = undefined;
    const hands: patterns.Whose = .{ .player = 1 };
    const beats = [_]patterns.Beat{ .{ .low = 1, .seconds = 0.1 }, .{ .seconds = 0.05 }, .{ .high = 0.5, .right = 1, .seconds = 0.2 } };
    player.start(hands, &beats, 0.5);
    var at: [3]usize = undefined;
    var count: usize = 0;
    for (1..60) |index| for (player.step(frame, &out)) |*began| {
        try expectEqual(hands, began.whose);
        at[count] = index;
        count += 1;
        if (count == 2) try expectEqual(patterns.Beat{ .high = 0.25, .right = 0.5, .seconds = 0.2 }, began.beat);
    };
    try expectEqual(@as(usize, 2), count);
    try expectEqual(@as(usize, 6), at[0]);
    try expect(at[1] == 9 or at[1] == 10);
    try expect(!player.isPlaying());
    // One beat alone is all in the call that began it.
    player.start(hands, beats[0..1], 1);
    try expect(!player.isPlaying());
}

test "a new one for the same hands ends the old, and other hands go on" {
    var player: patterns.Player = .{};
    var out: [patterns.Player.max_playing]patterns.Began = undefined;
    const long = [_]patterns.Beat{ .{ .low = 1, .seconds = 0.1 }, .{ .low = 0.5, .seconds = 1 } };
    const short = [_]patterns.Beat{ .{ .low = 1, .seconds = 0.02 }, .{ .low = 0.25, .seconds = 0.02 } };
    player.start(.{ .player = 1 }, &long, 1);
    player.start(.{ .player = 2 }, &long, 1);
    player.start(.{ .player = 1 }, &short, 1);
    var heard: [2]f32 = @splat(0);
    for (0..30) |_| for (player.step(frame, &out)) |*began| {
        heard[began.whose.player - 1] += began.beat.low;
    };
    try expectEqual([2]f32{ 0.25, 0.5 }, heard);
    player.start(.{ .player = 1 }, &long, 1);
    player.stop(.{ .player = 1 });
    try expect(!player.isPlaying());
    // More at once than there is room for: the newest is felt.
    for (0..patterns.Player.max_playing + 2) |index| player.start(.{ .pad = @intCast(index + 1) }, &long, 1);
    try expect(player.isPlaying());
}

test "a slow frame leaves out the beats it took, and the end comes when it should" {
    var player: patterns.Player = .{};
    var out: [patterns.Player.max_playing]patterns.Began = undefined;
    const beats = [_]patterns.Beat{ .{ .low = 1, .seconds = 0.1 }, .{ .low = 0.9, .seconds = 0.1 }, .{ .low = 0.8, .seconds = 0.1 }, .{ .low = 0.7, .seconds = 0.1 } };
    player.start(.{ .player = 1 }, &beats, 1);
    const began = player.step(0.25, &out);
    try expectEqual(@as(usize, 1), began.len);
    try expectEqual(@as(f32, 0.8), began[0].beat.low);
    try expectEqual(@as(usize, 0), player.step(0.04, &out).len);
    try expectEqual(@as(f32, 0.7), player.step(0.02, &out)[0].beat.low);
    try expect(!player.isPlaying());
    player.start(.{ .player = 1 }, &beats, 1);
    try expectEqual(@as(f32, 0.7), player.step(60, &out)[0].beat.low);
    try expect(!player.isPlaying());
}
