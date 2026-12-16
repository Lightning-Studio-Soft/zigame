//! A temporary project holding `assets/walker.glb` (`assets/anim_fixtures.zig`),
//! for the animation tests that need the model library to load a file.
const std = @import("std");
const anim_fixtures = @import("../assets/anim_fixtures.zig");

const testing = std.testing;

/// A temp project with `assets/walker.glb`, for the library.
pub const WalkerProject = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    pub fn init() !WalkerProject {
        var project: WalkerProject = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try anim_fixtures.walkerGlb(testing.allocator);
        defer testing.allocator.free(bytes);
        try project.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/walker.glb", .data = bytes });
        return project;
    }

    pub fn root(self: *const WalkerProject) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn deinit(self: *WalkerProject) void {
        self.tmp.cleanup();
    }
};
