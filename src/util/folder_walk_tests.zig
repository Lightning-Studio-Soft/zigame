const std = @import("std");
const folder_walk = @import("folder_walk.zig");
const open_files = @import("../harness/open_files.zig");

const testing = std.testing;
const io = testing.io;

/// A folder with one file, four levels down.
const Deep = struct {
    tmp: testing.TmpDir,

    fn init() !Deep {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "one/two/three");
        try tmp.dir.writeFile(io, .{ .sub_path = "one/two/three/file", .data = "" });
        return .{ .tmp = tmp };
    }

    /// Down to the file and no further, as a search that found it.
    fn find(dir: std.Io.Dir) !void {
        var walker = try dir.walk(testing.allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| if (entry.kind == .file) return;
        return error.NoFile;
    }

    fn findSelectively(dir: std.Io.Dir) !void {
        var walker = try dir.walkSelectively(testing.allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file) return;
            try walker.enter(io, entry);
        }
        return error.NoFile;
    }

    /// To the last entry, where every folder is closed already.
    fn whole(dir: std.Io.Dir) !void {
        var walker = try dir.walk(testing.allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |_| {}
    }
};

test "a walk that stops before its end leaves no folder open, and the one it began in is still its caller's" {
    var deep: Deep = try .init();
    defer deep.tmp.cleanup();
    try open_files.expectNoneKept(8, deep.tmp.dir, Deep.find);
    try open_files.expectNoneKept(8, deep.tmp.dir, Deep.findSelectively);
    try open_files.expectNoneKept(8, deep.tmp.dir, Deep.whole);
    try deep.tmp.dir.access(io, "one/two/three/file", .{});
}

test "the folders above the one a walk stopped in can be renamed at once: Windows refuses that above an open folder" {
    var deep: Deep = try .init();
    defer deep.tmp.cleanup();
    try Deep.find(deep.tmp.dir);
    try deep.tmp.dir.rename("one/two", deep.tmp.dir, "one/other", io);
    try Deep.find(deep.tmp.dir);
    try deep.tmp.dir.rename("one", deep.tmp.dir, "another", io);
    try Deep.find(deep.tmp.dir);
    try deep.tmp.dir.deleteTree(io, "another");
    try deep.tmp.dir.createDir(io, "another", .default_dir);
}

/// Whether this line begins a walk through a folder: `walk` with an allocator
/// alone, whose answer is kept. Other things of the engine walk too: a focus
/// goes `.walk(.up)`.
fn beginsAWalk(code: []const u8) bool {
    if (std.mem.indexOf(u8, code, ".walkSelectively(") != null) return true;
    const at = std.mem.indexOf(u8, code, ".walk(") orelse return false;
    if (std.mem.indexOf(u8, code[0..at], " = ") == null and !std.mem.startsWith(u8, code, "if (")) return false;
    const given = code[at + ".walk(".len ..];
    const close = std.mem.indexOfScalar(u8, given, ')') orelse return false;
    return close > 0 and given[0] != '.' and std.mem.indexOfScalar(u8, given[0..close], ',') == null;
}

/// The first line of `source` that begins a walk and does not end it with
/// `folder_walk.end` in one of the two lines after it.
fn unendedWalk(source: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const code = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, code, "//") or !beginsAWalk(code)) continue;
        var after = lines;
        for (0..2) |_| {
            if (std.mem.indexOf(u8, after.next() orelse "", "defer folder_walk.end(&") != null) break;
        } else return number;
    }
    return null;
}

test "every walk through a folder in src/ is ended by folder_walk.end" {
    const left =
        \\var walker = try dir.walk(allocator);
        \\defer walker.deinit();
    ;
    try testing.expectEqual(@as(?usize, 1), unendedWalk(left));
    try testing.expectEqual(@as(?usize, 1), unendedWalk("var walker = dir.walkSelectively(arena) catch return;\nwhile (walker.next(io) catch null) |entry| {"));
    try testing.expectEqual(@as(?usize, null), unendedWalk("var walker = try dir.walk(allocator);\ndefer folder_walk.end(&walker, io);"));
    try testing.expectEqual(@as(?usize, null), unendedWalk("const reached = try walker.walk(false, &rings);\ntry self.walk(item);\nconst steps = editor.walk();\nif (up) focus.walk(.up);"));

    // A test binary runs at the build root.
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.eql(u8, entry.basename, "folder_walk_tests.zig")) continue;
        const source = try entry.dir.readFileAlloc(io, entry.basename, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        scanned += 1;
        const line = unendedWalk(source) orelse continue;
        offenders += 1;
        std.debug.print("src/{s}:{d}: a walk that is not ended by util/folder_walk.zig's end\n", .{ entry.path, line });
    }
    // A green run that read nothing is not a green run.
    try testing.expect(scanned > 100);
    try testing.expectEqual(@as(usize, 0), offenders);
}
