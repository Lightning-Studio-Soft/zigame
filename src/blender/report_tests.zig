//! What a job answered (`report.zig`): the markers found among Blender's
//! chatter, the last pair winning, and a check's JSON read into findings.
const std = @import("std");
const report = @import("report.zig");
const api = @import("../ops/api.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "find takes the JSON between the last marker pair, trimmed, and nothing when a marker is missing" {
    const stdout = "Blender 5.2.2 (hash abc)\nRead blend: hero.blend\nZIGAME_RESULT_BEGIN\n{\"first\": 1}\nZIGAME_RESULT_END\nsome print\r\nZIGAME_RESULT_BEGIN\r\n  {\"ok\": true, \"n\": 2}  \r\nZIGAME_RESULT_END\r\nBlender quit\n";
    try expectEqualStrings("{\"ok\": true, \"n\": 2}", report.find(stdout).?);
    try expect(report.find("no markers at all") == null);
    try expect(report.find("ZIGAME_RESULT_BEGIN\n{\"cut\": true}\n") == null);
    try expectEqualStrings("", report.find("ZIGAME_RESULT_BEGIN\nZIGAME_RESULT_END").?);
    try expect(report.isJson(allocator, "{\"ok\": true}"));
    try expect(!report.isJson(allocator, "{not json"));
}

test "read turns a check's JSON into ok, findings on the file and renders; a document that is not an object is one finding" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = try report.read(arena,
        \\{"ok": false, "triangles": 31000, "renders": ["arms_up.png", "squat.png"],
        \\ "findings": [{"severity": "err", "message": "31000 triangles, over the budget"},
        \\              {"severity": "warn", "message": "2 loose parts"},
        \\              {"severity": "info", "message": "3 n-gons"},
        \\              {"message": "no severity given"},
        \\              "not an object"]}
    , "art/hero.blend");
    try expect(!read.ok);
    try expectEqual(@as(usize, 4), read.findings.len);
    try expectEqual(api.Severity.err, read.findings[0].severity);
    try expectEqualStrings("31000 triangles, over the budget", read.findings[0].message);
    try expectEqualStrings("art/hero.blend", read.findings[0].path.?);
    try expectEqual(api.Severity.warn, read.findings[1].severity);
    try expectEqual(api.Severity.info, read.findings[2].severity);
    try expectEqual(api.Severity.warn, read.findings[3].severity);
    try expectEqual(@as(usize, 2), read.renders.len);
    try expectEqualStrings("squat.png", read.renders[1]);

    const bare = try report.read(arena, "{\"triangles\": 12}", "art/x.blend");
    try expect(!bare.ok);
    try expectEqual(@as(usize, 0), bare.findings.len);
    const green = try report.read(arena, "{\"ok\": true}", "art/x.blend");
    try expect(green.ok);
    const broken = try report.read(arena, "not json", "art/x.blend");
    try expect(!broken.ok);
    try expectEqual(@as(usize, 1), broken.findings.len);
    try expect(std.mem.indexOf(u8, broken.findings[0].message, "JSON") != null);
    const list = try report.read(arena, "[1, 2]", "art/x.blend");
    try expect(!list.ok);
    try expectEqual(@as(usize, 1), list.findings.len);
}

test "tail keeps the last lines of a long output" {
    try expectEqualStrings("short", report.tail("short", 100));
    try expectEqualStrings("three\nfour", report.tail("one\ntwo\nthree\nfour", 11));
    try expectEqualStrings("efgh", report.tail("abcdefgh", 4));
}
