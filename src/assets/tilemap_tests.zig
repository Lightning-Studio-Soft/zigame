//! Tests for the tile-index text parser (`docs/PROJECT_FORMAT.md` → "Assets").
const std = @import("std");
const tilemap = @import("tilemap.zig");

const allocator = std.testing.allocator;

test "parses a small grid, row 0 first" {
    var grid = try tilemap.parse(allocator, "0,1,2\n3,4,5\n");
    defer grid.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 3), grid.width);
    try std.testing.expectEqual(@as(u32, 2), grid.height);
    try std.testing.expectEqual(@as(i32, 0), grid.at(0, 0));
    try std.testing.expectEqual(@as(i32, 2), grid.at(2, 0));
    try std.testing.expectEqual(@as(i32, 3), grid.at(0, 1));
    try std.testing.expectEqual(@as(i32, 5), grid.at(2, 1));
}

test "-1 marks an empty cell and parses like any other index" {
    var grid = try tilemap.parse(allocator, "-1,0,-1\n0,-1,0\n");
    defer grid.deinit(allocator);
    try std.testing.expectEqual(@as(i32, -1), grid.at(0, 0));
    try std.testing.expectEqual(@as(i32, 0), grid.at(1, 0));
    try std.testing.expectEqual(@as(i32, -1), grid.at(1, 1));
}

test "tolerates whitespace around tokens and CRLF line endings" {
    var grid = try tilemap.parse(allocator, "0, 1 , 2\r\n3,4,5\r\n");
    defer grid.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 3), grid.width);
    try std.testing.expectEqual(@as(i32, 1), grid.at(1, 0));
}

test "blank lines (including trailing and mid-file) do not count as rows" {
    var grid = try tilemap.parse(allocator, "\n0,1\n\n2,3\n\n");
    defer grid.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), grid.width);
    try std.testing.expectEqual(@as(u32, 2), grid.height);
    try std.testing.expectEqual(@as(i32, 2), grid.at(0, 1));
}

test "a ragged row (wrong column count) is an error" {
    try std.testing.expectError(error.RaggedRow, tilemap.parse(allocator, "0,1,2\n3,4\n"));
}

test "a non-numeric token is an error" {
    try std.testing.expectError(error.InvalidTile, tilemap.parse(allocator, "0,x,2\n"));
}

test "an all-blank file is an error" {
    try std.testing.expectError(error.EmptyMap, tilemap.parse(allocator, "\n\n  \n"));
}

test "a 64x64 map parses in full, no truncation" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var row: u32 = 0;
    while (row < 64) : (row += 1) {
        var col: u32 = 0;
        while (col < 64) : (col += 1) {
            if (col != 0) try text.append(allocator, ',');
            const index = row * 64 + col;
            var buf: [8]u8 = undefined;
            const digits = std.fmt.bufPrint(&buf, "{d}", .{index}) catch unreachable;
            try text.appendSlice(allocator, digits);
        }
        try text.append(allocator, '\n');
    }

    var grid = try tilemap.parse(allocator, text.items);
    defer grid.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 64), grid.width);
    try std.testing.expectEqual(@as(u32, 64), grid.height);
    try std.testing.expectEqual(@as(usize, 64 * 64), grid.tiles.len);
    try std.testing.expectEqual(@as(i32, 0), grid.at(0, 0));
    try std.testing.expectEqual(@as(i32, 64 * 63 + 63), grid.at(63, 63));
}

test "a map wider than the limit is rejected, not truncated" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var col: u32 = 0;
    while (col < tilemap.max_dimension + 1) : (col += 1) {
        if (col != 0) try text.append(allocator, ',');
        try text.append(allocator, '0');
    }
    try text.append(allocator, '\n');
    var diag = tilemap.Diag{};
    try std.testing.expectError(error.MapTooLarge, tilemap.parseDiag(allocator, text.items, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "columns") != null);
}

test "a map taller than the limit is rejected, not truncated" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var row: u32 = 0;
    while (row < tilemap.max_dimension + 1) : (row += 1) try text.appendSlice(allocator, "0\n");
    var diag = tilemap.Diag{};
    try std.testing.expectError(error.MapTooLarge, tilemap.parseDiag(allocator, text.items, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "rows") != null);
}

test "exactly the limit still parses (the cap is inclusive)" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var col: u32 = 0;
    while (col < tilemap.max_dimension) : (col += 1) {
        if (col != 0) try text.append(allocator, ',');
        try text.append(allocator, '0');
    }
    try text.append(allocator, '\n');
    var grid = try tilemap.parse(allocator, text.items);
    defer grid.deinit(allocator);
    try std.testing.expectEqual(tilemap.max_dimension, grid.width);
    try std.testing.expectEqual(@as(u32, 1), grid.height);
}

test "a tile index outside -1..max_tile_index is rejected, never wrapped" {
    var diag = tilemap.Diag{};
    // Past the top of the range.
    try std.testing.expectError(error.TileIndexOutOfRange, tilemap.parseDiag(allocator, "0,999999\n", &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "999999") != null);
    // Below it: only -1 means "empty"; -2 is a typo, not a tile.
    try std.testing.expectError(error.TileIndexOutOfRange, tilemap.parse(allocator, "-2\n"));
    // The boundary values themselves are fine.
    var grid = try tilemap.parse(allocator, "-1,0,65535\n");
    defer grid.deinit(allocator);
    try std.testing.expectEqual(tilemap.max_tile_index, grid.at(2, 0));
}

test "a parse failure names the row, the column and the offending text" {
    var diag = tilemap.Diag{};
    try std.testing.expectError(error.InvalidTile, tilemap.parseDiag(allocator, "0,1\n2,zz\n", &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "row 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "column 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "zz") != null);

    var ragged = tilemap.Diag{};
    try std.testing.expectError(error.RaggedRow, tilemap.parseDiag(allocator, "0,1,2\n3,4\n", &ragged));
    try std.testing.expect(std.mem.indexOf(u8, ragged.message(), "row 1") != null);
}

test "the plain-token shortcut reads every token exactly as the general path does" {
    // Each token twice: bare (the shortcut takes it when it can) and with a
    // space in front, which only the general path accepts.
    const tokens = [_][]const u8{ "0", "7", "00007", "12345", "65535", "-1", "+5", "-0", "1_0", "007" };
    var bare: std.ArrayList(u8) = .empty;
    defer bare.deinit(allocator);
    var padded: std.ArrayList(u8) = .empty;
    defer padded.deinit(allocator);
    for (tokens, 0..) |token, index| {
        if (index > 0) {
            try bare.append(allocator, ',');
            try padded.append(allocator, ',');
        }
        try bare.appendSlice(allocator, token);
        try padded.append(allocator, ' ');
        try padded.appendSlice(allocator, token);
    }
    var fast = try tilemap.parse(allocator, bare.items);
    defer fast.deinit(allocator);
    var general = try tilemap.parse(allocator, padded.items);
    defer general.deinit(allocator);
    try std.testing.expectEqualSlices(i32, general.tiles, fast.tiles);
    try std.testing.expectEqualSlices(i32, &.{ 0, 7, 7, 12345, 65535, -1, 5, 0, 10, 7 }, fast.tiles);

    // Out of range or not a number: the same error either way, with the
    // general path's words.
    for ([_][]const u8{ "65536", "-2", "999999", "x", "" }) |token| {
        var diag = tilemap.Diag{};
        const outcome = tilemap.parseDiag(allocator, token, &diag);
        if (outcome) |grid| {
            var owned = grid;
            owned.deinit(allocator);
            return error.TestExpectedError;
        } else |_| {}
    }
    var diag = tilemap.Diag{};
    try std.testing.expectError(error.TileIndexOutOfRange, tilemap.parseDiag(allocator, "1,65536\n", &diag));
    try std.testing.expectEqualStrings("row 0, column 1: tile index 65536 is outside -1..65535", diag.message());
}
