//! The compiler's output as `path:line: error:` diagnostics (D30 (4)).
const std = @import("std");
const diagnostics = @import("diagnostics.zig");
const api = @import("../ops/api.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// What `zig build-lib` printed for an undeclared name on Windows (captured
/// 2026-09-26): the location, the excerpt, the caret.
const windows_output =
    "src\\root.zig:18:23: error: use of undeclared identifier 'undefined_name'\r\n" ++
    "    return table[0] + undefined_name;\r\n" ++
    "                      ^~~~~~~~~~~~~~\r\n";

test "an error in the project's code becomes a project-relative path, a line and the message" {
    const found = try diagnostics.parse(std.testing.allocator, windows_output, "D:\\games\\wobble");
    defer diagnostics.free(std.testing.allocator, found);
    try expectEqual(@as(usize, 1), found.len);
    try expectEqual(api.Severity.err, found[0].severity);
    try expectEqualStrings("src/root.zig", found[0].path.?);
    try expectEqual(@as(?u32, 18), found[0].line);
    try expectEqualStrings("use of undeclared identifier 'undefined_name'", found[0].message);
}

test "a note is an info line, a drive letter is part of the path, and an absolute path inside the project is made relative" {
    const output =
        "D:\\games\\wobble\\src\\motion.zig:4:9: error: expected type 'f32', found 'bool'\n" ++
        "C:\\zig\\lib\\std\\math.zig:120:5: note: parameter type declared here\n" ++
        "error: 1 compilation errors\n";
    const found = try diagnostics.parse(std.testing.allocator, output, "d:\\games\\wobble");
    defer diagnostics.free(std.testing.allocator, found);
    try expectEqual(@as(usize, 3), found.len);
    try expectEqualStrings("src/motion.zig", found[0].path.?);
    try expectEqual(@as(?u32, 4), found[0].line);
    try expectEqual(api.Severity.info, found[1].severity);
    try expectEqualStrings("C:/zig/lib/std/math.zig", found[1].path.?);
    try expectEqual(@as(?u32, 120), found[1].line);
    try expect(found[2].path == null);
    try expectEqualStrings("1 compilation errors", found[2].message);
}

test "a failed build always says something, even when nothing it printed is recognised" {
    const found = try diagnostics.parseFailure(std.testing.allocator, "\n  lld: linker exploded\nmore\n", "/p", "fallback");
    defer diagnostics.free(std.testing.allocator, found);
    try expectEqual(@as(usize, 1), found.len);
    try expectEqual(api.Severity.err, found[0].severity);
    try expectEqualStrings("lld: linker exploded", found[0].message);

    const silent = try diagnostics.parseFailure(std.testing.allocator, "", "/p", "the compiler failed and printed nothing");
    defer diagnostics.free(std.testing.allocator, silent);
    try expectEqualStrings("the compiler failed and printed nothing", silent[0].message);
}

test "excerpts, carets and a colon inside a message are not locations" {
    try expect(diagnostics.parseLine("    const x: u8 = 300;") == null);
    try expect(diagnostics.parseLine("                  ^~~") == null);
    try expect(diagnostics.parseLine("") == null);
    const tricky = diagnostics.parseLine("src/a.zig:1:2: error: expected ':' here: error: twice").?;
    try expectEqualStrings("src/a.zig", tricky.path.?);
    try expectEqualStrings("expected ':' here: error: twice", tricky.message);
}

test "at most max_diagnostics lines are kept from a flood" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    for (0..diagnostics.max_diagnostics * 2) |index| {
        try output.print(std.testing.allocator, "src/root.zig:{d}:1: error: number {d}\n", .{ index + 1, index });
    }
    const found = try diagnostics.parse(std.testing.allocator, output.items, "/p");
    defer diagnostics.free(std.testing.allocator, found);
    try expectEqual(diagnostics.max_diagnostics, found.len);
}
