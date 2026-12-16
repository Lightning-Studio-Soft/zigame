const std = @import("std");
const entries = @import("entries.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const hash_a = "sha256-" ++ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const hash_b = "sha256-" ++ "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
const commit = "3f2a9c1d00112233445566778899aabbccddeeff";

fn parse(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

test "a packages list reads every usable entry and says why it skipped the rest" {
    var parsed = try parse(
        \\[
        \\  {"name": "kit", "url": "zigame:kit", "rev": "0.1.0", "hash": "
    ++ hash_a ++
        \\"},
        \\  {"name": "enemies", "url": "https://example.com/enemies.git", "rev": "
    ++ commit ++
        \\", "hash": "
    ++ hash_b ++
        \\"},
        \\  {"name": "Bad Name", "url": "x", "rev": "y", "hash": "
    ++ hash_a ++
        \\"},
        \\  {"name": "kit", "url": "zigame:kit", "rev": "0.1.0", "hash": "
    ++ hash_a ++
        \\"},
        \\  {"name": "nohash", "url": "x", "rev": "y"},
        \\  {"name": "flag", "url": "--upload-pack=evil", "rev": "y", "hash": "
    ++ hash_a ++
        \\"},
        \\  7
        \\]
    );
    defer parsed.deinit();
    var list = try entries.read(allocator, parsed.value);
    defer list.deinit();
    try expectEqual(@as(usize, 2), list.entries.len);
    try expectEqualStrings("kit", list.entries[0].name);
    try expect(list.entries[0].isBuiltin());
    try expect(!list.entries[1].isBuiltin());
    try expectEqualStrings(commit, list.find("enemies").?.rev);
    try expect(list.find("nope") == null);
    try expectEqual(@as(usize, 5), list.skipped.len);
    try expectEqual(@as(usize, 2), list.skipped[0].index);
    try expect(std.mem.indexOf(u8, list.skipped[1].why, "second entry") != null);
    try expect(std.mem.indexOf(u8, list.skipped[2].why, "\"hash\"") != null);
    try expect(std.mem.indexOf(u8, list.skipped[3].why, "'-'") != null);
}

test "no packages key, a null and a value that is not a list" {
    var absent = try entries.read(allocator, null);
    defer absent.deinit();
    try expectEqual(@as(usize, 0), absent.entries.len);
    try expectEqual(@as(usize, 0), absent.skipped.len);

    var parsed = try parse("{\"kit\": 1}");
    defer parsed.deinit();
    var wrong = try entries.read(allocator, parsed.value);
    defer wrong.deinit();
    try expectEqual(@as(usize, 1), wrong.skipped.len);
}

test "a written list is sorted by name and reads back as the same entries" {
    const one: entries.Entry = .{ .name = "zeta", .url = "https://example.com/z.git", .rev = commit, .hash = hash_a };
    const two: entries.Entry = .{ .name = "alpha", .url = "C:/My Games/alpha.git", .rev = commit, .hash = hash_b };
    const added = try entries.with(allocator, &.{one}, two);
    defer allocator.free(added);
    try expectEqualStrings("alpha", added[0].name);
    const text = try entries.render(allocator, added);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "alpha").? < std.mem.indexOf(u8, text, "zeta").?);

    var parsed = try parse(text);
    defer parsed.deinit();
    var list = try entries.read(allocator, parsed.value);
    defer list.deinit();
    try expectEqual(@as(usize, 2), list.entries.len);
    try expectEqualStrings("C:/My Games/alpha.git", list.find("alpha").?.url);

    // Replacing keeps one entry per name; removing takes it out.
    const newer: entries.Entry = .{ .name = "zeta", .url = one.url, .rev = "4f2a9c1d00112233445566778899aabbccddeeff", .hash = hash_b };
    const replaced = try entries.with(allocator, added, newer);
    defer allocator.free(replaced);
    try expectEqual(@as(usize, 2), replaced.len);
    try expectEqualStrings(hash_b, replaced[1].hash);
    const removed = try entries.without(allocator, replaced, "alpha");
    defer allocator.free(removed);
    try expectEqual(@as(usize, 1), removed.len);

    const bad: entries.Entry = .{ .name = "x", .url = "-x", .rev = commit, .hash = hash_a };
    try std.testing.expectError(error.InvalidEntry, entries.render(allocator, &.{bad}));
}

test "a commit id is 40 lower-case hex digits" {
    try expect(entries.isCommitId(commit));
    try expect(!entries.isCommitId("3f2a9c1"));
    try expect(!entries.isCommitId("3F2A9C1D00112233445566778899AABBCCDDEEFF"));
    try expect(entries.validUrl("https://example.com/x.git"));
    try expect(!entries.validUrl(" leading"));
    try expect(!entries.validUrl("two\nlines"));
    try expect(!entries.validRev("--output=x"));
}
