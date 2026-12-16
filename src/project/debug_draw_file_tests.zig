const std = @import("std");
const debug_draw_file = @import("debug_draw_file.zig");
const Project = @import("project.zig").Project;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A fresh `empty` project in a scratch folder.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    project: Project,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const project = try Project.createWithOptions(allocator, buffer[0..length], "empty", "Lines", .{ .git = false });
        return .{ .tmp = tmp, .project = project };
    }

    fn deinit(self: *Sandbox) void {
        self.project.deinit();
        self.tmp.cleanup();
    }
};

test "a fresh project has no debug layers" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try expect(!debug_draw_file.read(&sandbox.project, allocator).any());
    try expect(!sandbox.project.exists(debug_draw_file.path));
}

test "the layers written come back, and only those" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try debug_draw_file.write(&sandbox.project, allocator, .{ .colliders = true, .contacts = true });
    try expect(debug_draw_file.read(&sandbox.project, allocator).eql(.{ .colliders = true, .contacts = true }));
    // Turning them off is kept too: the next open draws nothing.
    try debug_draw_file.write(&sandbox.project, allocator, .{});
    try expect(!debug_draw_file.read(&sandbox.project, allocator).any());
}

test "a damaged file is nothing on, and a layer this engine does not know is skipped" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.project.writeFile(debug_draw_file.path, "{\"colliders\": tru");
    try expect(!debug_draw_file.read(&sandbox.project, allocator).any());
    try sandbox.project.writeFile(debug_draw_file.path, "{\"ropes\": true, \"sparkles\": true}");
    try expect(debug_draw_file.read(&sandbox.project, allocator).eql(.{ .ropes = true }));
    try sandbox.project.writeFile(debug_draw_file.path, "[1, 2]");
    try expect(!debug_draw_file.read(&sandbox.project, allocator).any());
}
