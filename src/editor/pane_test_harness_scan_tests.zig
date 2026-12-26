//! **A test takes a pane's pixels from `Harness.readback`, never from the
//! harness's target itself**, kept by a scan over `src/`: a frame that was only
//! measured leaves an older picture there, or none, and only `readback` says so
//! (docs/TESTING.md → "CI"). The tests of the guard are `pane_test_harness_tests.zig`'s.
//! The scan is apart from them because it reads every file: `tools/graph plan`
//! puts a test that does near any change, and those tests need a GPU.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");

const expectEqual = std.testing.expectEqual;

/// This file writes the forbidden spellings down, and the guard's tests look
/// behind it to say what it kept back.
const exempt = [_][]const u8{ "pane_test_harness_scan_tests.zig", "pane_test_harness_tests.zig" };

fn isExempt(basename: []const u8) bool {
    for (exempt) |name| if (std.mem.eql(u8, basename, name)) return true;
    return false;
}

/// The first line of `source` that hands a harness's target to something other
/// than a render pass, outside a comment, counted from 1, or null.
fn directRead(source: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const code = if (std.mem.indexOf(u8, line, "//")) |comment| line[0..comment] else line;
        for ([_][]const u8{ "harness.target", "harness().target" }) |needle| {
            const at = std.mem.indexOf(u8, code, needle) orelse continue;
            if (!std.mem.startsWith(u8, code[at + needle.len ..], ".view")) return number;
        }
    }
    return null;
}

test "every test reads a harness's pixels through Harness.readback, which refuses a frame that was not drawn" {
    try expectEqual(@as(?usize, 2), directRead("a;\n    headless.readback(gpa, i, d, q, &self.harness.target);\n"));
    try expectEqual(@as(?usize, 1), directRead("&fixture.harness().target,"));
    try expectEqual(@as(?usize, null), directRead("corners.encode(encoder, harness.target.view, shape); // harness.target\n"));
    // A test binary runs at the build root.
    var folder = try std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true });
    defer folder.close(std.testing.io);
    var walker = try folder.walk(std.testing.allocator);
    defer folder_walk.end(&walker, std.testing.io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (isExempt(entry.basename)) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, std.testing.allocator, .limited(4 << 20));
        defer std.testing.allocator.free(source);
        scanned += 1;
        const line = directRead(source) orelse continue;
        offenders += 1;
        std.debug.print("src/{s}:{d}: read the picture with harness.readback(allocator)\n", .{ entry.path, line });
    }
    try std.testing.expect(scanned > 100);
    try expectEqual(@as(usize, 0), offenders);
}
