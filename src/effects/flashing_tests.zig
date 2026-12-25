//! What a player who cannot bear flashes is spared, and what stays.
const std = @import("std");
const flashing = @import("flashing.zig");
const effects = @import("effects.zig");

const testing = std.testing;

test "effects: with all of the flash nothing of a light is changed, and a number that is none is all of it" {
    for ([_]f32{ 1, 3, std.math.nan(f32), std.math.inf(f32) }) |flash| {
        for ([_]f32{ 0.05, 1, 9 }) |seconds| try testing.expectEqual(@as(f32, 1), flashing.lightShare(seconds, 0.3, flash));
        try testing.expectEqual(@as(f32, 0.123), flashing.calmed(0.123, flash));
    }
}

test "effects: a light that stays on for some seconds is no flash" {
    for ([_]f32{ 0, 0.4, -2 }) |flash| {
        try testing.expectEqual(@as(f32, 1), flashing.lightShare(3, 0.5, flash));
        try testing.expect(flashing.lightShare(0.05, 0.5, flash) < 0.41);
        // It starts from nothing and ends in it.
        try testing.expectEqual(flashing.shareOf(flash), flashing.lightShare(1, 0, flash));
        try testing.expectEqual(flashing.shareOf(flash), flashing.lightShare(1, 1, flash));
    }
}

test "effects: which parts of the ready set are a flash" {
    var library = effects.library.Library.init(testing.allocator, "");
    defer library.deinit();
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "explosion", "flash", true },
        .{ "fuel_blast", "flash", true },
        .{ "nova", "flash", true },
        .{ "starburst", "flash", true },
        // It goes on for as long as the fireball flies.
        .{ "fireball", "heart", false },
        .{ "explosion", "sparks", false },
        // As small as the muzzle it comes from.
        .{ "muzzle", "flash", false },
    }) |row| {
        const definition = library.getQuietly(row[0]).?.definition;
        const from = for (definition.emitters) |*one| {
            if (std.mem.eql(u8, one.name.slice(), row[1])) break one;
        } else return error.NoSuchPart;
        errdefer std.debug.print("{s} {s}\n", .{ row[0], row[1] });
        try testing.expectEqual(row[2], flashing.isFlash(from));
    }
}
