const std = @import("std");
const open_files = @import("open_files.zig");

const testing = std.testing;
const io = testing.io;

/// A folder with one file in it, which `leave` opens and keeps.
const Folder = struct {
    dir: std.Io.Dir,
    left: [16]std.Io.File = undefined,
    count: usize = 0,

    fn close(self: *Folder) !void {
        const file = try self.dir.openFile(io, "one", .{});
        file.close(io);
    }

    fn leave(self: *Folder) !void {
        self.left[self.count] = try self.dir.openFile(io, "one", .{});
        self.count += 1;
    }

    fn end(self: *Folder) void {
        for (self.left[0..self.count]) |file| file.close(io);
    }
};

test "a file that stays open each time is counted, and one that is closed is not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "" });
    var folder: Folder = .{ .dir = tmp.dir };
    defer folder.end();
    try open_files.expectNoneKept(8, &folder, Folder.close);
    // Another thread of this program may close one of its own meanwhile.
    try testing.expect(try open_files.kept(8, &folder, Folder.leave) + 2 >= 8);
    try testing.expect(open_files.count() > 0);
}
