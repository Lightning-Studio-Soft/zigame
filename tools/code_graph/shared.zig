//! The cache every worktree of one repo shares: the main tree's
//! `.zig-cache/graph/`. A worktree's `.git` is a file naming its own git
//! folder, whose `commondir` names the repo's; the main tree is the folder
//! that one is in. Read as files: no git is run.
const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const cache_path = ".zig-cache/graph";

/// The shared cache, made when missing. In the main tree it is the
/// checkout's own. Null when `root` is no git checkout.
pub fn open(arena: Allocator, io: Io, root: Dir) !?Dir {
    const main_tree = try mainTree(arena, io, root) orelse return null;
    if (main_tree.len == 0) return try root.createDirPathOpen(io, cache_path, .{});
    var main = try root.openDir(io, main_tree, .{});
    defer main.close(io);
    return try main.createDirPathOpen(io, cache_path, .{});
}

/// The main tree's path, "" when `root` is it, null when there is none (a
/// bare repo, no git at all).
pub fn mainTree(arena: Allocator, io: Io, root: Dir) !?[]const u8 {
    const stat = root.statFile(io, ".git", .{}) catch return null;
    if (stat.kind == .directory) return "";
    const pointer = try root.readFileAlloc(io, ".git", arena, .limited(64 * 1024));
    const key = "gitdir:";
    if (!std.mem.startsWith(u8, pointer, key)) return null;
    const git_dir = std.mem.trim(u8, pointer[key.len..], " \r\n");
    const common_file = try std.fs.path.join(arena, &.{ git_dir, "commondir" });
    const common = std.mem.trim(u8, root.readFileAlloc(io, common_file, arena, .limited(64 * 1024)) catch return null, " \r\n");
    const common_dir = if (std.fs.path.isAbsolute(common)) common else try std.fs.path.resolve(arena, &.{ git_dir, common });
    if (!std.mem.eql(u8, std.fs.path.basename(common_dir), ".git")) return null;
    return std.fs.path.dirname(common_dir);
}

test "graph shared: a new worktree's first query parses nothing the main tree has indexed" {
    const gpa = std.testing.allocator;
    const test_io = std.testing.io;
    const index_mod = @import("index.zig");
    const writeFile = @import("test_tree.zig").writeFile;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // As git lays it out: the main tree, and a worktree beside it.
    try writeFile(tmp.dir, "main/.git/HEAD", "ref: refs/heads/master\n");
    try writeFile(tmp.dir, "main/.git/worktrees/side/commondir", "../..\n");
    for ([_][]const u8{ "main", "side" }) |checkout| {
        for ([_][]const u8{ "a.zig", "b.zig" }) |name| {
            try writeFile(tmp.dir, try std.fmt.allocPrint(arena.allocator(), "{s}/src/{s}", .{ checkout, name }), "pub fn one() void {}\n");
        }
    }
    const main_path = try tmp.dir.realPathFileAlloc(test_io, "main", arena.allocator());
    try writeFile(tmp.dir, "side/.git", try std.fmt.allocPrint(arena.allocator(), "gitdir: {s}/.git/worktrees/side\n", .{main_path}));
    try writeFile(tmp.dir, "side/src/b.zig", "pub fn changed_here() void {}\n");

    var main_tree = try tmp.dir.openDir(test_io, "main", .{ .iterate = true });
    defer main_tree.close(test_io);
    var side = try tmp.dir.openDir(test_io, "side", .{ .iterate = true });
    defer side.close(test_io);
    try std.testing.expectEqualStrings("", (try mainTree(arena.allocator(), test_io, main_tree)).?);
    try std.testing.expectEqualStrings(main_path, (try mainTree(arena.allocator(), test_io, side)).?);
    try std.testing.expectEqual(null, try mainTree(arena.allocator(), test_io, tmp.dir));

    for ([_]Dir{ main_tree, side }, [_]u32{ 2, 1 }) |root, parsed| {
        var shared = (try open(arena.allocator(), test_io, root)).?;
        defer shared.close(test_io);
        var cache = try root.createDirPathOpen(test_io, cache_path, .{});
        defer cache.close(test_io);
        var index = try index_mod.open(gpa, test_io, .{ .root = root, .cache = cache, .shared = shared }, .{});
        defer index.deinit();
        try std.testing.expectEqual(parsed, index.stats.parsed);
        try std.testing.expectEqual(2, index.files.len);
    }
    // The main tree's index is still its own.
    var shared = (try open(arena.allocator(), test_io, side)).?;
    defer shared.close(test_io);
    var index = try index_mod.open(gpa, test_io, .{ .root = main_tree, .cache = shared }, .{});
    defer index.deinit();
    try std.testing.expectEqual(0, index.stats.parsed);
    try std.testing.expectEqualStrings("one", index.files[1].outline.decls[0].name);
}
