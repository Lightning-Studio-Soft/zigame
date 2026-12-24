//! `steady_memory.allocator`: a growth is a new block every time, and every
//! test in `src/` that makes allocations fail counts them on it.
const std = @import("std");
const steady_memory = @import("steady_memory.zig");
const folder_walk = @import("folder_walk.zig");

const allocator = std.testing.allocator;

/// Fills a list a page at a time, so it lies where there is room to grow.
fn growList(gpa: std.mem.Allocator) !void {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    for (0..64) |_| try list.appendNTimes(gpa, 7, 4096);
}

test "the same work makes the same number of allocations, whatever lies beside it" {
    var first: ?usize = null;
    for (0..50) |round| {
        // Something else beside the list each time.
        const beside = try allocator.alloc(u8, 1 + round * 700);
        defer allocator.free(beside);
        var counting = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        try growList(counting.allocator());
        try std.testing.expectEqual(first orelse counting.alloc_index, counting.alloc_index);
        first = counting.alloc_index;
        try std.testing.expectEqual(@as(usize, 0), counting.resize_index);
    }
    try std.testing.checkAllAllocationFailures(steady_memory.allocator, growList, .{});
}

/// The calls that make allocations fail, each with the allocator it counts on first. In two pieces,
/// or the scan below would find them here.
const counters = [_][]const u8{ "FailingAllocator.init" ++ "(", "checkAllAllocationFailures" ++ "(", "FailingAllocator = .init" ++ "(" };

/// The first call in `source` that counts on another allocator than the steady one.
fn countsOnAnother(source: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "//")) continue;
        for (counters) |counter| {
            const at = std.mem.indexOf(u8, line, counter) orelse continue;
            if (!std.mem.startsWith(u8, line[at + counter.len ..], "steady_memory.allocator,")) return line;
        }
    }
    return null;
}

test "the scan tells the steady allocator from another, and from a comment" {
    const failing = "    var failing = std.testing." ++ counters[0];
    const check = "    try std.testing." ++ counters[1];
    try std.testing.expect(countsOnAnother(failing ++ "allocator, .{});") != null);
    try std.testing.expect(countsOnAnother(check ++ "testing.allocator, run, .{});") != null);
    try std.testing.expect(countsOnAnother("    var failing: testing." ++ counters[2] ++ "allocator, .{});") != null);
    try std.testing.expect(countsOnAnother(failing ++ "steady_memory.allocator, .{ .fail_index = 3 });") == null);
    try std.testing.expect(countsOnAnother("// `" ++ counters[1] ++ "allocator` as it is") == null);
}

test "every test in src/ that makes allocations fail counts them on the steady allocator" {
    // A test binary runs at the build root.
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(std.testing.io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, std.testing.io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(16 * 1024 * 1024));
        defer allocator.free(source);
        scanned += 1;
        const line = countsOnAnother(source) orelse continue;
        std.debug.print("src/{s}: a test that makes allocations fail counts them on `steady_memory.allocator`:\n{s}\n", .{ entry.path, line });
        offenders += 1;
    }
    try std.testing.expect(scanned > 100);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}
