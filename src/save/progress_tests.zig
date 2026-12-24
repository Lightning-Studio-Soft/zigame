//! Tests for `progress.zig`: what a completion records, the bytes a progress
//! file is written as, and what a hand-edited or newer file reads as.
const std = @import("std");
const progress_mod = @import("progress.zig");
const save = @import("save.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a completion keeps the fastest time and the highest score" {
    var progress = progress_mod.Progress{};
    try expect(progress.isEmpty());
    try expect(!progress.completed("scenes/level1.json"));

    const first = progress.recordCompletion("scenes/level1.json", 50.5, 8).?;
    try expect(first.first and first.best_time and first.best_score);
    try expect(progress.completed("scenes/level1.json"));

    // Slower, but a higher score: only the score moves.
    const second = progress.recordCompletion("scenes/level1.json", 61, 10).?;
    try expect(!second.first and !second.best_time and second.best_score);
    const record = progress.level("scenes/level1.json").?;
    try expectEqual(@as(?f64, 50.5), record.best_time);
    try expectEqual(@as(?f64, 10), record.best_score);

    // A level with no score variable records only its time.
    _ = progress.recordCompletion("scenes/level2.json", 30, null).?;
    try expectEqual(@as(?f64, null), progress.level("scenes/level2.json").?.best_score);
    try expect(progress.recordCompletion("", 1, null) == null);
}

test "a render scale is kept as the player chose it, and one no scene can be drawn at is skipped" {
    var progress = progress_mod.Progress{ .render_scale = 0.7 };
    try std.testing.expect(!progress.isEmpty());
    const text = try progress_mod.write(allocator, &progress);
    defer allocator.free(text);
    try std.testing.expectEqual(@as(?f32, 0.7), (try progress_mod.parse(allocator, text)).render_scale);
    for ([_][]const u8{ "0", "3", "-1", "\"half\"", "null", "1e99" }) |slip| {
        const edited = try std.fmt.allocPrint(allocator, "{{\"zigame_progress\":1,\"settings\":{{\"render_scale\":{s}}}}}", .{slip});
        defer allocator.free(edited);
        try std.testing.expectEqual(@as(?f32, null), (try progress_mod.parse(allocator, edited)).render_scale);
    }
}

test "a frame rate is kept as the player chose it, none included, and one nothing can hold is skipped" {
    for ([_]f32{ 0, 60, 144 }) |rate| {
        var progress = progress_mod.Progress{ .frame_rate = rate };
        try std.testing.expect(!progress.isEmpty());
        const text = try progress_mod.write(allocator, &progress);
        defer allocator.free(text);
        try std.testing.expectEqual(@as(?f32, rate), (try progress_mod.parse(allocator, text)).frame_rate);
    }
    for ([_][]const u8{ "5", "1000", "-60", "\"60\"", "null", "1e99" }) |slip| {
        const edited = try std.fmt.allocPrint(allocator, "{{\"zigame_progress\":1,\"settings\":{{\"frame_rate\":{s}}}}}", .{slip});
        defer allocator.free(edited);
        try std.testing.expectEqual(@as(?f32, null), (try progress_mod.parse(allocator, edited)).frame_rate);
    }
}

test "a volume is a share of the mix, clamped, and 1 until the player moves it" {
    var progress = progress_mod.Progress{};
    try expectEqual(@as(f32, 1), progress.volume("music"));
    try expect(!progress.hasVolume("music"));
    try expect(progress.setVolume("music", 0.4));
    try expect(progress.setVolume("master", 7));
    try expectEqual(@as(f32, 0.4), progress.volume("music"));
    try expectEqual(@as(f32, 1), progress.volume("master"));
    try expect(progress.setVolume("music", -2));
    try expectEqual(@as(f32, 0), progress.volume("music"));
    try expect(!progress.setVolume("", 0.5));
    try expect(!progress.setVolume("a-bus-name-far-too-long", 0.5));
}

test "the same progress writes the same bytes, sorted, and reads back" {
    var progress = progress_mod.Progress{};
    _ = progress.recordCompletion("scenes/level2.json", 30.25, null);
    _ = progress.recordCompletion("scenes/level1.json", 41.5, 12);
    _ = progress.setVolume("sfx", 0.5);
    _ = progress.setVolume("music", 0.25);
    progress.fullscreen = true;

    const text = try progress_mod.write(allocator, &progress);
    defer allocator.free(text);
    try expectEqualStrings(
        \\{
        \\  "zigame_progress": 1,
        \\  "levels": [
        \\    {
        \\      "scene": "scenes/level1.json",
        \\      "completed": true,
        \\      "best_time": 41.5,
        \\      "best_score": 12
        \\    },
        \\    {
        \\      "scene": "scenes/level2.json",
        \\      "completed": true,
        \\      "best_time": 30.25
        \\    }
        \\  ],
        \\  "settings": {
        \\    "volume": {
        \\      "music": 0.25,
        \\      "sfx": 0.5
        \\    },
        \\    "fullscreen": true
        \\  }
        \\}
        \\
    , text);

    const back = try progress_mod.parse(allocator, text);
    const again = try progress_mod.write(allocator, &back);
    defer allocator.free(again);
    try expectEqualStrings(text, again);
    try expectEqual(@as(?bool, true), back.fullscreen);
    try expectEqual(@as(f32, 0.25), back.volume("music"));
}

test "a hand edit's slips are skipped, and a newer or foreign file is refused by name" {
    const edited =
        \\{"zigame_progress": 1, "future_key": 3,
        \\ "levels": [{"scene": "scenes/a.json", "completed": true, "best_time": "fast"},
        \\            {"completed": true}, 7,
        \\            {"scene": "scenes/b.json", "best_time": -4, "best_score": 3}],
        \\ "settings": {"volume": {"music": "loud", "sfx": 0.5}, "fullscreen": "yes"}}
    ;
    const read = try progress_mod.parse(allocator, edited);
    try expectEqual(@as(usize, 2), read.records().len);
    try expect(read.completed("scenes/a.json"));
    try expectEqual(@as(?f64, null), read.level("scenes/a.json").?.best_time);
    try expect(!read.completed("scenes/b.json"));
    try expectEqual(@as(?f64, null), read.level("scenes/b.json").?.best_time);
    try expectEqual(@as(?f64, 3), read.level("scenes/b.json").?.best_score);
    try expect(!read.hasVolume("music"));
    try expectEqual(@as(f32, 0.5), read.volume("sfx"));
    try expectEqual(@as(?bool, null), read.fullscreen);

    try std.testing.expectError(error.UnsupportedVersion, progress_mod.parse(allocator, "{\"zigame_progress\": 2}"));
    try std.testing.expectError(error.NotProgress, progress_mod.parse(allocator, "{\"zigame_save\": 1}"));
    try std.testing.expectError(error.NotProgress, progress_mod.parse(allocator, "[1, 2]"));
    try std.testing.expectError(error.NotProgress, progress_mod.parse(allocator, "not json"));
}

test "the progress file is never a save slot" {
    // It sits in `saves/` beside the slots, under the one name no slot may
    // have, so the slot picker never lists it and no save overwrites it.
    try expect(!save.slotIsValid(progress_mod.reserved_slot));
    try expect(save.slotFromFileName(progress_mod.file_name) == null);
    try expect(save.slotIsValid("quick"));
}

test "a level's time reads m:ss, then h:mm:ss" {
    var buffer: [32]u8 = undefined;
    try expectEqualStrings("0:41", progress_mod.formatTime(&buffer, 41.9));
    try expectEqualStrings("12:05", progress_mod.formatTime(&buffer, 725));
    try expectEqualStrings("1:00:01", progress_mod.formatTime(&buffer, 3601));
    try expectEqualStrings("0:00", progress_mod.formatTime(&buffer, -3));
    try expectEqualStrings("0:00", progress_mod.formatTime(&buffer, std.math.nan(f64)));
}

test "adversarial-b3: progress.parse refuses inputs larger than max_bytes at the door" {
    const oversized = try allocator.alloc(u8, progress_mod.max_bytes + 64);
    defer allocator.free(oversized);
    @memset(oversized, ' ');
    const prefix = "{\"zigame_progress\":1}";
    @memcpy(oversized[0..prefix.len], prefix);
    try std.testing.expectError(error.NotProgress, progress_mod.parse(allocator, oversized));
}

test "what the player wants of things that move is in their file once they have said it" {
    var progress = progress_mod.Progress{};
    try expect(progress.isEmpty());
    progress.still = false;
    try expect(!progress.isEmpty());
    const text = try progress_mod.write(allocator, &progress);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"still\": false") != null);
    try expectEqual(@as(?bool, false), (try progress_mod.parse(allocator, text)).still);
    // One a hand has spoiled is one that was never said.
    const spoiled = try progress_mod.parse(allocator, "{\"zigame_progress\": 1, \"settings\": {\"still\": \"yes\", \"fullscreen\": true}}");
    try expectEqual(@as(?bool, null), spoiled.still);
    try expectEqual(@as(?bool, true), spoiled.fullscreen);
}

test "the language a player chose is in their file, and one that is no language was never chosen" {
    var progress = progress_mod.Progress{};
    progress.language = .of("zh-Hans");
    try expect(!progress.isEmpty());
    const text = try progress_mod.write(allocator, &progress);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"language\": \"zh-Hans\"") != null);
    try std.testing.expectEqualStrings("zh-Hans", (try progress_mod.parse(allocator, text)).language.?.get());
    for ([_][]const u8{ "\"../../secret\"", "7", "\"\"", "null" }) |wrong| {
        const spoiled = try std.fmt.allocPrint(allocator, "{{\"zigame_progress\": 1, \"settings\": {{\"language\": {s}, \"still\": true}}}}", .{wrong});
        defer allocator.free(spoiled);
        const read = try progress_mod.parse(allocator, spoiled);
        try expect(read.language == null);
        try expectEqual(@as(?bool, true), read.still);
    }
}

test "where the player put a game's windows is a part of their file, and nothing is written of none" {
    var progress = progress_mod.Progress{};
    const before = try progress_mod.write(allocator, &progress);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "windows") == null);
    try expect(progress.windows.put("bag", "Bag", .{ .offset = .{ 120, -40 }, .size = .{ 500, 600 }, .is_locked = true }));
    // A file with nothing else in it is not an empty one.
    try expect(!progress.isEmpty());
    const text = try progress_mod.write(allocator, &progress);
    defer allocator.free(text);
    const again = try progress_mod.parse(allocator, text);
    try expectEqual(progress.windows.get("bag", "Bag").?, again.windows.get("bag", "Bag").?);
    // One that is written wrong costs the player nothing else.
    const odd = try progress_mod.parse(allocator, "{\"zigame_progress\":1,\"windows\":{\"bag\":3},\"settings\":{\"volume\":{\"music\":0.5}}}");
    try expect(odd.windows.isEmpty());
    try expectEqual(@as(f32, 0.5), odd.volume("music"));
}
