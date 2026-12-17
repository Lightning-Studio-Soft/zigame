const std = @import("std");
const resources = @import("windows_resources.zig");
const allocator = std.testing.allocator;
const io = std.testing.io;

test "project metadata stamps a real Windows executable and replaces existing resources" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const path = try std.fs.path.join(allocator, &.{ path_buffer[0..path_len], "game.exe" });
    defer allocator.free(path);
    var self_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_len = try std.process.executablePath(io, &self_buffer);
    // Read the test executable whole, however large: a Debug build linked by
    // Zig's own COFF linker is bigger than one linked by LLD.
    const before = try std.Io.Dir.cwd().readFileAlloc(io, self_buffer[0..self_len], allocator, .unlimited);
    defer allocator.free(before);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = before });
    const pixels: [16 * 16 * 4]u8 = @splat(255);
    const ico = try @import("icon_formats.zig").ico(allocator, .{ .width = 16, .height = 16, .rgba = @constCast(&pixels) });
    defer allocator.free(ico);
    try resources.stamp(allocator, path, "Moon game", .{ .version = "1.2.3-beta.4", .author = "Érick & Moon" }, ico);
    const version = try resources.readFirst(allocator, path, 16);
    defer allocator.free(version);
    const wanted = try std.unicode.utf8ToUtf16LeAlloc(allocator, "Érick & Moon");
    defer allocator.free(wanted);
    try std.testing.expect(std.mem.indexOf(u8, version, std.mem.sliceAsBytes(wanted)) != null);
    const group = try resources.readFirst(allocator, path, 14);
    defer allocator.free(group);
    try std.testing.expectEqual(@as(u16, 7), std.mem.readInt(u16, group[4..6], .little));
    try std.testing.expectEqual(@as(usize, 104), group.len);
    try resources.stamp(allocator, path, "New title", .{ .version = "2", .author = "Next studio" }, ico);
    const replaced = try resources.readFirst(allocator, path, 16);
    defer allocator.free(replaced);
    try std.testing.expect(std.mem.indexOf(u8, replaced, std.mem.sliceAsBytes(wanted)) == null);
    const after = try std.Io.Dir.cwd().readFileAlloc(io, self_buffer[0..self_len], allocator, .unlimited);
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}
