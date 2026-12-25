//! The curves, the gradients and the colours of an effect file.
const std = @import("std");
const curve = @import("curve.zig");
const Curve = curve.Curve;
const Gradient = curve.Gradient;
const testing = std.testing;

test "effects: a curve goes through its keys and never past them" {
    const hump = Curve.even(&.{ 0, 1, 0 });
    try testing.expectEqual(@as(f32, 0), hump.sample(0));
    try testing.expectEqual(@as(f32, 1), hump.sample(0.5));
    try testing.expectEqual(@as(f32, 0), hump.sample(1));
    const steep = Curve.even(&.{ 0, 0, 5, 5, 5, 1 });
    var along: f32 = -0.5;
    while (along < 1.5) : (along += 0.01) {
        try testing.expect(hump.sample(along) >= 0 and hump.sample(along) <= 1);
        try testing.expect(steep.sample(along) >= 0 and steep.sample(along) <= 5);
    }
    // A flat stretch stays flat.
    try testing.expectApproxEqAbs(@as(f32, 5), steep.sample(0.5), 1e-5);
}

test "effects: two keys at one place are a jump" {
    var jump: Curve = .{ .count = 4 };
    jump.keys[0] = .{ .at = 0, .value = 1 };
    jump.keys[1] = .{ .at = 0.5, .value = 1 };
    jump.keys[2] = .{ .at = 0.5, .value = 0 };
    jump.keys[3] = .{ .at = 1, .value = 0 };
    try testing.expectApproxEqAbs(@as(f32, 1), jump.sample(0.499), 1e-3);
    try testing.expectEqual(@as(f32, 0), jump.sample(0.5));
    try testing.expectEqual(@as(f32, 0), jump.sample(0.501));
}

test "effects: a curve that is one number says so, and its area is that number" {
    const flat = Curve.flat(3);
    try testing.expectEqual(@as(?f32, 3), flat.constant());
    try testing.expectApproxEqAbs(@as(f32, 3), flat.area(), 1e-4);
    const ramp = Curve.even(&.{ 0, 1 });
    try testing.expectEqual(@as(?f32, null), ramp.constant());
    try testing.expectApproxEqAbs(@as(f32, 0.5), ramp.area(), 1e-4);
    try testing.expectEqual(@as(f32, 1), ramp.highest());
}

test "effects: a baked table reads as the curve does" {
    const shape = Curve.even(&.{ 0.2, 1, 0.4, 0 });
    var table: [curve.table_size]f32 = undefined;
    shape.bake(&table);
    for (0..200) |step| {
        const along = @as(f32, @floatFromInt(step)) / 199.0;
        const place = along * (curve.table_size - 1);
        const low: usize = @min(@as(usize, @intFromFloat(place)), curve.table_size - 2);
        const share = place - @as(f32, @floatFromInt(low));
        const read = table[low] + (table[low + 1] - table[low]) * share;
        try testing.expectApproxEqAbs(shape.sample(along), read, 0.01);
    }
}

test "effects: a gradient runs straight between its stops" {
    const fade = Gradient.even(&.{ .{ 1, 0, 0, 1 }, .{ 0, 0, 1, 0 } });
    const middle = fade.sample(0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), middle[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), middle[2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), middle[3], 1e-5);
    const nothing: Gradient = .{};
    try testing.expectEqual(curve.white, nothing.sample(0.3));
}

test "effects: a colour's text reads back as the colour, and nonsense is refused" {
    const orange = curve.parseHex("#ff7a1a").?;
    try testing.expectApproxEqAbs(@as(f32, 1), orange[0], 1e-6);
    try testing.expect(orange[1] > 0.18 and orange[1] < 0.21);
    try testing.expectEqual(@as(f32, 1), orange[3]);
    var buffer: [9]u8 = undefined;
    try testing.expectEqualStrings("#ff7a1a", curve.hexOf(orange, &buffer).?);
    try testing.expectEqualStrings("#ff7a1a80", curve.hexOf(curve.parseHex("#ff7a1a80").?, &buffer).?);
    try testing.expectEqual(curve.parseHex("#ffffff").?, curve.parseHex("#fff").?);
    // Light past white has no such text.
    try testing.expectEqual(@as(?[]const u8, null), curve.hexOf(.{ 4, 1, 0, 1 }, &buffer));
    for ([_][]const u8{ "", "#", "ff7a1a", "#ff7a1", "#ggg", "#ff7a1a8" }) |nonsense| {
        try testing.expectEqual(@as(?curve.Color, null), curve.parseHex(nonsense));
    }
}

test "effects: recolouring makes the main colour the new one, and keeps white white and dark dark" {
    const orange = curve.parseHex("#ff7a1a").?;
    const blue = curve.parseHex("#2a6bff").?;
    // To the last bit: what is nearly white is no `#ffffff`, and a file says so.
    for ([_]curve.Color{ blue, curve.white, orange, curve.parseHex("#2a8cff").? }) |to| {
        for ([_]curve.Color{ orange, curve.white, curve.parseHex("#38373b").?, curve.parseHex("#2a8cff").? }) |from| {
            try testing.expectEqual(to, curve.recolor(from, from, to, curve.brightest_light));
        }
    }
    // The white-hot core stays without a hue.
    const core = curve.recolor(curve.white, orange, blue, curve.brightest_light);
    try testing.expectApproxEqAbs(core[0], core[2], 0.02);
    // A dark red ember becomes a dark blue one, about as dark.
    const ember = curve.recolor(curve.parseHex("#5a1400").?, orange, blue, curve.brightest_light);
    try testing.expect(ember[2] > ember[0] * 3);
    try testing.expect(ember[2] < 0.2);
    // The colour it was made with changes nothing at all.
    const same = curve.recolor(.{ 3, 1, 0.2, 0.7 }, orange, orange, curve.brightest_light);
    try testing.expectEqual(curve.Color{ 3, 1, 0.2, 0.7 }, same);
}

test "effects: a grey main colour takes the new hue" {
    const grey = curve.parseHex("#808080").?;
    const green = curve.parseHex("#20c040").?;
    const out = curve.recolor(grey, grey, green, curve.brightest_light);
    try testing.expect(out[1] > out[0] * 2 and out[1] > out[2] * 2);
}

test "effects: ice is a shade of blue and blood one of red, but nothing is a shade of white" {
    for ([_]struct { one: []const u8, other: []const u8, is: bool }{
        .{ .one = "#9fdcff", .other = "#3a8bff", .is = true },
        .{ .one = "#a00c12", .other = "#ff3322", .is = true },
        .{ .one = "#6a3ab8", .other = "#ff3322", .is = false },
        .{ .one = "#ff8c1e", .other = "#ff3322", .is = false },
        .{ .one = "#ffe6a0", .other = "#ffffff", .is = false },
        .{ .one = "#38373b", .other = "#38373b", .is = false },
    }) |row| {
        errdefer std.debug.print("{s} and {s}\n", .{ row.one, row.other });
        const one = curve.parseHex(row.one).?;
        const other = curve.parseHex(row.other).?;
        try testing.expectEqual(row.is, curve.isShadeOf(one, other));
        try testing.expectEqual(row.is, curve.isShadeOf(other, one));
    }
}

test "effects: between two colours lies one of both hues, and grey has no hue" {
    for ([_]struct { one: []const u8, other: []const u8, between: []const u8, apart: ?f32 }{
        .{ .one = "#ffe14a", .other = "#3ee05a", .between = "#b4e253", .apart = 48.1 },
        .{ .one = "#3a8bff", .other = "#ff3322", .between = "#b379a1", .apart = 131.8 },
        .{ .one = "#3a8bff", .other = "#ffffff", .between = "#9fc7ff", .apart = null },
        .{ .one = "#c8d2e0", .other = "#8c9098", .between = "#aab0bb", .apart = null },
        .{ .one = "#2a8cff", .other = "#2a8cff", .between = "#2a8cff", .apart = 0 },
    }) |row| {
        errdefer std.debug.print("{s} and {s}\n", .{ row.one, row.other });
        const one = curve.parseHex(row.one).?;
        const other = curve.parseHex(row.other).?;
        const wanted = curve.parseHex(row.between).?;
        for ([_]curve.Color{ curve.between(one, other), curve.between(other, one) }) |made| {
            for (made, wanted) |is, was| try testing.expectApproxEqAbs(was, is, 0.01);
            // One that a file can hold.
            var buffer: [9]u8 = undefined;
            try testing.expect(curve.hexOf(made, &buffer) != null);
        }
        const apart = curve.huesApart(one, other) orelse {
            try testing.expect(row.apart == null);
            continue;
        };
        try testing.expectApproxEqAbs(row.apart.?, apart, 0.2);
    }
}

test "effects: no colour turns brighter than its field may be, and none darker than black" {
    var colors: [8]curve.Color = undefined;
    for (&colors, [_][]const u8{ "#000000", "#0a0908", "#33302e", "#aaa59e", "#ffd700", "#ff2a1a", "#2a6bff", "#ffffff" }) |*color, text| color.* = curve.parseHex(text).?;
    // Smoke is as bright as 1 at most, and light as 64. (Grey smoke that
    // turned golden had a red of 1.0000004, which no file may have.)
    for ([_]f32{ 1, curve.brightest_light }) |most| for (&colors) |*color| for (&colors) |*from| for (&colors) |*to| {
        // A colour that nothing turns stays as it is.
        if (std.mem.eql(f32, from, to)) continue;
        const out = curve.recolor(color.*, from.*, to.*, most);
        for (out[0..3]) |lane| {
            errdefer std.debug.print("{any} turned from {any} to {any} is {any}\n", .{ color.*, from.*, to.*, out });
            try testing.expect(lane >= 0 and lane <= most);
        }
    };
}
