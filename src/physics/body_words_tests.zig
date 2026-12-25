//! Every kind of mistake in a body file has its sentence (`body_words.zig`),
//! and the sentence names what to change.
const std = @import("std");
const climb = @import("../animation/climb_fixture.zig");
const math = @import("../math/vec.zig");
const body_plan = @import("body_plan.zig");
const body_words = @import("body_words.zig");
const skeleton_body = @import("skeleton_body.zig");

const allocator = std.testing.allocator;

const wrong =
    \\{"parts": [
    \\  {"bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.28, "depth": 0.18, "mass": 9},
    \\  {"bone": "LeftTigh", "from": [0.1, 0.9, 0], "to": [0.1, 0.55, 0], "radius": 0.06, "mass": 7},
    \\  {"bone": "RightThigh", "from": [-0.1, 0.9, 0], "to": [-0.1, 0.55, 0], "radius": 0.06, "mass": 0.2, "bend": [40, -10]},
    \\  {"bone": "RightThigh", "from": [-0.1, 0.9, 0], "to": [-0.1, 0.55, 0], "radius": 0.06, "mass": 7},
    \\  {"bone": "RightShin", "from": [-0.1, 0.4, 0], "to": [-0.1, 0.1, 0], "mass": 3},
    \\  {"bone": "Body", "from": [0, 0.1, 0], "to": [0, 0.3, 0], "radius": 0.1, "mass": 5},
    \\  {"bone": "LeftShin", "from": [10, 45, 0], "to": [10, 12, 0], "radius": 5, "mass": 3},
    \\  {"from": [0, 0.1, 0], "to": [0, 0.3, 0], "radius": 0.1, "mass": 5}
    \\], "ignore": [{"part": "Hips", "other": "LeftShin"}, {"part": "Hips", "other": "Spine"}, {"part": "Neck", "other": "Hips"}]}
;

test "each mistake in a body file is said with what to change" {
    var body: skeleton_body.Body = .{};
    var diag: skeleton_body.Diag = .{};
    try skeleton_body.parse(allocator, wrong, &body, &diag);
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const rest = try body_plan.restOf(allocator, &model, math.identity());
    defer allocator.free(rest);
    var problems: std.ArrayList(body_plan.Problem) = .empty;
    defer problems.deinit(allocator);
    var plan = try body_plan.put(allocator, &model, rest, &body, &problems);
    defer plan.deinit(allocator);

    const expected = [_]struct { body_plan.Problem.Kind, bool, u32, []const u8 }{
        .{ .no_bone, true, 3, "the model has no bone \"LeftTigh\" (did you mean \"LeftThigh\"?): its part is left out" },
        .{ .twice, true, 5, "two parts are for \"RightThigh\": the first is used" },
        .{ .no_size, true, 6, "the part of \"RightShin\" has no size: it needs a radius; it is left out" },
        .{ .no_bone, true, 9, "part 8 names no bone: it is left out" },
        .{ .apart, false, 7, "no part is above \"Body\", so it hangs from \"Hips\": give the bone that joins them a part" },
        .{ .backwards, false, 4, "\"RightThigh\" has a range the wrong way round: the least angle comes first" },
        .{ .weight, false, 4, "\"RightThigh\" weighs 0.20 kg and \"Hips\" above it 9.00 kg: more than twenty times apart, and the joint gives" },
        .{ .far, false, 8, "the part of \"LeftShin\" is not where its bone is: from and to are places on the model at rest, in metres" },
        .{ .no_pair, false, 10, "ignore names \"Spine\", which has no part: the pair is left as it is" },
        .{ .no_pair, false, 10, "ignore names \"Neck\", which has no part: the pair is left as it is" },
    };
    try std.testing.expectEqual(expected.len, problems.items.len);
    for (expected, problems.items) |want, problem| {
        var buffer: [body_words.capacity]u8 = undefined;
        try std.testing.expectEqualStrings(want[3], body_words.write(&buffer, &model, &body, problem));
        try std.testing.expectEqual(want[0], problem.kind);
        try std.testing.expectEqual(want[1], body_words.isError(problem.kind));
        try std.testing.expectEqual(want[2], skeleton_body.lineOf(wrong, body_words.tableOf(problem.kind), problem.row).?);
    }
}

test "a row's line is found past braces and quotes inside its strings" {
    const text =
        \\{
        \\  "ignore": [ {"part": "a{\"[", "other": "parts"} ],
        \\  "parts": [
        \\    {"bone": "x}]", "from": [0, 0, 0]},
        \\
        \\    {"bone": "y"}
        \\  ]
        \\}
    ;
    try std.testing.expectEqual(2, skeleton_body.lineOf(text, "ignore", 0).?);
    try std.testing.expectEqual(null, skeleton_body.lineOf(text, "ignore", 1));
    try std.testing.expectEqual(4, skeleton_body.lineOf(text, "parts", 0).?);
    try std.testing.expectEqual(6, skeleton_body.lineOf(text, "parts", 1).?);
    try std.testing.expectEqual(null, skeleton_body.lineOf("{\"parts\": [{\"bone\": \"\\", "parts", 1));
}
