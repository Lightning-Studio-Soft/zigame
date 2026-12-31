//! Keep Steam startup confined to the standalone window. This test reads all
//! of src/ so a new entry point has to account for its use of the loader.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");
const testing = std.testing;

const known = [_][]const u8{
    "native/steam.zig", // the loader
    "runtime/standalone.zig", // the game's own window starts it
    "scripting/runtime.zig", // reads local player information
    "native/steam_tests.zig", // fake libraries
    "native/steam_scan_tests.zig", // this scan
    "runtime/standalone_tests.zig", // headless play must leave it alone
};

test "Steam starts only from the game's own window" {
    var seen: [known.len]bool = @splat(false);
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const text = try dir.readFileAlloc(io, entry.path, testing.allocator, .limited(8 * 1024 * 1024));
        defer testing.allocator.free(text);
        if (std.mem.indexOf(u8, text, "steam.zig\")") == null and std.mem.indexOf(u8, text, "SteamAPI_") == null) continue;
        const path = try testing.allocator.dupe(u8, entry.path);
        defer testing.allocator.free(path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        for (known, &seen) |file, *found| {
            if (!std.mem.eql(u8, file, path)) continue;
            found.* = true;
            break;
        } else {
            std.debug.print("src/{s} uses the Steam loader. Only the game's own window may start it.\n", .{path});
            return error.TestUnexpectedResult;
        }
    }
    for (known, seen) |file, found| if (!found) {
        std.debug.print("src/{s} no longer uses the Steam loader. Remove it from the scan.\n", .{file});
        return error.TestUnexpectedResult;
    };

    const runner = @embedFile("../runtime/standalone.zig");
    try testing.expectEqual(1, std.mem.count(u8, runner, "service.start("));
    const window = std.mem.indexOf(u8, runner, "\nfn runWindowed(") orelse return error.TestUnexpectedResult;
    const body = runner[window..std.mem.indexOfPos(u8, runner, window, "\n}").?];
    const interactive = std.mem.indexOf(u8, body, "session.interactive_play = options.watch == null;") orelse return error.TestUnexpectedResult;
    try testing.expect((std.mem.indexOf(u8, body, "service.start(") orelse 0) > interactive);
}
