const std = @import("std");
const expect = std.testing.expect;
const settings = @import("settings.zig");
const engine_release = @import("../package/engine_release.zig");

test "settings round-trip through JSON" {
    const original = settings.Settings{ .split_ratio = 0.55 };
    const json = try settings.encode(std.testing.allocator, original);
    defer std.testing.allocator.free(json);
    const back = try settings.parse(std.testing.allocator, json);
    try expect(back.split_ratio == original.split_ratio);
}

test "settings ignore unknown fields and clamp the split" {
    const back = try settings.parse(std.testing.allocator, "{\"split_ratio\": 3.0, \"future\": true}");
    try expect(back.split_ratio == 0.9);
}

test "settings reject malformed JSON" {
    try std.testing.expectError(error.SyntaxError, settings.parse(std.testing.allocator, "{nope"));
}

test "the drawer's dragged width round-trips, and an old file or a nonsense one follows the picture" {
    const original = settings.Settings{ .drawer_width = 440 };
    const json = try settings.encode(std.testing.allocator, original);
    defer std.testing.allocator.free(json);
    const back = try settings.parse(std.testing.allocator, json);
    try expect(back.drawer_width.? == 440);
    // A file written before the drawer could be dragged has no such field.
    try expect((try settings.parse(std.testing.allocator, "{\"split_ratio\": 0.4}")).drawer_width == null);
    try expect((try settings.parse(std.testing.allocator, "{\"drawer_width\": null}")).drawer_width == null);
    try expect((try settings.parse(std.testing.allocator, "{\"drawer_width\": -3}")).drawer_width == null);
}

test "ZIGAME_EDITOR_SETTINGS names another file, and an empty or unset one names none" {
    const named = (try settings.overridePath(std.testing.allocator, "C:/scratch/editor.json")).?;
    defer std.testing.allocator.free(named);
    try std.testing.expectEqualStrings("C:/scratch/editor.json", named);
    try expect((try settings.overridePath(std.testing.allocator, "")) == null);
    try expect((try settings.overridePath(std.testing.allocator, null)) == null);
}

test "the agent's compaction window round-trips, Auto (null) included, and an old file gets 300k" {
    const allocator = std.testing.allocator;
    for ([_]?u32{ 200_000, 300_000, 400_000, null }) |window| {
        const json = try settings.encode(allocator, .{ .agent_compact_tokens = window });
        defer allocator.free(json);
        const back = try settings.parse(allocator, json);
        try std.testing.expectEqual(window, back.agent_compact_tokens);
    }
    // Auto is written as an explicit null, so it survives a re-read as Auto.
    const auto_json = try settings.encode(allocator, .{ .agent_compact_tokens = null });
    defer allocator.free(auto_json);
    try expect(std.mem.indexOf(u8, auto_json, "\"agent_compact_tokens\": null") != null);
    // A file written before the setting existed: the default.
    try std.testing.expectEqual(@as(?u32, 300_000), (try settings.parse(allocator, "{\"split_ratio\": 0.4}")).agent_compact_tokens);
    try std.testing.expectEqual(@as(?u32, settings.default_agent_compact_tokens), (try settings.parse(allocator, "{}")).agent_compact_tokens);
}

test "a hand-edited compaction window is clamped into the 100k-1M Claude Code accepts" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(?u32, 100_000), (try settings.parse(allocator, "{\"agent_compact_tokens\": 5}")).agent_compact_tokens);
    try std.testing.expectEqual(@as(?u32, 1_000_000), (try settings.parse(allocator, "{\"agent_compact_tokens\": 5000000}")).agent_compact_tokens);
    // The choices the sheet offers, in its order: 200k, 300k, 400k, Auto.
    try std.testing.expectEqual(@as(usize, 4), settings.agent_compact_choices.len);
    try std.testing.expectEqual(@as(?u32, null), settings.agent_compact_choices[3]);
}

test "the update channel survives a restart, and a word a later zigame writes reads as stable" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const file = try std.fs.path.join(allocator, &.{ buffer[0..length], settings.file_name });
    defer allocator.free(file);
    {
        var store = settings.Store.loadPath(allocator, file);
        defer store.deinit();
        try std.testing.expectEqual(engine_release.Channel.stable, store.current.update_check.channel);
        try expect(engine_release.setChannel(&store.current.update_check, .pre_release));
        store.save();
    }
    {
        // The next start reads it back.
        var store = settings.Store.loadPath(allocator, file);
        defer store.deinit();
        try std.testing.expectEqual(engine_release.Channel.pre_release, store.current.update_check.channel);
    }
    const json = try settings.encode(allocator, .{ .update_check = .{ .channel = .pre_release } });
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"channel\": \"pre-release\"") != null);
    // A word this zigame does not know: stable, and the rest of the file still reads.
    const later = try settings.parse(allocator, "{\"split_ratio\": 0.5, \"update_check\": {\"choice\": \"on\", \"channel\": \"nightly\"}}");
    try std.testing.expectEqual(engine_release.Channel.stable, later.update_check.channel);
    try std.testing.expectEqual(engine_release.Choice.on, later.update_check.choice);
    try expect(later.split_ratio == 0.5);
}
