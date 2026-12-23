//! What `zigame update sign-engines` says of the list it signed.
const std = @import("std");
const update_commands = @import("update_commands.zig");
const commands = @import("commands.zig");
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
