//! The zigame this build made, started as a Mac's Finder starts a program: with
//! room for 256 open files (`open_file_limit.zig`). A stand-in for Git, the only
//! one on its PATH, says how many it may have open. The program's home is the
//! test's own folder.
const std = @import("std");
const child_run = @import("child_run.zig");
const lane_paths = @import("lane_paths");
const open_file_limit = @import("open_file_limit.zig");

const testing = std.testing;
const io = testing.io;

/// A build without a zigame (no GPU deps) skips the test.
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;

test "a zigame that was started with room for 256 open files makes room for 4,096, for the programs it starts too" {
    if (comptime zigame_exe == null or std.posix.rlimit_resource == void) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try tmp.dir.createDirPath(io, "programs");
    try tmp.dir.writeFile(io, .{
        .sub_path = "programs/git",
        .data = "#!/bin/sh\nulimit -Sn > \"$SAID\"\n",
        .flags = .{ .permissions = .executable_file },
    });
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("PATH", try std.fs.path.join(arena, &.{ base, "programs" }));
    try environ.put("SAID", try std.fs.path.join(arena, &.{ base, "said" }));
    for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME" }) |name| {
        try environ.put(name, base);
    }
    const made = try child_run.run(arena, io, .{
        .argv = &.{ "/bin/sh", "-c", "ulimit -Sn 256 && exec \"$0\" new \"$1\"", zigame_exe.?, try std.fs.path.join(arena, &.{ base, "game" }) },
        .environ_map = &environ,
    });
    errdefer std.debug.print("{s}{s}\n", .{ made.stdout, made.stderr });
    try testing.expect(made.term.success());

    const allowed = (try std.posix.getrlimit(.NOFILE)).max;
    const said = try tmp.dir.readFileAlloc(io, "said", arena, .limited(64));
    try testing.expectEqual(@min(open_file_limit.wanted, allowed), try std.fmt.parseInt(u64, std.mem.trim(u8, said, " \n"), 10));
}
