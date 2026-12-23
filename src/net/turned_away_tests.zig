//! Tests for `turned_away.zig`: how often a host hears of the joiners it
//! turned away.
const std = @import("std");
const turned_away = @import("turned_away.zig");
const Address = @import("transport.zig").Address;

const Told = turned_away.Told;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn ip(text: []const u8, port: u16) !Address {
    return .{ .ip = try .parse(text, port) };
}

test "one address is told once for one answer, from whatever port, and again after a while" {
    var told: Told = .{};
    try expect(told.tells(try ip("203.0.113.7", 4000), 1, 1));
    // A flood: a new socket and a millisecond each.
    for (0..2000) |count| try expect(!told.tells(try ip("203.0.113.7", @intCast(4001 + count)), 1, 2 + count));
    try expect(!told.tells(try ip("203.0.113.7", 4000), 1, turned_away.again_ms));
    // Another answer to the same address is news: its copy was updated.
    try expect(told.tells(try ip("203.0.113.7", 4000), 2, turned_away.again_ms));
    try expect(told.tells(try ip("203.0.113.7", 4000), 1, turned_away.again_ms + turned_away.apart_ms));
}

test "never two within seconds, however many addresses there are" {
    var told: Told = .{};
    var count: usize = 0;
    // 200 addresses a second for a minute.
    for (0..60 * 200) |hello| {
        var bytes: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&bytes, "2001:db8::{x}", .{hello + 1});
        if (told.tells(try ip(text, 4000), 1, 1 + hello * 5)) count += 1;
    }
    try expectEqual(@as(usize, 60_000 / turned_away.apart_ms), count);
}

test "an address stays told for its whole time, however many come after it" {
    var told: Told = .{};
    try expect(told.tells(.{ .hub = 0 }, 1, 1));
    // As many others as can be told of until then.
    var at: u64 = 1 + turned_away.apart_ms;
    var from: u16 = 1;
    while (at < turned_away.again_ms) : (at += turned_away.apart_ms) {
        try expect(told.tells(.{ .hub = from }, 1, at));
        from += 1;
    }
    try expect(!told.tells(.{ .hub = 0 }, 1, turned_away.again_ms));
    try expect(told.tells(.{ .hub = 0 }, 1, 1 + turned_away.again_ms));
}
