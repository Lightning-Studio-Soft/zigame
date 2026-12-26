//! **What a page of Settings writes** (`settings_patch.zig`). The pages themselves are
//! driven in `settings_follow_tests.zig`.
const std = @import("std");
const changed = @import("settings_patch.zig").changed;

test "changed: a patch has the fields that differ, as JSON, and there is none when none does" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Sample = struct { title: []const u8 = "Game", size: [2]f32 = .{ 1, 2 }, wide: bool = false };
    try std.testing.expectEqual(@as(?[]const u8, null), try changed(arena, Sample{}, Sample{}));
    // Words are compared, not where they stand.
    const same = try arena.dupe(u8, "Game");
    try std.testing.expectEqual(@as(?[]const u8, null), try changed(arena, Sample{ .title = same }, Sample{}));
    try std.testing.expectEqualStrings("{\"title\":\"A \\\"B\\\"\"}", (try changed(arena, Sample{ .title = "A \"B\"" }, Sample{})).?);
    try std.testing.expectEqualStrings("{\"size\":[1,3],\"wide\":true}", (try changed(arena, Sample{ .size = .{ 1, 3 }, .wide = true }, Sample{})).?);
    try std.testing.expectEqualStrings("{\"title\":\"Game\",\"size\":[1,2],\"wide\":false}", (try changed(arena, Sample{}, null)).?);
}
