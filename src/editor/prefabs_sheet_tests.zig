//! The `/prefabs` sheet's words and its drag arithmetic (`prefabs_sheet.zig`).
//! The sheet itself is driven with a real mouse in `prefab_editor_tests.zig`.
const std = @import("std");
const prefabs_sheet = @import("prefabs_sheet.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a row says how big the prefab is and where it is used, or why it does not load" {
    var row = prefabs_sheet.Row{};
    @memcpy(row.path_buffer[0.."prefabs/crate.json".len], "prefabs/crate.json");
    row.path_len = "prefabs/crate.json".len;
    row.entities = 3;
    row.used_by = 4;
    row.in_scene = 2;
    var buffer: [96]u8 = undefined;
    try expectEqualStrings("3 entities · used 4× · 2 here", prefabs_sheet.usageText(&buffer, &row));
    row.entities = 1;
    try expectEqualStrings("1 entity · used 4× · 2 here", prefabs_sheet.usageText(&buffer, &row));
    // No root name: the file's own.
    try expectEqualStrings("crate", row.name());
    @memcpy(row.problem_buffer[0..8], "no roots");
    row.problem_len = 8;
    try expectEqualStrings("no roots", prefabs_sheet.usageText(&buffer, &row));
}

test "a press becomes a drag past the slop, not before" {
    try expect(!prefabs_sheet.isDrag(.{ .x = 10, .y = 10 }, .{ .x = 12, .y = 11 }));
    try expect(prefabs_sheet.isDrag(.{ .x = 10, .y = 10 }, .{ .x = 14, .y = 12 }));
    try expectEqualStrings("prefabs.row.3", prefabs_sheet.rowTag(3));
    try expectEqualStrings("prefabs.place.0", prefabs_sheet.placeTag(0));
}
