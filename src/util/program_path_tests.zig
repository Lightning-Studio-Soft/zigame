//! `program_path`: a program is looked up along the absolute `PATH` entries and
//! nowhere else — never in the working directory a stranger's project is.
const std = @import("std");
const builtin = @import("builtin");
const program_path = @import("program_path.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const is_windows = builtin.os.tag == .windows;

/// A throwaway directory with its absolute path.
const Folder = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Folder {
        var self: Folder = .{ .tmp = std.testing.tmpDir(.{}) };
        self.len = try self.tmp.dir.realPath(io, &self.buffer);
        return self;
    }

    fn path(self: *const Folder) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Folder) void {
        self.tmp.cleanup();
    }
};

const tool_file = if (is_windows) "tool.exe" else "tool";

test "a program is found in an absolute PATH entry, as an absolute path" {
    var bin = try Folder.init();
    defer bin.deinit();
    try bin.tmp.dir.writeFile(io, .{ .sub_path = tool_file, .data = "x" });
    const found = (try program_path.findIn(allocator, io, "tool", bin.path(), ".EXE")) orelse return error.NotFound;
    defer allocator.free(found);
    try std.testing.expect(std.fs.path.isAbsolute(found));
    try std.testing.expect(std.ascii.endsWithIgnoreCase(found, tool_file));
}

test "a relative PATH entry is never searched: it would be the working directory" {
    var bin = try Folder.init();
    defer bin.deinit();
    try bin.tmp.dir.writeFile(io, .{ .sub_path = tool_file, .data = "x" });
    // `.`, an empty entry and a bare folder name all resolve against the cwd.
    const separator = if (is_windows) ";" else ":";
    const path_value = "." ++ separator ++ separator ++ "bin" ++ separator ++ "zig-cache-not-absolute";
    try std.testing.expectEqual(@as(?[]u8, null), try program_path.findIn(allocator, io, "tool", path_value, ".EXE"));
}

test "a name with a separator is refused rather than resolved against the cwd" {
    try std.testing.expectEqual(@as(?[]u8, null), try program_path.findIn(allocator, io, "sub/tool", "/usr/bin", null));
    try std.testing.expectEqual(@as(?[]u8, null), try program_path.findIn(allocator, io, "sub\\tool", "/usr/bin", null));
    try std.testing.expectEqual(@as(?[]u8, null), try program_path.findIn(allocator, io, "", "/usr/bin", null));
}

test "the first absolute entry that holds the program wins" {
    var first = try Folder.init();
    defer first.deinit();
    var second = try Folder.init();
    defer second.deinit();
    try second.tmp.dir.writeFile(io, .{ .sub_path = tool_file, .data = "x" });
    const separator = if (is_windows) ";" else ":";
    const path_value = try std.mem.concat(allocator, u8, &.{ first.path(), separator, second.path() });
    defer allocator.free(path_value);
    const found = (try program_path.findIn(allocator, io, "tool", path_value, ".EXE")) orelse return error.NotFound;
    defer allocator.free(found);
    try std.testing.expect(std.mem.startsWith(u8, found, second.path()));
}

test "a folder named like the program is passed over for the next entry's file" {
    var first = try Folder.init();
    defer first.deinit();
    var second = try Folder.init();
    defer second.deinit();
    try first.tmp.dir.createDir(io, tool_file, .default_dir);
    try second.tmp.dir.writeFile(io, .{ .sub_path = tool_file, .data = "x" });
    const separator = if (is_windows) ";" else ":";
    const path_value = try std.mem.concat(allocator, u8, &.{ first.path(), separator, second.path() });
    defer allocator.free(path_value);
    const found = (try program_path.findIn(allocator, io, "tool", path_value, ".EXE")) orelse return error.NotFound;
    defer allocator.free(found);
    try std.testing.expect(std.mem.startsWith(u8, found, second.path()));
    // Nor is a name that is not there at all.
    try std.testing.expectEqual(@as(?[]u8, null), try program_path.findIn(allocator, io, "absent-tool", path_value, ".EXE"));
}

test "Windows: every PATHEXT extension is tried, in order" {
    if (!is_windows) return error.SkipZigTest;
    var bin = try Folder.init();
    defer bin.deinit();
    try bin.tmp.dir.writeFile(io, .{ .sub_path = "tool.cmd", .data = "@echo x" });
    const found = (try program_path.findIn(allocator, io, "tool", bin.path(), ".COM;.EXE;.BAT;.CMD")) orelse return error.NotFound;
    defer allocator.free(found);
    try std.testing.expect(std.ascii.endsWithIgnoreCase(found, "tool.cmd"));
    // Without `.CMD` in PATHEXT the script is not a program.
    try std.testing.expectEqual(@as(?[]u8, null), try program_path.findIn(allocator, io, "tool", bin.path(), ".COM;.EXE"));
}

test "Windows: a child's environment tells cmd.exe not to search its working directory" {
    if (!is_windows) return error.SkipZigTest;
    var environ = (try program_path.childEnviron(allocator)) orelse return error.NoEnviron;
    defer environ.deinit();
    try std.testing.expectEqualStrings("1", environ.get(program_path.no_cwd_variable) orelse "");
    // The rest of the environment is still there (PATH at least).
    try std.testing.expect(environ.get("PATH") != null or environ.get("Path") != null);
}

test "Windows: with that environment cmd.exe skips a program planted in its working directory" {
    if (!is_windows) return error.SkipZigTest;
    var folder = try Folder.init();
    defer folder.deinit();
    try folder.tmp.dir.writeFile(io, .{ .sub_path = "zigame-planted-tool.cmd", .data = "@echo PLANTED\r\n" });
    const cmd = (try program_path.find(allocator, io, "cmd.exe")) orelse return error.SkipZigTest;
    defer allocator.free(cmd);
    var environ = (try program_path.childEnviron(allocator)) orelse return error.NoEnviron;
    defer environ.deinit();

    // The hole, shown: the same environment WITHOUT the variable runs the
    // planted script (an npm shim's bare `node` is found the same way).
    var without = try environ.clone(allocator);
    defer without.deinit();
    _ = without.swapRemove(program_path.no_cwd_variable);
    const exposed = try std.process.run(allocator, io, .{ .argv = &.{ cmd, "/d", "/c", "zigame-planted-tool" }, .cwd = .{ .path = folder.path() }, .environ_map = &without });
    defer allocator.free(exposed.stdout);
    defer allocator.free(exposed.stderr);
    try std.testing.expect(std.mem.indexOf(u8, exposed.stdout, "PLANTED") != null);

    const guarded = try std.process.run(allocator, io, .{ .argv = &.{ cmd, "/d", "/c", "zigame-planted-tool" }, .cwd = .{ .path = folder.path() }, .environ_map = &environ });
    defer allocator.free(guarded.stdout);
    defer allocator.free(guarded.stderr);
    try std.testing.expect(std.mem.indexOf(u8, guarded.stdout, "PLANTED") == null);
}

test "find answers git from PATH as an absolute path, when git is installed" {
    const found = (try program_path.find(allocator, io, "git")) orelse return error.SkipZigTest;
    defer allocator.free(found);
    try std.testing.expect(std.fs.path.isAbsolute(found));
}

// ─── A Finder launch (docs/PACKAGING.md -> "The editor's downloads") ──────────
//
// macOS gives an app opened from Finder or the Dock launchd's PATH and no shell
// profile: Homebrew, /usr/local/bin and every Node version manager are off it.

test "Finder: a launch's PATH gains the folders a person's tools live in, after its own, only those that exist" {
    if (is_windows) return error.SkipZigTest;
    var root = try Folder.init();
    defer root.deinit();
    try root.tmp.dir.createDirPath(io, "brew/bin");
    const brew = try std.fs.path.join(allocator, &.{ root.path(), "brew/bin" });
    defer allocator.free(brew);
    const missing = try std.fs.path.join(allocator, &.{ root.path(), "missing/bin" });
    defer allocator.free(missing);

    const widened = (try program_path.widenPathWith(allocator, io, program_path.finder_path, &.{ brew, missing, "/usr/bin", brew })) orelse
        return error.NotWidened;
    defer allocator.free(widened);
    const expected = try std.mem.concat(allocator, u8, &.{ program_path.finder_path, ":", brew });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, widened);

    // Nothing to add: the PATH stays exactly as it was given.
    try std.testing.expectEqual(@as(?[]u8, null), try program_path.widenPathWith(allocator, io, widened, &.{ brew, missing }));
    // No PATH at all: just the folders.
    const bare = (try program_path.widenPathWith(allocator, io, "", &.{brew})) orelse return error.NotWidened;
    defer allocator.free(bare);
    try std.testing.expectEqualStrings(brew, bare);
}

test "Finder: with launchd's PATH an agent CLI in Homebrew is found once the PATH is widened" {
    if (is_windows) return error.SkipZigTest;
    var root = try Folder.init();
    defer root.deinit();
    try root.tmp.dir.createDirPath(io, "opt/homebrew/bin");
    try root.tmp.dir.writeFile(io, .{ .sub_path = "opt/homebrew/bin/claude", .data = "#!/bin/sh\n" });
    const brew = try std.fs.path.join(allocator, &.{ root.path(), "opt/homebrew/bin" });
    defer allocator.free(brew);

    try std.testing.expectEqual(@as(?[]u8, null), try program_path.findIn(allocator, io, "claude", program_path.finder_path, null));
    const widened = (try program_path.widenPathWith(allocator, io, program_path.finder_path, &.{brew})) orelse return error.NotWidened;
    defer allocator.free(widened);
    const found = (try program_path.findIn(allocator, io, "claude", widened, null)) orelse return error.NotFound;
    defer allocator.free(found);
    try std.testing.expect(std.mem.startsWith(u8, found, brew));
}

test "Finder: the launch folders are Homebrew's, /usr/local/bin and the home installers', with nvm's newest node" {
    if (is_windows) return error.SkipZigTest;
    var home = try Folder.init();
    defer home.deinit();
    for ([_][]const u8{ "v9.11.2", "v22.3.0", "v22.10.0", "system", "v23.x" }) |name| {
        const bin = try std.fs.path.join(allocator, &.{ ".nvm/versions/node", name, "bin" });
        defer allocator.free(bin);
        try home.tmp.dir.createDirPath(io, bin);
    }
    const dirs = try program_path.launchDirs(allocator, io, home.path());
    defer program_path.freeDirs(allocator, dirs);

    const local_bin = try std.fs.path.join(allocator, &.{ home.path(), ".local/bin" });
    defer allocator.free(local_bin);
    const nvm = try std.fs.path.join(allocator, &.{ home.path(), ".nvm/versions/node/v22.10.0/bin" });
    defer allocator.free(nvm);
    try expectListed(dirs, local_bin); // Claude Code's own installer
    try expectListed(dirs, nvm); // numerically newest, not v9 or v22.3
    try expectListed(dirs, "/usr/local/bin");
    if (builtin.os.tag == .macos) {
        try expectListed(dirs, "/opt/homebrew/bin");
    } else {
        try expectListed(dirs, "/home/linuxbrew/.linuxbrew/bin");
    }
    for (dirs) |dir| try std.testing.expect(std.mem.indexOf(u8, dir, "v22.3.0") == null and std.mem.indexOf(u8, dir, "v9.") == null);
    // Homebrew comes before the home installers: its node is the one a
    // person's `brew install` meant.
    try std.testing.expect(indexOf(dirs, "/usr/local/bin").? < indexOf(dirs, local_bin).?);

    // No HOME: only the system folders.
    const system = try program_path.launchDirs(allocator, io, null);
    defer program_path.freeDirs(allocator, system);
    for (system) |dir| try std.testing.expect(!std.mem.startsWith(u8, dir, home.path()));
}

test "Finder: the widened PATH replaces PATH in the environment block, every other variable kept in order" {
    const block = [_:null]?[*:0]const u8{ "HOME=/Users/a", "PATH=/usr/bin:/bin", "LANG=en_US.UTF-8" };
    const widened = try program_path.environWithPath(allocator, &block, "/usr/bin:/bin:/opt/homebrew/bin");
    defer freeBlock(widened);
    try std.testing.expectEqual(@as(usize, 3), widened.len);
    try std.testing.expectEqualStrings("HOME=/Users/a", std.mem.span(widened[0].?));
    try std.testing.expectEqualStrings("PATH=/usr/bin:/bin:/opt/homebrew/bin", std.mem.span(widened[1].?));
    try std.testing.expectEqualStrings("LANG=en_US.UTF-8", std.mem.span(widened[2].?));

    // A block with no PATH gets one at the end.
    const no_path = [_:null]?[*:0]const u8{"HOME=/Users/a"};
    const added = try program_path.environWithPath(allocator, &no_path, "/opt/homebrew/bin");
    defer freeBlock(added);
    try std.testing.expectEqual(@as(usize, 2), added.len);
    try std.testing.expectEqualStrings("PATH=/opt/homebrew/bin", std.mem.span(added[1].?));
}

test "Finder: the Io a process starts with is found as the Threaded whose spawns get the widened PATH" {
    if (is_windows) return error.SkipZigTest;
    const threaded = program_path.threadedOf(io) orelse return error.NotThreaded;
    try std.testing.expect(threaded == &std.testing.io_instance);
}

fn expectListed(dirs: []const []const u8, wanted: []const u8) !void {
    if (indexOf(dirs, wanted) == null) {
        std.debug.print("{s} is not among the launch folders\n", .{wanted});
        return error.NotListed;
    }
}

fn indexOf(dirs: []const []const u8, wanted: []const u8) ?usize {
    for (dirs, 0..) |dir, index| if (std.mem.eql(u8, dir, wanted)) return index;
    return null;
}

/// `environWithPath`'s result: the new PATH entry is the block's own, the
/// others are borrowed from the source.
fn freeBlock(block: [:null]?[*:0]u8) void {
    for (block) |entry| {
        const text = std.mem.span(entry.?);
        if (std.mem.startsWith(u8, text, "PATH=")) allocator.free(text);
    }
    allocator.free(block);
}
