//! Where a light has just become another one, all at once, or goes somewhere, or a door lets it in or out (docs/RENDERING.md →
//! "What is far away"): as far as it goes the picture forgets the light it knew within half a second, and everywhere else that
//! stays as it is.
//! And in a list of its own where light changes bit by bit, for a thing moves or a lamp grows dim: there it forgets sooner than
//! where nothing does.
const std = @import("std");

/// `ProbeFarView.leaps` in light_far_view.wgsl.
pub const most = 8;
/// Seconds after a light has leapt until most of what was known of it is gone.
const seconds = 1.5;
/// How much farther than its own light what that lit throws it on.
const carries = 2;
/// How far the light of a sky goes.
pub const everywhere = 1.0e6;

/// The same after something has moved, for there what was known goes more slowly.
pub const stirs_last = 6;

pub const Leaps = struct {
    all: [most]Leap = @splat(.{}),
    lasts: f32 = seconds,

    const Leap = struct { at: [3]f32 = @splat(0), reach: f32 = 0, left: f32 = 0 };

    /// A light at `at` that goes `reach` metres far is another one from the next picture on.
    pub fn add(self: *Leaps, at: [3]f32, reach: f32) void {
        const now = Leap{ .at = at, .reach = reach * carries, .left = std.math.inf(f32) };
        var free: ?*Leap = null;
        var nearest = &self.all[0];
        for (&self.all) |*known| {
            if (known.left <= 0) {
                free = free orelse known;
                continue;
            }
            const off = apart(known.at, at);
            // The same light, a step farther on.
            if (off <= now.reach / 4 and known.reach <= now.reach * 1.25) {
                known.* = now;
                return;
            }
            if (off < apart(nearest.at, at)) nearest = known;
        }
        if (free) |place| {
            place.* = now;
        } else {
            nearest.reach = @max(nearest.reach, apart(nearest.at, at) + now.reach);
            nearest.left = now.left;
        }
    }

    fn apart(one: [3]f32, other: [3]f32) f32 {
        var sum: f32 = 0;
        for (one, other) |a, b| sum += (a - b) * (a - b);
        return @sqrt(sum);
    }

    /// For the next picture, `passed` seconds after the one before: the middle of each and how far it goes, 0 past the last.
    pub fn next(self: *Leaps, passed: f32) [most][4]f32 {
        var told: [most][4]f32 = @splat(@splat(0));
        var count: usize = 0;
        for (&self.all) |*leap| {
            leap.left = @min(leap.left - passed, self.lasts);
            if (leap.left <= 0) continue;
            told[count] = leap.at ++ .{leap.reach};
            count += 1;
        }
        return told;
    }

    /// All there is stands so much farther on.
    pub fn shift(self: *Leaps, by: [3]f64) void {
        for (&self.all) |*leap| for (&leap.at, by) |*at, metres| {
            at.* = @floatCast(at.* + metres);
        };
    }
};

const testing = std.testing;

test "light_leaps: what goes somewhere is one light, and the last of many are joined" {
    var leaps = Leaps{};
    // Carried for ten seconds: it has one place, that of now, and is gone soon after it stopped.
    for (0..600) |step| {
        leaps.add(.{ @as(f32, @floatFromInt(step)) / 40, 1, 0 }, 8);
        const told = leaps.next(1.0 / 60.0);
        try testing.expectEqual([4]f32{ @as(f32, @floatFromInt(step)) / 40, 1, 0, 8 * carries }, told[0]);
        try testing.expectEqual(0, told[1][3]);
    }
    for (0..100) |_| _ = leaps.next(1.0 / 60.0);
    try testing.expectEqual(0, leaps.next(1.0 / 60.0)[0][3]);
    // What moved is told of for longer, for there the light of before goes more slowly.
    var stirs = Leaps{ .lasts = stirs_last };
    stirs.add(.{ 0, 1, 0 }, 3);
    for (0..300) |_| try testing.expectEqual(3 * carries, stirs.next(1.0 / 60.0)[0][3]);
    for (0..70) |_| _ = stirs.next(1.0 / 60.0);
    try testing.expectEqual(0, stirs.next(1.0 / 60.0)[0][3]);

    // A small one doesn't keep the leap of a sky alive.
    leaps.add(@splat(0), everywhere);
    for (0..100) |_| {
        leaps.add(.{ 5, 0, 0 }, 2);
        _ = leaps.next(1.0 / 60.0);
    }
    const left = leaps.next(1.0 / 60.0);
    try testing.expectEqual([4]f32{ 5, 0, 0, 2 * carries }, left[0]);
    try testing.expectEqual(0, left[1][3]);

    // Of too many none is lost.
    for (0..3 * most) |number| leaps.add(.{ @floatFromInt(20 * number), 0, 0 }, 3);
    const many = leaps.next(1.0 / 60.0);
    for (0..3 * most) |number| {
        const at = [3]f32{ @floatFromInt(20 * number), 0, 0 };
        var held = false;
        for (many) |leap| held = held or Leaps.apart(leap[0..3].*, at) + 3 * carries <= leap[3];
        try testing.expect(held);
    }
}
