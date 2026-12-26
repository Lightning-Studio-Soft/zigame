//! `manifest.diagnose`: a hand-edited `project.json` that does not parse is
//! answered with the line and column to fix, not "not a valid manifest".
//! The Phase 12 gate found it (gate12 step 8): a mistyped gravity made the
//! project refuse to open and `zigame check` printed only
//! `invalid project.json (UnexpectedToken)` — the one command an agent runs to
//! read its own edits back could not say which edit was wrong.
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

test "a value of the wrong kind names its line and quotes it" {
    const json =
        \\{
        \\  "name": "chk",
        \\  "engine": "0.1.0",
        \\  "gravity": "down"
        \\}
    ;
    try expectProblem(json, 4, "\"gravity\": \"down\"");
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

test "broken JSON names the line it breaks on" {
    const json =
        \\{
        \\  "name": "chk"
        \\  "engine": "0.1.0"
        \\}
    ;
    try expectProblem(json, 3, "\"engine\"");
}

test "a value that parses but is refused names its key's line" {
    // A width of 0 is a valid `u32`, so the JSON parses; `Window.validate`
    // refuses it. The problem points at the `window` key, and says why.
    const json =
        \\{
        \\  "name": "chk",
        \\  "window": { "width": 0 }
        \\}
    ;
    try expectProblem(json, 3, "window");
}

test "a path out of the project under publish names its line, and says that it is include's" {
    const json =
        \\{
        \\  "name": "chk",
        \\  "publish": { "include": ["../secret.env"] }
        \\}
    ;
    try expectProblem(json, 3, "include with paths in the project");
}

test "an unknown physics mode names the physics line" {
    const json =
        \\{
        \\  "name": "chk",
        \\  "physics": "4d"
        \\}
    ;
    try expectProblem(json, 3, "physics");
}
