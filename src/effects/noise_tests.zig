//! The curling air: smooth, about one long, and with nowhere to pile up.
const std = @import("std");
const noise = @import("noise.zig");
const random = @import("random.zig");
const testing = std.testing;

fn placeOf(index: u32) [3]f32 {
    return .{
        random.number(3, index, 0) * 40 - 20,
        random.number(3, index, 1) * 40 - 20,
        random.number(3, index, 2) * 40 - 20,
    };
}

test "effects: the curl is about one long and leans no way" {
    var length: f64 = 0;
    var sum: [3]f64 = .{ 0, 0, 0 };
    const count = 4000;
    for (0..count) |index| {
        const air = noise.curl(placeOf(@intCast(index)), 0.3, 11, 1);
        length += @sqrt(air[0] * air[0] + air[1] * air[1] + air[2] * air[2]);
        for (&sum, air) |*total, lane| total.* += lane;
    }
    try testing.expect(length / count > 0.8 and length / count < 1.25);
    for (sum) |total| try testing.expect(@abs(total / count) < 0.06);
}

test "effects: the curl neither gathers nor empties: as much flows out of a small box as in" {
    const step: f32 = 0.01;
    for (0..300) |index| {
        const at = placeOf(@intCast(index));
        var out: f32 = 0;
        var speed: f32 = 0;
        for (0..3) |lane| {
            var ahead = at;
            var behind = at;
            ahead[lane] += step;
            behind[lane] -= step;
            const front = noise.curl(ahead, 0.7, 5, 1)[lane];
            const back = noise.curl(behind, 0.7, 5, 1)[lane];
            out += (front - back) / (2 * step);
            speed += @abs(front);
        }
        try testing.expect(@abs(out) < 0.15 + speed * 0.05);
    }
}

test "effects: the slope is the noise's real slope and has no seam at a cell's edge" {
    for (0..200) |index| {
        var at = placeOf(@intCast(index));
        at[0] = @round(at[0]);
        const before = noise.slope(.{ at[0] - 1e-3, at[1], at[2] }, 9);
        const after = noise.slope(.{ at[0] + 1e-3, at[1], at[2] }, 9);
        for (before, after) |left, right| try testing.expectApproxEqAbs(left, right, 0.03);
    }
}

test "effects: a place past every world is not a crash" {
    const far = noise.curl(.{ 3e12, -4e30, 1e9 }, 0, 1, 3);
    for (far) |lane| try testing.expect(std.math.isFinite(lane));
}
