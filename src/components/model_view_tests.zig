//! A 3D model on a screen, as its file says it: `model_view.zig`.
const std = @import("std");
const model_view = @import("model_view.zig");

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "components.model_view: a turn is said between -180 and 180, to the hundredth" {
    for ([_][2]f64{
        .{ 0, 0 },      .{ 25, 25 },         .{ -25, -25 },       .{ 190, -170 }, .{ -190, 170 },
        .{ 360, 0 },    .{ 3605, 5 },        .{ -725, -5 },       .{ 540, -180 }, .{ -180, -180 },
        .{ 180, -180 }, .{ 179.99, 179.99 }, .{ 12.3456, 12.35 },
    }) |case| try std.testing.expectApproxEqAbs(case[1], model_view.wrapped(case[0]), 1e-9);
}

test "components.model_view: a turn that is said again is the same turn, half way round too" {
    // A hand that rests turns nothing: what it asks for is what is there already.
    for ([_]f64{ 179.996, 180, 180.004, -180.004, 0.005, 1e9 }) |degrees| {
        const turn = model_view.wrapped(degrees);
        try expectEqual(turn, model_view.wrapped(turn));
    }
}

test "components.model_view: what is no number is no turn" {
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |degrees| {
        try expectEqual(@as(f64, 0), model_view.wrapped(degrees));
    }
}

test "components.model_view: its four lines are kept as they are given, each in its own place" {
    var view = model_view.ModelView{};
    view.setModel("assets/models/{item.model}.glb");
    view.setEntity("Hero");
    view.setClip("Idle");
    view.setBind("screen.turn");
    try expectEqualStrings("assets/models/{item.model}.glb", view.getModel());
    try expectEqualStrings("Hero", view.getEntity());
    try expectEqualStrings("Idle", view.getClip());
    try expectEqualStrings("screen.turn", view.getBind());
    view.setEntity("");
    try expectEqualStrings("", view.getEntity());
    try expectEqualStrings("assets/models/{item.model}.glb", view.getModel());
}
