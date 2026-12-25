//! Where Claude Code's settings file is: this person's own folder, one file a port.
const std = @import("std");
const builtin = @import("builtin");
const settings = @import("claude_settings.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

test "Claude Code's settings are in this person's own state folder, one file for each port" {
    const is_windows = builtin.os.tag == .windows;
    const env: settings.Env = if (is_windows) .{ .local_app_data = "C:\\Local" } else .{ .home = "/home/somebody", .xdg_state_home = "/state" };
    const folder = settings.folderWith(allocator, env) orelse return error.NoFolder;
    defer allocator.free(folder);
    try testing.expectEqualStrings(if (is_windows) "C:\\Local\\zigame\\claude" else "/state/zigame/claude", folder);
    // A machine that names no folder, and a test build, have none.
    try testing.expect(settings.folderWith(allocator, .{}) == null);

    const one = (try settings.pathFor(allocator, "in", "http://127.0.0.1:51801/mcp")).?;
    defer allocator.free(one);
    const other = (try settings.pathFor(allocator, "in", "http://127.0.0.1:51802/mcp")).?;
    defer allocator.free(other);
    try testing.expectEqualStrings("in" ++ std.fs.path.sep_str ++ "settings-51801.json", one);
    try testing.expectEqualStrings("in" ++ std.fs.path.sep_str ++ "settings-51802.json", other);
    try testing.expect(try settings.pathFor(allocator, "in", "http://127.0.0.1/mcp") == null);
}

test "writing Claude Code's settings makes the folder, and replaces what a crash left, a link too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const path = try std.fs.path.join(allocator, &.{ base, "zigame", "claude", "settings-1.json" });
    defer allocator.free(path);
    try settings.write(io, path, "first");
    try settings.write(io, path, "second");
    try expectHolds(tmp.dir, "zigame/claude/settings-1.json", "second");
    if (builtin.os.tag == .windows) return;

    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere.json", .data = "theirs" });
    try tmp.dir.deleteFile(io, "zigame/claude/settings-1.json");
    try tmp.dir.symLink(io, "../../elsewhere.json", "zigame/claude/settings-1.json", .{});
    try settings.write(io, path, "third");
    try expectHolds(tmp.dir, "zigame/claude/settings-1.json", "third");
    try expectHolds(tmp.dir, "elsewhere.json", "theirs");
}

fn expectHolds(dir: std.Io.Dir, path: []const u8, wanted: []const u8) !void {
    const text = try dir.readFileAlloc(io, path, allocator, .limited(1024));
    defer allocator.free(text);
    try testing.expectEqualStrings(wanted, text);
}
