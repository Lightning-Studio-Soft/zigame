const std = @import("std");
const strings = @import("strings.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a line names a key only when it starts with @" {
    try expect(strings.isKey("@play"));
    try expect(!strings.isKey("@"));
    try expect(!strings.isKey("Play"));
    try expect(!strings.isKey(""));
    try expectEqualStrings("play", strings.keyOf("@play").?);
    try expect(strings.keyOf("Play") == null);
}

test "a table resolves a key, and leaves a miss visible" {
    var table = strings.empty(allocator);
    defer table.deinit();
    try table.set("play", "Play");
    try table.set("quit", "Quit");
    try expectEqualStrings("Play", table.resolve("@play"));
    try expectEqualStrings("Quit", table.resolve("@quit"));
    // A key nothing answers is drawn AS WRITTEN, so the miss shows on screen
    // as well as in `zigame check`.
    try expectEqualStrings("@missing", table.resolve("@missing"));
    // A plain line is itself.
    try expectEqualStrings("Coins: {coins}", table.resolve("Coins: {coins}"));
}

test "setting an existing key replaces it, and the table stays sorted" {
    var table = strings.empty(allocator);
    defer table.deinit();
    try table.set("quit", "Quit");
    try table.set("play", "Play");
    try table.set("play", "Start");
    try expectEqual(@as(usize, 2), table.rows().len);
    try expectEqualStrings("play", table.rows()[0].key);
    try expectEqualStrings("Start", table.rows()[0].value);
    try expect(table.remove("play"));
    try expect(!table.remove("play"));
    try expectEqual(@as(usize, 1), table.rows().len);
}

test "the file round-trips, sorted, with one trailing newline" {
    var table = try strings.fromJson(allocator,
        \\{ "quit": "Quit", "play": "Play", "broken": 3 }
    );
    defer table.deinit();
    // A value that is not a string is skipped rather than failing the load.
    try expectEqual(@as(usize, 2), table.rows().len);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try strings.writeJson(&table, &out.writer);
    try expectEqualStrings("{\n  \"play\": \"Play\",\n  \"quit\": \"Quit\"\n}\n", out.written());

    var again = try strings.fromJson(allocator, out.written());
    defer again.deinit();
    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try strings.writeJson(&again, &second.writer);
    try expectEqualStrings(out.written(), second.written());
}

test "an empty table is an empty object, and a broken file is an error" {
    var table = strings.empty(allocator);
    defer table.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try strings.writeJson(&table, &out.writer);
    try expectEqualStrings("{}\n", out.written());

    try std.testing.expectError(error.NotJson, strings.fromJson(allocator, "not json"));
    try std.testing.expectError(error.NotJson, strings.fromJson(allocator, "[1,2]"));
}
