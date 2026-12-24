//! **A piece of something round, as triangles** (docs/UI.md -> "Round bars"): a ring, a
//! pie, and the shade that sweeps off what is not ready yet. The desktop draws these
//! triangles; a page has its canvas's own arcs for the same angles
//! (`web/zigame-ui.js`).
//!
//! An angle is in **turns from the top, the way a clock goes**: 0.25 is three o'clock.
const std = @import("std");

/// What there is of it.
pub const Arc = struct {
    /// Left, top, width and height, pixels.
    box: [4]f32,
    /// How round the box's corners are; half its smaller side makes a circle of it.
    radius: f32,
    /// How wide a ring is; 0 is filled to the middle.
    thickness: f32 = 0,
    /// Where it begins and where it ends, which is never before that.
    from: f32,
    to: f32,
    /// A ring's two ends are round.
    rounded: bool = false,

    fn isWhole(self: Arc) bool {
        return self.to - self.from >= 1 - 1e-5;
    }
};

pub const Point = struct {
    x: f32,
    y: f32,
    /// How much of the colour is there: an edge goes from 1 to 0 in one pixel.
    cover: f32,
};

pub const Mesh = struct {
    points: []const Point = &.{},
    /// Three to a triangle, each of them the way against the clock.
    indices: []const u32 = &.{},
};

/// The longest piece of an edge that is one straight line, pixels.
const longest: f32 = 4;
const most_angles: usize = 400;
/// As many as go round evenly: the rest are for the corners.
const most_steps: f32 = 360;

/// The triangles of `arc`, in `arena`. Nothing at all for what has no size.
pub fn mesh(arena: std.mem.Allocator, arc: Arc) error{OutOfMemory}!Mesh {
    const wide = arc.box[2];
    const tall = arc.box[3];
    if (!(wide > 0) or !(tall > 0) or !(arc.to > arc.from)) return .{};
    var out = Builder{ .arena = arena, .arc = arc, .middle = .{ arc.box[0] + wide / 2, arc.box[1] + tall / 2 } };
    var angles: [most_angles]f32 = undefined;
    try out.sweep(anglesOf(arc, &angles));
    if (!arc.isWhole()) try out.ends();
    return .{ .points = out.points.items, .indices = out.indices.items };
}

/// Where the edge has a point: close enough together to look round, and at both ends
/// of every corner.
fn anglesOf(arc: Arc, buffer: *[most_angles]f32) []const f32 {
    const from = arc.from;
    const to = @min(arc.to, from + 1);
    const around = @max(arc.box[2], arc.box[3]) * std.math.pi;
    const steps: usize = @intFromFloat(std.math.clamp(@ceil((to - from) * around / longest), 2, most_steps));
    for (0..steps + 1) |index| buffer[index] = from + (to - from) * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(steps));
    var count = steps + 1;
    const half_wide = arc.box[2] / 2;
    const half_tall = arc.box[3] / 2;
    const radius = std.math.clamp(arc.radius, 0, @min(half_wide, half_tall));
    for ([_]f32{ -1, 1 }) |across| for ([_]f32{ -1, 1 }) |down| {
        for ([_][2]f32{ .{ half_wide - radius, half_tall }, .{ half_wide, half_tall - radius } }) |corner| {
            const turn = std.math.atan2(corner[0] * across, -corner[1] * down) / std.math.tau;
            var at = turn + @floor(from - turn);
            while (at < to) : (at += 1) if (at > from) {
                buffer[count] = at;
                count += 1;
            };
        }
    };
    std.mem.sort(f32, buffer[0..count], {}, std.sort.asc(f32));
    return buffer[0..count];
}

const Builder = struct {
    arena: std.mem.Allocator,
    arc: Arc,
    middle: [2]f32,
    points: std.ArrayList(Point) = .empty,
    indices: std.ArrayList(u32) = .empty,

    fn point(self: *Builder, at: [2]f32, cover: f32) error{OutOfMemory}!u32 {
        try self.points.append(self.arena, .{ .x = at[0], .y = at[1], .cover = cover });
        return @intCast(self.points.items.len - 1);
    }

    /// A triangle, its corners put in the order the painter wants.
    fn face(self: *Builder, first: u32, second: u32, third: u32) error{OutOfMemory}!void {
        const one = self.points.items[first];
        const two = self.points.items[second];
        const three = self.points.items[third];
        const turn = (two.x - one.x) * (three.y - one.y) - (two.y - one.y) * (three.x - one.x);
        try self.indices.appendSlice(self.arena, &if (turn > 0) .{ first, third, second } else .{ first, second, third });
    }

    fn strip(self: *Builder, one: [2]u32, two: [2]u32) error{OutOfMemory}!void {
        try self.face(one[0], one[1], two[0]);
        try self.face(two[0], one[1], two[1]);
    }

    /// Where the ray at `angle` leaves the box when that is `grow` pixels bigger all
    /// round.
    fn edge(self: *const Builder, angle: f32, grow: f32) [2]f32 {
        const half_wide = @max(self.arc.box[2] / 2 + grow, 0);
        const half_tall = @max(self.arc.box[3] / 2 + grow, 0);
        const radius = std.math.clamp(self.arc.radius + grow, 0, @min(half_wide, half_tall));
        const across = @sin(angle * std.math.tau);
        const down = -@cos(angle * std.math.tau);
        var far = @min(
            if (@abs(across) > 1e-6) half_wide / @abs(across) else std.math.inf(f32),
            if (@abs(down) > 1e-6) half_tall / @abs(down) else std.math.inf(f32),
        );
        const corner = [2]f32{ half_wide - radius, half_tall - radius };
        if (@abs(across) * far > corner[0] and @abs(down) * far > corner[1]) {
            // Out through a corner: where the ray meets its circle.
            const along = @abs(across) * corner[0] + @abs(down) * corner[1];
            const rest = along * along - corner[0] * corner[0] - corner[1] * corner[1] + radius * radius;
            far = along + @sqrt(@max(rest, 0));
        }
        return .{ self.middle[0] + across * far, self.middle[1] + down * far };
    }

    /// Everything between the two ends, with its round edges.
    fn sweep(self: *Builder, angles: []const f32) error{OutOfMemory}!void {
        const thick = self.arc.thickness;
        const soft = @min(0.5, if (thick > 0) thick / 2 else 0.5);
        const heart = if (thick > 0) 0 else try self.point(self.middle, 1);
        var before: ?[4]u32 = null;
        for (angles) |angle| {
            const row = [4]u32{
                try self.point(self.edge(angle, 0.5), 0),
                try self.point(self.edge(angle, -0.5), 1),
                if (thick > 0) try self.point(self.edge(angle, -thick + soft), 1) else heart,
                if (thick > 0) try self.point(self.edge(angle, -thick - soft), 0) else heart,
            };
            if (before) |last| {
                try self.strip(.{ last[0], last[1] }, .{ row[0], row[1] });
                if (thick > 0) {
                    try self.strip(.{ last[1], last[2] }, .{ row[1], row[2] });
                    try self.strip(.{ last[2], last[3] }, .{ row[2], row[3] });
                } else {
                    try self.face(heart, last[1], row[1]);
                }
            }
            before = row;
        }
    }

    /// The two ends: a soft edge along each, or half a disc.
    fn ends(self: *Builder) error{OutOfMemory}!void {
        for ([2]f32{ self.arc.from, self.arc.to }, [2]f32{ -1, 1 }) |angle, way| {
            const outer = self.edge(angle, 0);
            const inner = if (self.arc.thickness > 0) self.edge(angle, -self.arc.thickness) else self.middle;
            // Away from what is drawn.
            const aside = [2]f32{ @cos(angle * std.math.tau) * way, @sin(angle * std.math.tau) * way };
            if (self.arc.rounded and self.arc.thickness > 2) {
                try self.cap(.{ (outer[0] + inner[0]) / 2, (outer[1] + inner[1]) / 2 }, self.arc.thickness / 2, angle, way);
                continue;
            }
            const near = [2]u32{ try self.point(outer, 1), try self.point(inner, 1) };
            const off = [2]u32{
                try self.point(.{ outer[0] + aside[0], outer[1] + aside[1] }, 0),
                try self.point(.{ inner[0] + aside[0], inner[1] + aside[1] }, 0),
            };
            try self.strip(near, off);
        }
    }

    fn cap(self: *Builder, at: [2]f32, radius: f32, angle: f32, way: f32) error{OutOfMemory}!void {
        const steps: usize = @intFromFloat(std.math.clamp(@ceil(radius * std.math.pi / 2), 6, 60));
        const heart = try self.point(at, 1);
        var before: ?[2]u32 = null;
        for (0..steps + 1) |index| {
            // From the outer edge round the end to the inner one.
            const turned = (angle + way * 0.5 * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(steps))) * std.math.tau;
            const ray = [2]f32{ @sin(turned), -@cos(turned) };
            const row = [2]u32{
                try self.point(.{ at[0] + ray[0] * (radius + 0.5), at[1] + ray[1] * (radius + 0.5) }, 0),
                try self.point(.{ at[0] + ray[0] * (radius - 0.5), at[1] + ray[1] * (radius - 0.5) }, 1),
            };
            if (before) |last| {
                try self.strip(last, row);
                try self.face(heart, last[1], row[1]);
            }
            before = row;
        }
    }
};

test {
    _ = @import("arc_tests.zig");
}
