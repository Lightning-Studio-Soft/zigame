//! `shared_file.create`: whoever makes a file at the same moment as others has
//! it as they do, it keeps what is in it, and nothing in src/ makes such a file
//! with the library's own call.
const std = @import("std");
const folder_walk = @import("folder_walk.zig");
const shared_file = @import("shared_file.zig");

const testing = std.testing;
const io = testing.io;
const Dir = std.Io.Dir;

/// One of several programs, with an `Io` of its own as another program has.
const Maker = struct {
    dir: Dir,
    go: *std.atomic.Value(bool),
    failure: ?anyerror = null,

    fn make(self: *Maker) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        while (!self.go.load(.acquire)) std.Thread.yield() catch {};
        const file = shared_file.create(self.dir, threaded.io(), "list.lock", .{}) catch |err| {
            self.failure = err;
            return;
        };
        file.close(threaded.io());
    }
};

test "a file that several make at the same moment is there for each of them" {
    // On a Mac the library's own call misses it for one of the four, again and again.
    for (0..60) |round| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var go: std.atomic.Value(bool) = .init(false);
        var makers: [4]Maker = @splat(.{ .dir = tmp.dir, .go = &go });
        var threads: [makers.len]std.Thread = undefined;
        for (&makers, &threads) |*maker, *thread| thread.* = try std.Thread.spawn(.{}, Maker.make, .{maker});
        go.store(true, .release);
        for (threads) |thread| thread.join();
        errdefer std.debug.print("in round {d}\n", .{round});
        for (makers) |maker| if (maker.failure) |err| return err;
    }
}

test "a file that is there already keeps what is in it, and one in no folder is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "list.lock", .data = "kept" });
    const file = try shared_file.create(tmp.dir, io, "list.lock", .{ .truncate = true });
    file.close(io);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("kept", try tmp.dir.readFile(io, "list.lock", &buffer));
    try testing.expectError(error.FileNotFound, shared_file.create(tmp.dir, io, "nowhere/list.lock", .{}));
}

test "nothing in src/ makes a file to share with the pinned std's own call, which can miss it on a Mac" {
    // A test binary runs at the build root.
    var dir = try Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.startsWith(u8, entry.basename, "shared_file") or std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        const source = try entry.dir.readFileAlloc(io, entry.basename, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        scanned += 1;
        if (std.mem.indexOf(u8, source, ".truncate = false") == null) continue;
        offenders += 1;
        std.debug.print("src/{s}: makes a file to share; use util/shared_file.zig\n", .{entry.path});
    }
    // A green run that read nothing is not a green run.
    try testing.expect(scanned > 100);
    try testing.expectEqual(@as(usize, 0), offenders);
}
