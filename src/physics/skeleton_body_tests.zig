//! A character's body file (`skeleton_body.zig`): read, written, refused.
const std = @import("std");
const skeleton_body = @import("skeleton_body.zig");

const Body = skeleton_body.Body;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const two_parts =
    \\{
    \\  "parts": [
    \\    {"bone":"Hips","shape":"box","from":[0, 0.93, 0],"to":[0, 1.07, 0],"width":0.28,"depth":0.18,"mass":9.5},
    \\    {"bone":"LeftShin","from":[0.1, 0.45, 0],"to":[0.1, 0.12, 0],"radius":0.05,"mass":3,"bend":[0, 140],"twist":[-5, 5]}
    \\  ],
    \\  "ignore": [
    \\    {"part":"LeftShin","other":"Hips"}
    \\  ]
    \\}
    \\
;

test "a body file reads and writes back byte for byte" {
    var body: Body = .{};
    var diag: skeleton_body.Diag = .{};
    try skeleton_body.parse(allocator, two_parts, &body, &diag);
    try expectEqual(2, body.list().len);
    try expectEqualStrings("LeftShin", body.list()[1].getBone());
    try expectEqual(skeleton_body.Shape.capsule, body.list()[1].shape);
    try expectEqual(140, body.list()[1].bend[1]);
    try expectEqual(1, body.find("LeftShin").?);
    try expectEqual(null, body.find("Tail"));
    try expectEqual(12.5, body.mass());
    const again = try skeleton_body.encode(allocator, &body);
    defer allocator.free(again);
    try expectEqualStrings(two_parts, again);
}

test "a body with nothing to ignore says nothing of it" {
    var body: Body = .{ .part_count = 1 };
    try std.testing.expect(body.parts[0].setBone("Hips"));
    const text = try skeleton_body.encode(allocator, &body);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "ignore") == null);
    // A name too long to keep is refused, not cut.
    try std.testing.expect(!body.parts[0].setBone(&@as([64]u8, @splat('x'))));
    try expectEqualStrings("Hips", body.parts[0].getBone());
}

test "a broken body file says what is wrong with it" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{", "not valid JSON" },
        .{ "[]", "expected a JSON object" },
        .{ "{\"bones\": []}", "bones" },
        .{ "{\"parts\": [{\"bone\": \"Hips\", \"mas\": 3}]}", "mas" },
        .{ "{\"parts\": [{\"bone\": \"Hips\", \"mass\": -3}]}", "mass" },
        .{ "{\"parts\": [{\"bone\": \"Hips\", \"shape\": \"cone\"}]}", "cone" },
        .{ "{\"parts\": [{\"bone\": \"Hips\", \"from\": [123456789012345678901234567890, 0, 0]}]}", "from must be between -100000 and 100000" },
        .{ "{\"parts\": [{\"bone\": \"Hips\", \"to\": [0, 0, -100001]}]}", "to must be between" },
        .{ "{\"parts\": [{\"bone\": \"Hips\", \"bend\": [0, 181]}]}", "bend must be between -180 and 180" },
    };
    for (cases) |case| {
        var body: Body = .{};
        var diag: skeleton_body.Diag = .{};
        if (skeleton_body.parse(allocator, case[0], &body, &diag)) |_| {
            std.debug.print("read without a word: {s}\n", .{case[0]});
            return error.TestUnexpectedResult;
        } else |_| {}
        if (std.mem.indexOf(u8, diag.message(), case[1]) == null) {
            std.debug.print("{s}: \"{s}\" does not name \"{s}\"\n", .{ case[0], diag.message(), case[1] });
            return error.TestUnexpectedResult;
        }
    }
}

test "the file of a model, and the model of a file" {
    var buffer: [128]u8 = undefined;
    try expectEqualStrings("assets/hero.glb.body.json", skeleton_body.pathFor(&buffer, "assets/hero.glb").?);
    try expectEqualStrings("assets/hero.glb", skeleton_body.modelOf("assets/hero.glb.body.json").?);
    try expectEqual(null, skeleton_body.modelOf("assets/hero.glb"));
    try expectEqual(null, skeleton_body.modelOf(".body.json"));
    var tiny: [8]u8 = undefined;
    try expectEqual(null, skeleton_body.pathFor(&tiny, "assets/hero.glb"));
}
