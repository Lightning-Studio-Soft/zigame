//! A small checkout written for a test, with the packages it pins and a std
//! of its own, and the questions asked of it.
const std = @import("std");
const cli = @import("cli.zig");
const index_mod = @import("index.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

pub const File = [2][]const u8;

pub const Tree = struct {
    tmp: std.testing.TmpDir,
    std_dir: ?std.Io.Dir = null,

    /// A file under `.std/` is the pinned Zig's.
    pub fn init(files: []const File) !Tree {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        for (files) |file| try writeFile(tmp.dir, file[0], file[1]);
        return .{ .tmp = tmp, .std_dir = tmp.dir.openDir(io, ".std", .{ .iterate = true }) catch null };
    }

    pub fn deinit(tree: *Tree) void {
        if (tree.std_dir) |dir| dir.close(io);
        tree.tmp.cleanup();
    }

    pub fn places(tree: *Tree) index_mod.Places {
        return .{ .root = tree.tmp.dir, .root_path = "/home/dev/checkout", .std_dir = tree.std_dir, .std_version = "0.1", .std_path = "/opt/zig/lib/std" };
    }

    /// The answer to `args`, owned by the caller.
    pub fn ask(tree: *Tree, args: []const []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        _ = try cli.run(gpa, io, tree.places(), args, &out.writer);
        return out.toOwnedSlice();
    }

    /// Ask, and look for each of `needles`.
    pub fn expect(tree: *Tree, args: []const []const u8, needles: []const []const u8) !void {
        const answer = try tree.ask(args);
        defer gpa.free(answer);
        for (needles) |needle| try expectHas(answer, needle);
    }
};

pub fn writeFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

pub fn expectHas(answer: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, answer, needle) == null) {
        std.debug.print("\n--- expected to find:\n{s}\n--- in:\n{s}\n---\n", .{ needle, answer });
        return error.TestExpectedEqual;
    }
}

pub fn expectLacks(answer: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, answer, needle) != null) {
        std.debug.print("\n--- expected NOT to find:\n{s}\n--- in:\n{s}\n---\n", .{ needle, answer });
        return error.TestExpectedEqual;
    }
}
