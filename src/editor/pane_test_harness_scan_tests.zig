//! **A test takes a pane's pixels from `Harness.readback`, never from the
//! harness's target itself**, kept by a scan over `src/`: a frame that was only
//! measured leaves an older picture there, or none, and only `readback` says so
//! (docs/TESTING.md → "CI"). The tests of the guard are `pane_test_harness_tests.zig`'s.
//! A second one keeps a skipped test from leaving its project open. The scan is
//! apart from them because it reads every file: `tools/graph plan`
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

/// The first line of `source` that opens a window, which a machine may not have,
/// while a project is open that nothing would close then, or null.
fn leavesProjectOpen(source: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    var project: ?[]const u8 = null;
    while (lines.next()) |line| {
        number += 1;
        const code = std.mem.trimStart(u8, if (std.mem.find(u8, line, "//")) |comment| line[0..comment] else line, " ");
        for ([_][]const u8{ "fn ", "pub fn ", "test " }) |start| {
            if (std.mem.startsWith(u8, code, start)) project = null;
        }
        if (std.mem.find(u8, code, " = try ")) |at| if (std.mem.findPos(u8, code, at, "Session.open") != null) {
            project = code[if (std.mem.findScalarLast(u8, code[0..at], ' ')) |space| space + 1 else 0..at];
        };
        const name = project orelse continue;
        if (std.mem.find(u8, code, name)) |at| {
            if (std.mem.startsWith(u8, code[at + name.len ..], ".deinit()")) project = null;
        }
        if (std.mem.find(u8, code, "openShared(") != null) return number;
    }
    return null;
}

/// What `finds` says of every source file but the exempt ones: how many files have such a line.
fn count(comptime finds: fn ([]const u8) ?usize, comptime advice: []const u8) !usize {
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
        const line = finds(source) orelse continue;
        offenders += 1;
        std.debug.print("src/{s}:{d}: " ++ advice ++ "\n", .{ entry.path, line });
    }
    try std.testing.expect(scanned > 100);
    return offenders;
}

test "every test reads a harness's pixels through Harness.readback, which refuses a frame that was not drawn" {
    try expectEqual(@as(?usize, 2), directRead("a;\n    headless.readback(gpa, i, d, q, &self.harness.target);\n"));
    try expectEqual(@as(?usize, 1), directRead("&fixture.harness().target,"));
    try expectEqual(@as(?usize, null), directRead("corners.encode(encoder, harness.target.view, shape); // harness.target\n"));
    try expectEqual(@as(usize, 0), try count(directRead, "read the picture with harness.readback(allocator)"));
}

// A test that is skipped for want of a window left its project's file watcher
// running over freed memory, and the next tests of the process died of it.
test "a test that opens its window after its project closes the project when there is no window" {
    const opens = "fn create() !*Editor {\n    self.session = try ops.Session.open(gpa, io, root);\n";
    try expectEqual(@as(?usize, 3), leavesProjectOpen(opens ++ "    self.harness = try harness_mod.openShared(gpa, 1, 1);\n"));
    try expectEqual(@as(?usize, null), leavesProjectOpen(opens ++ "    errdefer self.session.deinit();\n    self.harness = try harness_mod.openShared(gpa, 1, 1);\n"));
    try expectEqual(@as(?usize, null), leavesProjectOpen(opens ++ "}\ntest \"another\" {\n    var harness = try harness_mod.openShared(gpa, 1, 1);\n"));
    try expectEqual(@as(usize, 0), try count(leavesProjectOpen, "open the window before the project, or `errdefer session.deinit()`"));
}
