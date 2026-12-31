//! What `zigame update sign-engines` says of the list it signed.
const std = @import("std");
const update_commands = @import("update_commands.zig");
const commands = @import("commands.zig");
const editor_settings = @import("../editor/settings.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");
const list_publish = @import("../package/package.zig").engine_list_publish;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "update_commands: a program that was replaced is told with what it was and what it is" {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const was: list_publish.Replacement = .{
        .version = "1.0.1",
        .target = .macos_aarch64,
        .was = .{ .url = "https://example.invalid/zigame", .size = 10, .sha256 = "aa11" },
        .is = .{ .url = "https://example.invalid/zigame", .size = 12, .sha256 = "bb22" },
    };
    try expectEqual(commands.exit_ok, try update_commands.writeSignedList(.{ .signed = .{ .path = "out/zigame-engines.json", .expires = 1_800_000_000, .releases = &.{}, .replaced = &.{was}, .empty = &.{} } }, &out));
    try expect(std.mem.indexOf(u8, out.buffered(), "zigame 1.0.1 for macos-aarch64 was replaced: it was 10 bytes, SHA-256 aa11, and is now 12 bytes, SHA-256 bb22\n") != null);
}

test "update_commands: a list that ends past the usual time says until when, and why" {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try expectEqual(commands.exit_ok, try update_commands.writeSignedList(.{ .signed = .{ .path = "out/zigame-engines.json", .expires = 1_800_000_000, .releases = &.{}, .empty = &.{} } }, &out));
    try expect(std.mem.indexOf(u8, out.buffered(), "good for 180 days, with 0 releases:") != null);
    try expect(std.mem.indexOf(u8, out.buffered(), "clock") == null);
    // The date of a clock that was ahead, and of one that was nonsense.
    for ([_]i64{ 1_800_000_000, std.math.maxInt(i64) }, [_][]const u8{ "good until 2027-01-15 08:00 UTC, with 0", "good until 9999-12-31 23:59 UTC" }) |expires, words| {
        out = .fixed(&buffer);
        try expectEqual(commands.exit_ok, try update_commands.writeSignedList(.{ .signed = .{ .path = "out/zigame-engines.json", .expires = expires, .past_usual = true, .releases = &.{}, .empty = &.{} } }, &out));
        try expect(std.mem.indexOf(u8, out.buffered(), words) != null);
        try expect(std.mem.indexOf(u8, out.buffered(), "past the usual 180 days: the list published before was signed by a clock that was ahead") != null);
    }
}

test "update_commands: a channel that is not in the person's file is told, and does not go in after" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const folder = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    const file = try std.fs.path.join(std.testing.allocator, &.{ folder, "editor.json" });
    defer std.testing.allocator.free(file);
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    {
        var store: editor_settings.Store = .loadPath(std.testing.allocator, file);
        defer store.deinit();
        var hung: whole_file_testing.Hung = try .begin(io, file);
        const kept = update_commands.keepChannel(&store, .pre_release, &out);
        hung.end(io);
        try expectEqual(@as(?bool, null), try kept);
        try std.testing.expectEqualStrings("zigame: the channel is still stable: the settings could not be written. Try again in a moment.\n", out.buffered());
    }
    var store: editor_settings.Store = .loadPath(std.testing.allocator, file);
    defer store.deinit();
    try expect(store.current.update_check.channel == .stable);
    _ = out.consumeAll();
    try expectEqual(@as(?bool, true), try update_commands.keepChannel(&store, .pre_release, &out));
    try std.testing.expectEqualStrings("zigame update channel: pre-release (betas and release candidates too)\n", out.buffered());
}
