//! `manifest.diagnose`: a hand-edited `project.json` that does not parse is answered with the line and column to fix. It once said
//! only `UnexpectedToken`.
const std = @import("std");
const manifest = @import("manifest.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn expectProblem(json: []const u8, line: u64, needle: []const u8) !void {
    const problem = (try manifest.diagnose(allocator, json)) orelse return error.NoProblemFound;
    defer allocator.free(problem.message);
    if (problem.line != line or std.mem.indexOf(u8, problem.message, needle) == null) {
        std.debug.print("\nline {d} column {d}: {s}\n  wanted line {d} and \"{s}\"\n", .{ problem.line, problem.column, problem.message, line, needle });
    }
    try expectEqual(line, problem.line);
    try expect(problem.column >= 1);
    try expect(std.mem.indexOf(u8, problem.message, needle) != null);
}

test "a manifest parse accepts has no problem" {
    try expect((try manifest.diagnose(allocator, "{\"name\":\"ok\",\"gravity\":[0,-12,0]}")) == null);
}

test "what is wrong in a project.json is told by its line, and quoted" {
    // Each file begins with `{`, and its `name`.
    for ([_]struct { rest: []const u8, line: u64, says: []const u8 }{
        .{ .rest = ",\n  \"engine\": \"0.1.0\",\n  \"gravity\": \"down\"\n}", .line = 4, .says = "\"gravity\": \"down\"" },
        // The comma before it is missing.
        .{ .rest = "\n  \"engine\": \"0.1.0\"\n}", .line = 3, .says = "\"engine\"" },
        // A width of 0 parses, and `Window.validate` refuses it.
        .{ .rest = ",\n  \"window\": { \"width\": 0 }\n}", .line = 3, .says = "window" },
        .{ .rest = ",\n  \"publish\": { \"include\": [\"../secret.env\"] }\n}", .line = 3, .says = "include with paths in the project" },
        .{ .rest = ",\n  \"physics\": \"4d\"\n}", .line = 3, .says = "physics" },
    }) |case| {
        errdefer std.debug.print("in the file with \"{s}\"\n", .{case.says});
        const json = try std.mem.concat(allocator, u8, &.{ "{\n  \"name\": \"chk\"", case.rest });
        defer allocator.free(json);
        try expectProblem(json, case.line, case.says);
    }
}

test "a project of a newer zigame names both numbers on its number's line, also with a key in it twice" {
    const json =
        \\{
        \\  "//": "the game",
        \\  "//": "and its window",
        \\  "zigame_project": 99,
        \\  "name": "chk"
        \\}
    ;
    try expectProblem(json, 4, "its zigame_project is 99, and this one reads up to 1");
}
