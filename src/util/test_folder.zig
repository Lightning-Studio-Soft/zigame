//! **A folder of a test's own**, with its absolute path, gone when the test is done. Test code only.
const std = @import("std");

const allocator = std.testing.allocator;

pub const TestFolder = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    pub fn init() !TestFolder {
        var folder: TestFolder = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer folder.tmp.cleanup();
        folder.len = try folder.tmp.dir.realPath(std.testing.io, &folder.buffer);
        return folder;
    }

    pub fn deinit(self: *TestFolder) void {
        self.tmp.cleanup();
    }

    pub fn path(self: *const TestFolder) []const u8 {
        return self.buffer[0..self.len];
    }

    /// `<folder>/<parts...>`. The caller frees it.
    pub fn join(self: *const TestFolder, parts: []const []const u8) ![]u8 {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(allocator);
        try all.append(allocator, self.path());
        try all.appendSlice(allocator, parts);
        return std.fs.path.join(allocator, all.items);
    }

    /// `<folder>/<rel>`. The caller frees it.
    pub fn sub(self: *const TestFolder, rel: []const u8) ![]u8 {
        return self.join(&.{rel});
    }
};
