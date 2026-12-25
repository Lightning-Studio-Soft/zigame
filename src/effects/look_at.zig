//! **Pictures of a test, to look at**: written to `.zig-cache/effects-pictures`
//! when somebody made that folder, and nowhere else. A test never needs one to
//! pass; an eye needs them to judge.
const std = @import("std");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const folder = ".zig-cache/effects-pictures";

/// Save `rgba` as `<name>.png` for whoever asked.
pub fn save(allocator: std.mem.Allocator, name: []const u8, rgba: []const u8, width: u32, height: u32) void {
    const io = blocking_io.io();
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{}) catch return;
    defer dir.close(io);
    const file = png.encodeRgba(allocator, width, height, rgba) catch return;
    defer allocator.free(file);
    var buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}.png", .{name}) catch return;
    dir.writeFile(io, .{ .sub_path = path, .data = file }) catch return;
}

/// Lay `over` (RGBA) on `under` (RGBA, solid) at a corner, times `tint`.
pub fn lay(under: []u8, under_width: usize, over: []const u8, side: usize, left: usize, top: usize, tint: [3]f32) void {
    for (0..side) |row| for (0..side) |column| {
        const from = over[(row * side + column) * 4 ..][0..4];
        const to = under[((top + row) * under_width + left + column) * 4 ..][0..4];
        const solid = @as(f32, @floatFromInt(from[3])) / 255;
        for (to[0..3], from[0..3], tint) |*lane, value, share| {
            lane.* = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(lane.*)) * (1 - solid) + @as(f32, @floatFromInt(value)) * share * solid, 0, 255));
        }
        to[3] = 255;
    };
}
