//! Tests for `newer_file.zig`: whether a newer zigame wrote the file that is
//! there. Who asks is in `src/ops/old_files_tests.zig`.
const std = @import("std");
const formats = @import("formats.zig");
const newer_file = @import("newer_file.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The newer number in `text`, read a few bytes at a time as from a file.
fn numberIn(which: formats.Which, text: []const u8) ?newer_file.Newer {
    var room: [7]u8 = undefined;
    var limited_source: std.Io.Reader = .fixed(text);
    var limited = limited_source.limited(.unlimited, &room);
    return newer_file.numberIn(allocator, which, &limited.interface);
}

fn expectNewer(which: formats.Which, number: u32, text: []const u8) !void {
    const found = numberIn(which, text) orelse return error.TakenForOneOfTodays;
    try expectEqual(which, found.which);
    try expectEqual(number, found.number);
}

test "the number is found wherever it stands, and only one above today's is a newer file's" {
    try expectNewer(.progress, 2, "{\"zigame_progress\": 2, \"levels\": []}");
    // Somebody sorted the keys, or a tool did; one before it is long.
    const long: [9000]u8 = @splat('x');
    try expectNewer(.scene, 7, "{\"a\": [1, {\"zigame_scene\": 1}], \"b\": \"" ++ long ++ "\", \"zigame_scene\": 7}");
    try expectNewer(.save, std.math.maxInt(u32), "{\"zigame_save\": 99999999999999999999999}");
    // A recording's number is on its first line.
    try expectNewer(.replay, 3, "{\"zigame_replay\":3,\"scene\":\"scenes/main.json\"}\n{\"frame\":0}\n");
    for ([_][]const u8{
        "{\"zigame_progress\": 1, \"levels\": []}",
        "{\"levels\": [{\"zigame_progress\": 9}]}",
        "{\"zigame_progress\": \"9\"}",
        "{\"zigame_progress\": -4}",
        "{\"zigame_progress\"",
        "[{\"zigame_progress\": 9}]",
        "not JSON",
        "",
    }) |text| try expect(numberIn(.progress, text) == null);
}

test "a snapshot is a newer one by its own number or by its world's" {
    try expectNewer(.snapshot, 2, "{\"zigame_snapshot\": 2, \"world\": {\"zigame_scene\": 1}}");
    const found = numberIn(.snapshot, "{\"zigame_snapshot\": 1, \"frame\": 4, \"world\": {\"zigame_scene\": 2, \"entities\": []}}") orelse return error.TakenForOneOfTodays;
    try expectEqual(formats.Which.scene, found.which);
    try expect(numberIn(.snapshot, "{\"zigame_snapshot\": 1, \"world\": {\"zigame_scene\": 1, \"entities\": []}}") == null);
    // Its keys sorted: the world comes before the snapshot's own number.
    for ([_][]const u8{ "{\"zigame_scene\": 1, \"entities\": [{\"a\": {}}]}", "{}", "[1, {}]", "\"none\"", "null" }) |world| {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try expectNewer(.snapshot, 2, try std.fmt.allocPrint(arena.allocator(), "{{\"scene\": \"\", \"world\": {s}, \"zigame_snapshot\": 2}}", .{world}));
    }
}

test "why a file is left says both numbers, and there is nothing to say of a file that is not there" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "progress.json", .data = "{\"zigame_progress\": 4}" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var words: [newer_file.max_words]u8 = undefined;
    const path = try std.fs.path.join(allocator, &.{ root, "progress.json" });
    defer allocator.free(path);
    try expectEqualStrings(
        "a newer zigame wrote this player's progress (its zigame_progress is 4, and this one reads up to 1): open it with that zigame, or update this one",
        newer_file.why(allocator, std.testing.io, .progress, path, &words).?,
    );
    try expect(newer_file.why(allocator, std.testing.io, .save, path, &words) == null);
    try expect(newer_file.why(allocator, std.testing.io, .progress, root, &words) == null);
    try expect(newer_file.why(allocator, std.testing.io, .progress, "/nowhere/progress.json", &words) == null);
}
