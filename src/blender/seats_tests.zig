//! The seats of `seats.zig`. Two looks from one process are what two processes
//! are to each other: each opens the file anew, and the lock is the file's.
const std = @import("std");
const seats = @import("seats.zig");

const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A Blender counts as new for an hour here: no machine is that busy.
const settling_ms = std.time.ms_per_hour;

test "a seat is taken once, however many ask for one, and is free again when it is left" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const folder = try std.fs.path.join(std.testing.allocator, &.{ root, "tools", seats.folder_name });
    defer std.testing.allocator.free(folder);

    // The folder is made by whoever comes first.
    const first = seats.look(io, folder, 2, settling_ms).?;
    try expectEqual(@as(u32, 0), first.taken);
    // Taken long ago, as far as its file says: its Blender has what it needs.
    try first.seat.?.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
    const second = seats.look(io, folder, 2, settling_ms).?;
    try expectEqual(@as(u32, 1), second.taken);
    try expectEqual(@as(u32, 0), second.settling);
    second.seat.?.begin(io);

    const third = seats.look(io, folder, 2, settling_ms).?;
    try expect(third.seat == null);
    try expectEqual(@as(u32, 2), third.taken);
    try expectEqual(@as(u32, 1), third.settling);

    first.seat.?.leave(io);
    const again = seats.look(io, folder, 2, settling_ms).?;
    defer again.seat.?.leave(io);
    defer second.seat.?.leave(io);
    try expectEqual(@as(u32, 1), again.taken);
}

test "where the seats cannot be kept, nobody is held up by them" {
    try expect(seats.look(io, "", 8, settling_ms) == null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A file where the folder should be.
    try tmp.dir.writeFile(io, .{ .sub_path = "tools", .data = "" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try tmp.dir.realPathFile(io, "tools", &buffer)];
    const folder = try std.fs.path.join(std.testing.allocator, &.{ path, seats.folder_name });
    defer std.testing.allocator.free(folder);
    try expect(seats.look(io, folder, 8, settling_ms) == null);
}
