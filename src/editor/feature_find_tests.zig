//! The words a person types into the search of "What zigame can do", and the
//! feature they mean.
const std = @import("std");
const features = @import("../project/features.zig");
const feature_find = @import("feature_find.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn keysOf(found: *const feature_find.Found, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (found.slice()) |feature| writer.print("{s} ", .{feature.key}) catch break;
    return writer.buffered();
}

test "feature_find: what people type finds the feature they mean, first or among the first three" {
    const cases = [_]struct { typed: []const u8, key: []const u8 }{
        .{ .typed = "tripo", .key = "tripo" },
        .{ .typed = "photo to model", .key = "tripo" },
        .{ .typed = "blender", .key = "blender" },
        .{ .typed = "music", .key = "sounds" },
        .{ .typed = "multiplayer", .key = "online" },
        .{ .typed = "sound effects", .key = "sounds" },
        .{ .typed = "play with friends online", .key = "online" },
        .{ .typed = "split screen", .key = "same_screen" },
        .{ .typed = "gamepad", .key = "controls" },
        .{ .typed = "undo", .key = "undo" },
        .{ .typed = "trailer", .key = "record" },
        .{ .typed = "browser", .key = "web" },
        .{ .typed = "itch", .key = "itch" },
        .{ .typed = "certificate", .key = "signing" },
        .{ .typed = "ragdoll", .key = "bodies" },
        .{ .typed = "health bar", .key = "screens" },
        .{ .typed = "how do I make it faster", .key = "performance" },
        .{ .typed = "at the same time", .key = "lanes" },
    };
    var wrong: usize = 0;
    for (cases) |case| {
        const found = feature_find.find(features.documented, case.typed);
        const first = found.slice()[0..@min(3, found.count)];
        const there = for (first) |feature| {
            if (std.mem.eql(u8, feature.key, case.key)) break true;
        } else false;
        if (there) continue;
        wrong += 1;
        var buffer: [512]u8 = undefined;
        std.debug.print("\"{s}\" is {s}, and the search says: {s}\n", .{ case.typed, case.key, keysOf(&found, &buffer) });
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "feature_find: of two rows alike, the one with the word as it was typed comes first" {
    // Two copies of one row, so that only the words beside them differ.
    var fast: features.Feature = features.documented[0];
    var faster = fast;
    fast.key = "one";
    fast.also = "fast";
    faster.key = "two";
    faster.also = "faster";
    const list = [_]features.Feature{ fast, faster };
    var buffer: [512]u8 = undefined;
    const found = feature_find.find(&list, "faster");
    try std.testing.expectEqualStrings("two one ", keysOf(&found, &buffer));
    // The word both of them have leaves the list's own order.
    const both = feature_find.find(&list, "fast");
    try std.testing.expectEqualStrings("one two ", keysOf(&both, &buffer));
}

test "feature_find: a word that says little beside others is searched when it is all there is" {
    const cases = [_]struct { typed: []const u8, key: []const u8 }{
        .{ .typed = "fast", .key = "performance" },
        .{ .typed = "once", .key = "lanes" },
        .{ .typed = "make a game", .key = "describe" },
    };
    for (cases) |case| {
        const found = feature_find.find(features.documented, case.typed);
        const there = for (found.slice()) |feature| {
            if (std.mem.eql(u8, feature.key, case.key)) break true;
        } else false;
        if (there) continue;
        var buffer: [512]u8 = undefined;
        std.debug.print("\"{s}\" is {s}, and the search says: {s}\n", .{ case.typed, case.key, keysOf(&found, &buffer) });
        return error.NotFound;
    }
    // Beside another word it is left out: these are the same question.
    var buffers: [2][512]u8 = undefined;
    const asked = feature_find.find(features.documented, "make a trailer of my game");
    const said = feature_find.find(features.documented, "trailer");
    try std.testing.expectEqualStrings(keysOf(&said, &buffers[0]), keysOf(&asked, &buffers[1]));
}

test "feature_find: it answers while the word is being typed, in any case" {
    for ([_][]const u8{ "tr", "tri", "Trip", "TRIPO" }) |typed| {
        const found = feature_find.find(features.documented, typed);
        const there = for (found.slice()) |feature| {
            if (std.mem.eql(u8, feature.key, "tripo")) break true;
        } else false;
        try expect(there);
    }
}

test "feature_find: nothing typed and nothing meant answer nothing" {
    try expectEqual(@as(usize, 0), feature_find.find(features.documented, "").count);
    try expectEqual(@as(usize, 0), feature_find.find(features.documented, "   ").count);
    try expectEqual(@as(usize, 0), feature_find.find(features.documented, "how do I").count);
    try expectEqual(@as(usize, 0), feature_find.find(features.documented, "xyzzyplugh").count);
    // Longer than any query is cut, never read past.
    var long: [400]u8 = @splat(' ');
    @memcpy(long[0..5], "music");
    @memset(long[200..], 'z');
    try expect(feature_find.find(features.documented, &long).count > 0);
}
