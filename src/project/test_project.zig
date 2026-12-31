//! **A project with git, for a test**: what `Project.createWithOptions(...,
//! .{ .git = true })` makes, made once per test binary for each template and
//! name and laid down again for every later test (`util/repo_template.zig`).
//! The first test of a run goes through `Project.create` itself, `git init`
//! and the first commit included; the rest get the same folder, byte for
//! byte, with no `git` started. A machine without git gets the same project
//! without it, as `create` makes it there.
const std = @import("std");
const Project = @import("project.zig").Project;
const repo_template = @import("../util/repo_template.zig");
const git_process = @import("../util/git_process.zig");
const TestFolder = @import("../util/test_folder.zig").TestFolder;

/// Give `root` (made if missing; it must not hold a project yet) the project
/// `Project.createWithOptions(allocator, root, template_name, project_name,
/// .{ .git = true })` makes. Open it with `Project.open` when the test needs
/// the `Project`.
pub fn createWithGit(root: []const u8, template_name: []const u8, project_name: []const u8) !void {
    var key_buffer: [160]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buffer, "project:{s}/{s}", .{ template_name, project_name });
    const template = try repo_template.keyed(key);
    try template.layOrMake(std.testing.io, root, Made{ .root = root, .template_name = template_name, .project_name = project_name }, Made.make);
}

/// The `empty` template as `<folder>/<name>`, without git.
pub fn createEmpty(folder: *const TestFolder, name: []const u8) !Project {
    const root = try folder.sub(name);
    defer std.testing.allocator.free(root);
    return Project.createWithOptions(std.testing.allocator, root, "empty", name, .{ .git = false });
}

const Made = struct {
    root: []const u8,
    template_name: []const u8,
    project_name: []const u8,

    fn make(self: Made) anyerror!void {
        var project = try Project.createWithOptions(std.testing.allocator, self.root, self.template_name, self.project_name, .{ .git = true });
        project.deinit();
    }
};

/// Whether this machine has `git` for a test to use: found on `PATH`, the
/// program every project `git` call runs (`util/git_process.zig`), with no
/// process started to ask it.
pub fn hasGit() bool {
    _ = git_process.gitExecutable(std.testing.io) catch return false;
    return true;
}
