//! What the ground is found from: every solid and surface of the level, each
//! with its bounds, in a form a tile's build can cut on any thread
//! (docs/NAVIGATION.md → "What counts as ground").
const std = @import("std");
const settings_mod = @import("settings.zig");
const voxels = @import("voxels.zig");
const mesh_index = @import("mesh_index.zig");

const Allocator = std.mem.Allocator;
const Rasterizer = voxels.Rasterizer;
pub const Bounds = mesh_index.Bounds;
pub const MeshIndex = mesh_index.MeshIndex;

/// Where a shape's own space lies in the level: a rotation, a size and a place.
pub const Placement = struct {
    /// Where a step of one along the shape's own x, y and z goes.
    axes: [3][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    origin: [3]f32 = .{ 0, 0, 0 },

    /// A rotation (a quaternion, x y z w, of any length but zero), a size along
    /// each of the shape's own axes, and a place.
    pub fn of(origin: [3]f32, rotation: [4]f32, scale: [3]f32) Placement {
        var turned = rotationAxes(rotation);
        for (&turned, scale) |*axis, size| for (axis) |*lane| {
            lane.* *= size;
        };
        return .{ .axes = turned, .origin = origin };
    }

    pub fn apply(self: *const Placement, point: [3]f32) [3]f32 {
        var result = self.origin;
        for (self.axes, point) |axis, lane| for (&result, axis) |*out, part| {
            out.* += part * lane;
        };
        return result;
    }

    /// True when it turns the shape inside out (a negative size): its triangles
    /// then wind the other way.
    pub fn mirrors(self: *const Placement) bool {
        const first = self.axes[0];
        const second = self.axes[1];
        const third = self.axes[2];
        return first[0] * (second[1] * third[2] - second[2] * third[1]) -
            first[1] * (second[0] * third[2] - second[2] * third[0]) +
            first[2] * (second[0] * third[1] - second[1] * third[0]) < 0;
    }

    /// True when it only swaps the axes: a box set down by it is still square
    /// to the level.
    pub fn isSquare(self: *const Placement) bool {
        for (self.axes) |axis| {
            const longest = @max(@abs(axis[0]), @abs(axis[1]), @abs(axis[2]));
            var short: u32 = 0;
            for (axis) |lane| short += @intFromBool(@abs(lane) <= longest * 1e-6);
            if (short < 2) return false;
        }
        return true;
    }

    /// The bounds in the shape's own space of everything that can reach into
    /// `bounds`, or null for a shape squashed flat.
    pub fn ownBounds(self: *const Placement, bounds: *const Bounds) ?Bounds {
        const first = self.axes[0];
        const second = self.axes[1];
        const third = self.axes[2];
        const cross = [3][3]f32{ crossOf(second, third), crossOf(third, first), crossOf(first, second) };
        const volume = first[0] * cross[0][0] + first[1] * cross[0][1] + first[2] * cross[0][2];
        if (!(@abs(volume) > 1e-12)) return null;
        var result: Bounds = .empty;
        for (0..8) |index| {
            const corner = cornerOf(bounds, index);
            var own: [3]f32 = undefined;
            for (&own, cross) |*lane, row| {
                lane.* = ((corner[0] - self.origin[0]) * row[0] + (corner[1] - self.origin[1]) * row[1] + (corner[2] - self.origin[2]) * row[2]) / volume;
            }
            result.add(own);
        }
        // Room for the rounding on the way there and back.
        for (&result.min, &result.max) |*low, *high| {
            const slack = 0.001 + 1e-5 * @max(@abs(low.*), @abs(high.*));
            low.* -= slack;
            high.* += slack;
        }
        return result;
    }

    /// How many times as long as it was the longest of its axes is.
    pub fn stretch(self: *const Placement) f32 {
        var longest: f32 = 0;
        for (self.axes) |axis| longest = @max(longest, axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2]);
        return @sqrt(longest);
    }

    pub fn boundsOf(self: *const Placement, own: *const Bounds) Bounds {
        var result: Bounds = .empty;
        for (0..8) |index| result.add(self.apply(cornerOf(own, index)));
        return result;
    }
};

fn crossOf(left: [3]f32, right: [3]f32) [3]f32 {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    };
}

fn cornerOf(bounds: *const Bounds, index: usize) [3]f32 {
    return .{
        if (index & 1 == 0) bounds.min[0] else bounds.max[0],
        if (index & 2 == 0) bounds.min[1] else bounds.max[1],
        if (index & 4 == 0) bounds.min[2] else bounds.max[2],
    };
}

/// The three axes a quaternion turns x, y and z to. No turn for one of length zero.
pub fn rotationAxes(rotation: [4]f32) [3][3]f32 {
    const length = rotation[0] * rotation[0] + rotation[1] * rotation[1] + rotation[2] * rotation[2] + rotation[3] * rotation[3];
    if (!(length > 1e-12) or !std.math.isFinite(length)) return .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    const two = 2 / length;
    const xx = rotation[0] * rotation[0] * two;
    const yy = rotation[1] * rotation[1] * two;
    const zz = rotation[2] * rotation[2] * two;
    const xy = rotation[0] * rotation[1] * two;
    const xz = rotation[0] * rotation[2] * two;
    const yz = rotation[1] * rotation[2] * two;
    const wx = rotation[3] * rotation[0] * two;
    const wy = rotation[3] * rotation[1] * two;
    const wz = rotation[3] * rotation[2] * two;
    return .{
        .{ 1 - yy - zz, xy + wz, xz - wy },
        .{ xy - wz, 1 - xx - zz, yz + wx },
        .{ xz + wy, yz - wx, 1 - xx - yy },
    };
}

/// A convex solid by its skin.
pub const Hull = struct {
    points: []const [3]f32,
    /// Triangles by point, wound so that they face out.
    faces: []const [3]u16,
};

/// A box turned some way: `half` along each of its own axes round the
/// placement's origin.
pub const Block = struct {
    placement: Placement,
    half: [3]f32,
};

/// A capsule along the placement's y, or a ball when `half_height` is 0.
pub const Pill = struct {
    placement: Placement,
    radius: f32,
    /// Half the straight part, between the two round ends.
    half_height: f32,
};

/// A mesh's own triangles set down somewhere.
pub const Surface = struct {
    index: *const MeshIndex,
    placement: Placement,
    /// Filled from its lowest triangle to its highest in every cell: a rock
    /// that physics wraps in a hull. Otherwise it is a skin: ground where it
    /// faces up, and hollow under it.
    solid: bool = false,
};

/// Ground made by a function while a tile is built: a terrain, voxels. `emit`
/// runs on worker threads and only reads what `context` points to.
pub const Maker = struct {
    context: *const anyopaque,
    emit: *const fn (context: *const anyopaque, scratch: Allocator, rasterizer: *Rasterizer, area: u8) Allocator.Error!void,
};

pub const Shape = struct {
    bounds: Bounds,
    /// The kind of ground its top is; 0 when nobody walks on it.
    area: u8 = 1,
    form: Form,

    pub const Form = union(enum) {
        /// The bounds themselves, solid.
        box,
        block: Block,
        pill: Pill,
        hull: Hull,
        surface: Surface,
        maker: Maker,
    };

    pub fn ofBox(min: [3]f32, max: [3]f32) Shape {
        return .{ .bounds = .{ .min = min, .max = max }, .form = .box };
    }

    /// A box of half size `half` round the placement's origin.
    pub fn ofBlock(placement: Placement, half: [3]f32) Shape {
        var bounds: Bounds = .empty;
        for (boxPoints(&placement, .{ 0, 0, 0 }, half)) |point| bounds.add(point);
        return .{
            .bounds = bounds,
            .form = if (placement.isSquare()) .box else .{ .block = .{ .placement = placement, .half = half } },
        };
    }

    /// A capsule along the placement's y, round its origin.
    pub fn ofPill(placement: Placement, radius: f32, half_height: f32) Shape {
        // As far as a ball reaches along an axis once it is turned and sized,
        // and a little on: its skin is not quite inside it.
        const axes = &placement.axes;
        var bounds: Bounds = .{ .min = placement.origin, .max = placement.origin };
        for (&bounds.min, &bounds.max, 0..) |*low, *high, axis| {
            const row = [3]f32{ axes[0][axis], axes[1][axis], axes[2][axis] };
            const reach = @abs(row[1]) * half_height + radius * 1.02 * @sqrt(row[0] * row[0] + row[1] * row[1] + row[2] * row[2]);
            low.* -= reach;
            high.* += reach;
        }
        return .{
            .bounds = bounds,
            .form = .{ .pill = .{ .placement = placement, .radius = radius, .half_height = half_height } },
        };
    }

    pub fn ofHull(hull: Hull) Shape {
        var bounds: Bounds = .empty;
        for (hull.points) |point| bounds.add(point);
        return .{ .bounds = bounds, .form = .{ .hull = hull } };
    }

    pub fn ofSurface(index: *const MeshIndex, placement: Placement) Shape {
        return .{
            .bounds = if (index.bounds.isEmpty()) index.bounds else placement.boundsOf(&index.bounds),
            .form = .{ .surface = .{ .index = index, .placement = placement } },
        };
    }

    /// Cut the shape into the cells of the rasterizer's grid.
    pub fn emit(self: *const Shape, scratch: Allocator, rasterizer: *Rasterizer) Allocator.Error!void {
        switch (self.form) {
            .box => try rasterizer.box(self.bounds.min, self.bounds.max, self.area),
            .block => |*block| try self.emitHull(rasterizer, &boxPoints(&block.placement, .{ 0, 0, 0 }, block.half), &box_faces),
            .pill => |*pill| {
                const hull = try capsuleHull(scratch, &pill.placement, pill.radius, pill.half_height);
                try self.emitHull(rasterizer, hull.points, hull.faces);
            },
            .hull => |hull| try self.emitHull(rasterizer, hull.points, hull.faces),
            .surface => |surface| {
                const limits = rasterizer.grid.bounds();
                const inside: Bounds = .{
                    .min = .{ limits[0], self.bounds.min[1], limits[1] },
                    .max = .{ limits[2], self.bounds.max[1], limits[3] },
                };
                const own = surface.placement.ownBounds(&inside) orelse return;
                const turned = surface.placement.mirrors();
                if (surface.solid) rasterizer.beginSolid();
                var near = surface.index.near(own);
                while (near.next()) |number| {
                    const corners = surface.index.triangle(number);
                    const first = surface.placement.apply(corners[0]);
                    const second = surface.placement.apply(corners[if (turned) 2 else 1]);
                    const third = surface.placement.apply(corners[if (turned) 1 else 2]);
                    try rasterizer.triangle(.{ first, second, third }, self.area);
                }
                if (surface.solid) try rasterizer.endSolid();
            },
            .maker => |maker| try maker.emit(maker.context, scratch, rasterizer, self.area),
        }
    }

    /// Whether its skin is on the straight line from one point to another. Not
    /// for a pillar, which is no wall, nor for ground made by a function, which
    /// has no thin ones.
    pub fn isBetween(self: *const Shape, from: [3]f32, to: [3]f32) bool {
        switch (self.form) {
            .box => {
                var points: [8][3]f32 = undefined;
                for (&points, 0..) |*point, index| point.* = cornerOf(&self.bounds, index);
                return hullBetween(&points, &box_faces, from, to);
            },
            .block => |*block| return hullBetween(&boxPoints(&block.placement, .{ 0, 0, 0 }, block.half), &box_faces, from, to),
            .hull => |hull| return hullBetween(hull.points, hull.faces, from, to),
            .surface => |*surface| {
                var line: Bounds = .{ .min = from, .max = from };
                line.add(to);
                var near = surface.index.near(surface.placement.ownBounds(&line) orelse return false);
                while (near.next()) |number| {
                    var corners = surface.index.triangle(number);
                    for (&corners) |*corner| corner.* = surface.placement.apply(corner.*);
                    if (goesThrough(from, to, &corners)) return true;
                }
                return false;
            },
            .pill, .maker => return false,
        }
    }

    fn emitHull(self: *const Shape, rasterizer: *Rasterizer, points: []const [3]f32, faces: []const [3]u16) Allocator.Error!void {
        rasterizer.beginSolid();
        for (faces) |face| try rasterizer.triangle(.{ points[face[0]], points[face[1]], points[face[2]] }, self.area);
        try rasterizer.endSolid();
    }
};

fn hullBetween(points: []const [3]f32, faces: []const [3]u16, from: [3]f32, to: [3]f32) bool {
    for (faces) |face| if (goesThrough(from, to, &.{ points[face[0]], points[face[1]], points[face[2]] })) return true;
    return false;
}

/// Whether the straight line from one point to another goes through a triangle,
/// from either side of it (Möller and Trumbore's test). Each reaches a hair
/// over its edges: no line slips through between two of them.
fn goesThrough(from: [3]f32, to: [3]f32, corners: *const [3][3]f32) bool {
    const hair = 1e-4;
    const along = minus(to, from);
    const one = minus(corners[1], corners[0]);
    const other = minus(corners[2], corners[0]);
    const square = crossOf(along, other);
    const volume = dotOf(one, square);
    // Along its plane a line does not go through it.
    if (volume == 0) return false;
    const begins = minus(from, corners[0]);
    const first = dotOf(begins, square) / volume;
    const turned = crossOf(begins, one);
    const second = dotOf(along, turned) / volume;
    const where = dotOf(other, turned) / volume;
    return first >= -hair and second >= -hair and first + second <= 1 + hair and where >= 0 and where <= 1;
}

fn minus(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

fn dotOf(left: [3]f32, right: [3]f32) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

/// The faces of a box whose corner `i` has its high side along x, y, z where
/// the bits 1, 2, 4 of `i` are set.
pub const box_faces = [12][3]u16{
    .{ 2, 6, 7 }, .{ 2, 7, 3 }, .{ 0, 1, 5 }, .{ 0, 5, 4 },
    .{ 0, 2, 3 }, .{ 0, 3, 1 }, .{ 4, 5, 7 }, .{ 4, 7, 6 },
    .{ 0, 4, 6 }, .{ 0, 6, 2 }, .{ 1, 3, 7 }, .{ 1, 7, 5 },
};

/// The corners of a box of half size `half`, set down by `placement`, in the
/// order `box_faces` names them.
pub fn boxPoints(placement: *const Placement, middle: [3]f32, half: [3]f32) [8][3]f32 {
    const bounds: Bounds = .{
        .min = .{ middle[0] - half[0], middle[1] - half[1], middle[2] - half[2] },
        .max = .{ middle[0] + half[0], middle[1] + half[1], middle[2] + half[2] },
    };
    var points: [8][3]f32 = undefined;
    for (&points, 0..) |*point, index| point.* = placement.apply(cornerOf(&bounds, index));
    return points;
}

/// How often the twelve points round a ball are doubled at most: 192 of them,
/// good for a ball 100 m across.
const most_doublings = 4;
/// Metres of the biggest ball that twelve points round it are good for: it is
/// 2 cm out at worst, and four times the ball is as good with twice the points.
const coarse_radius: f32 = 0.5;

/// The skin of a capsule standing on the placement's y, round its origin, or of
/// a ball when `half_height` is 0. It is as much outside the round shape as
/// inside it, and finer the bigger it is: people walk over the biggest.
pub fn capsuleHull(allocator: Allocator, placement: *const Placement, radius: f32, half_height: f32) Allocator.Error!Hull {
    var doublings: u32 = 0;
    var good_for = coarse_radius;
    const size = radius * placement.stretch();
    while (doublings < most_doublings and size > good_for) : (doublings += 1) good_for *= 4;

    // Cosines of a quarter turn, from 0 to 90 degrees: made by halving, so
    // that nothing but square roots goes into them.
    var cosines: [(3 << most_doublings) + 1]f32 = undefined;
    @memcpy(cosines[0..4], &[4]f32{ 1, @sqrt(@as(f32, 3)) * 0.5, 0.5, 0 });
    var quarter: usize = 3;
    for (0..doublings) |_| {
        const half = @sqrt((1 + cosines[1]) * 0.5);
        var at = quarter;
        while (at > 0) : (at -= 1) {
            cosines[at * 2] = cosines[at];
            cosines[at * 2 - 1] = (cosines[at] + cosines[at - 1]) / (2 * half);
        }
        quarter *= 2;
    }

    const around = quarter * 4;
    const rings = quarter * 2;
    const outside = radius * (1 + (1 - @sqrt((1 + cosines[1]) * 0.5)) * 0.5);
    const points = try allocator.alloc([3]f32, 2 + around * rings);
    points[0] = placement.apply(.{ 0, half_height + radius, 0 });
    points[points.len - 1] = placement.apply(.{ 0, -half_height - radius, 0 });
    for (0..rings) |ring| {
        const upper = ring < quarter;
        const from_pole = if (upper) ring + 1 else rings - ring;
        const wide = cosines[quarter - from_pole] * outside;
        const high = cosines[from_pole] * outside + half_height;
        for (0..around) |step| {
            const part = step % quarter;
            const turned: [2]f32 = switch (step / quarter) {
                0 => .{ cosines[part], cosines[quarter - part] },
                1 => .{ -cosines[quarter - part], cosines[part] },
                2 => .{ -cosines[part], -cosines[quarter - part] },
                else => .{ cosines[quarter - part], -cosines[part] },
            };
            points[1 + ring * around + step] = placement.apply(.{ turned[0] * wide, if (upper) high else -high, turned[1] * wide });
        }
    }

    const faces = try allocator.alloc([3]u16, around * 2 * rings);
    var count: usize = 0;
    const last = 1 + (rings - 1) * around;
    for (0..around) |step| {
        const next = (step + 1) % around;
        faces[count] = faceOf(0, 1 + next, 1 + step);
        faces[count + 1] = faceOf(points.len - 1, last + step, last + next);
        count += 2;
        for (0..rings - 1) |ring| {
            const high = 1 + ring * around;
            const low = high + around;
            faces[count] = faceOf(high + step, high + next, low + next);
            faces[count + 1] = faceOf(high + step, low + next, low + step);
            count += 2;
        }
    }
    std.debug.assert(count == faces.len);
    return .{ .points = points, .faces = faces };
}

/// Points round each end of a drum.
pub const drum_sides = 12;

/// The skin of a drum standing on the placement's y round its origin: `foot` in
/// radius at its low end and `top` at its high one, a cone when that is 0. As a
/// ball's it is as much outside the round shape as inside it. `points` are its
/// corners, the low ones first.
pub fn drumHull(placement: *const Placement, foot: f32, top: f32, half_height: f32, points: *[2 * drum_sides][3]f32) Hull {
    // Between the cosine of half a step, 15 degrees, and one.
    const outside = 1 + (1 - 0.9659258) * 0.5;
    const cosines = [4]f32{ 1, 0.8660254, 0.5, 0 };
    for (points[0..drum_sides], points[drum_sides..], 0..) |*low, *high, step| {
        const part = step % 3;
        const turned: [2]f32 = switch (step / 3) {
            0 => .{ cosines[part], cosines[3 - part] },
            1 => .{ -cosines[3 - part], cosines[part] },
            2 => .{ -cosines[part], -cosines[3 - part] },
            else => .{ cosines[3 - part], -cosines[part] },
        };
        low.* = placement.apply(.{ turned[0] * foot * outside, -half_height, turned[1] * foot * outside });
        high.* = placement.apply(.{ turned[0] * top * outside, half_height, turned[1] * top * outside });
    }
    return .{ .points = points, .faces = &drum_faces };
}

const drum_faces = faces: {
    var faces: [4 * drum_sides - 4][3]u16 = undefined;
    var count: usize = 0;
    for (0..drum_sides) |step| {
        const next = (step + 1) % drum_sides;
        const high = drum_sides + step;
        faces[count] = faceOf(high, drum_sides + next, next);
        faces[count + 1] = faceOf(high, next, step);
        count += 2;
        if (step == 0 or next == 0) continue;
        faces[count] = faceOf(drum_sides, drum_sides + next, high);
        faces[count + 1] = faceOf(0, step, next);
        count += 2;
    }
    std.debug.assert(count == faces.len);
    break :faces faces;
};

fn faceOf(one: usize, two: usize, three: usize) [3]u16 {
    return .{ @intCast(one), @intCast(two), @intCast(three) };
}

const testing = std.testing;

test "navmesh shapes: the faces of a box, a capsule and a drum all look outwards" {
    const placement = Placement.of(.{ 1, 2, 3 }, .{ 0.1, 0.4, -0.2, 0.9 }, .{ 1, 1, 1 });
    const middle = placement.apply(.{ 0, 0, 0 });
    const box = boxPoints(&placement, .{ 0, 0, 0 }, .{ 0.5, 1, 2 });
    const allocator = testing.allocator;
    const capsule = try capsuleHull(allocator, &placement, 0.5, 0.7);
    defer allocator.free(capsule.points);
    defer allocator.free(capsule.faces);
    const Check = struct {
        fn outwards(points: []const [3]f32, faces: []const [3]u16, centre: [3]f32) !void {
            for (faces) |face| {
                const first = points[face[0]];
                var one: [3]f32 = undefined;
                var two: [3]f32 = undefined;
                var out: [3]f32 = undefined;
                for (0..3) |axis| {
                    one[axis] = points[face[1]][axis] - first[axis];
                    two[axis] = points[face[2]][axis] - first[axis];
                    out[axis] = first[axis] - centre[axis];
                }
                const normal = crossOf(one, two);
                try testing.expect(normal[0] * out[0] + normal[1] * out[1] + normal[2] * out[2] > 0);
            }
        }
    };
    try Check.outwards(&box, &box_faces, middle);
    try Check.outwards(capsule.points, capsule.faces, middle);
    try testing.expectEqual(144, capsule.faces.len);
    var points: [2 * drum_sides][3]f32 = undefined;
    const drum = drumHull(&placement, 0.6, 0.3, 0.7, &points);
    try Check.outwards(drum.points, drum.faces, middle);
    // Closed: each edge is that of two faces, once each way.
    for (drum.faces) |face| for (0..3) |side| {
        var others: usize = 0;
        for (drum.faces) |other| for (0..3) |at| {
            others += @intFromBool(other[at] == face[(side + 1) % 3] and other[(at + 1) % 3] == face[side]);
        };
        try testing.expectEqual(1, others);
    };
}

test "navmesh shapes: a ball is as round as it is big" {
    const allocator = testing.allocator;
    for ([_]f32{ 0.2, 0.5, 1.9, 8, 20, 100 }) |radius| {
        errdefer std.debug.print("radius {d}\n", .{radius});
        // Half of its size comes from the scale of who has it.
        const placement = Placement.of(.{ 3, 0, -2 }, .{ 0, 0.3, 0.1, 0.9 }, .{ 2, 2, 2 });
        const ball = try capsuleHull(allocator, &placement, radius * 0.5, 0);
        defer allocator.free(ball.points);
        defer allocator.free(ball.faces);
        const bounds = Shape.ofPill(placement, radius * 0.5, 0).bounds;
        for (ball.faces) |face| {
            var middle: [3]f32 = .{ 0, 0, 0 };
            for (face) |number| for (&middle, ball.points[number]) |*lane, value| {
                lane.* += value / 3;
            };
            const off = [3]f32{ middle[0] - 3, middle[1], middle[2] + 2 };
            const away = @sqrt(off[0] * off[0] + off[1] * off[1] + off[2] * off[2]);
            try testing.expectApproxEqAbs(radius, away, @max(0.025, radius * 0.0005));
        }
        for (ball.points) |point| for (point, bounds.min, bounds.max) |value, low, high| {
            try testing.expect(value >= low and value <= high);
        };
    }
}

test "navmesh shapes: a box is on the line between two points or not, whichever way it is made" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Slabs = struct {
        /// Whether a line goes through the skin of a box that is `grown` more to
        /// each side, by which part of it is between its faces along each axis.
        fn pass(line: *const [2][3]f32, centre: [3]f32, along: *const [3][3]f32, sides: [3]f32, grown: f32) bool {
            var enters: f32 = 0;
            var leaves: f32 = 1;
            for (along, sides) |axis, side| {
                const begin = dotOf(minus(line[0], centre), axis);
                const metres = dotOf(minus(line[1], line[0]), axis);
                const at = [2]f32{ (-side - grown - begin) / metres, (side + grown - begin) / metres };
                enters = @max(enters, @min(at[0], at[1]));
                leaves = @min(leaves, @max(at[0], at[1]));
            }
            return enters < leaves and (enters > 0 or leaves < 1);
        }
    };
    // The same box as a mesh of triangles, a metre to each side.
    const cube = boxPoints(&.{}, .{ 0, 0, 0 }, .{ 1, 1, 1 });
    var indices: [box_faces.len * 3]u32 = undefined;
    for (box_faces, 0..) |face, number| for (face, 0..) |corner, turn| {
        indices[number * 3 + turn] = corner;
    };
    const index = try MeshIndex.init(arena.allocator(), &cube, &indices);
    var generator = std.Random.DefaultPrng.init(0x11e);
    const random = generator.random();
    var through: usize = 0;
    var past: usize = 0;
    for (0..3000) |round| {
        // Walls, posts and blocks, one in four square to the level.
        var rotation = [4]f32{ 0, 0, 0, 1 };
        if (round % 4 != 0) for (&rotation) |*lane| {
            lane.* = random.float(f32) * 2 - 1;
        };
        var half: [3]f32 = undefined;
        for (&half) |*lane| lane.* = if (random.boolean()) 0.02 + random.float(f32) * 0.1 else 0.1 + random.float(f32) * 2;
        var ends: [2][3]f32 = undefined;
        for (&ends) |*end| for (end) |*lane| {
            lane.* = random.float(f32) * 6 - 3;
        };
        const middle = [3]f32{ random.float(f32) * 2 - 1, random.float(f32) * 2 - 1, random.float(f32) * 2 - 1 };
        const axes = rotationAxes(rotation);
        const is_through = Slabs.pass(&ends, middle, &axes, half, 0.001);
        // One that only grazes it may be either.
        if (Slabs.pass(&ends, middle, &axes, half, -0.001) != is_through) continue;
        through += @intFromBool(is_through);
        past += @intFromBool(!is_through);
        const placement = Placement.of(middle, rotation, .{ 1, 1, 1 });
        const points = boxPoints(&placement, .{ 0, 0, 0 }, half);
        for ([_]Shape{
            .ofBlock(placement, half),
            .ofHull(.{ .points = &points, .faces = &box_faces }),
            .ofSurface(&index, .of(middle, rotation, half)),
            .ofSurface(&index, .of(middle, rotation, .{ -half[0], half[1], half[2] })),
        }, 0..) |shape, way| {
            errdefer std.debug.print("round {d}, made in way {d}: {}\n", .{ round, way, is_through });
            try testing.expectEqual(is_through, shape.isBetween(ends[0], ends[1]));
            try testing.expectEqual(is_through, shape.isBetween(ends[1], ends[0]));
        }
    }
    try testing.expect(through > 100 and past > 1000);
}

test "navmesh shapes: a mesh turned, sized and mirrored is cut where it lies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const settings = settings_mod.Settings.of(.{}, 0);
    // A table top 2 m by 1 m, facing up.
    const positions = [_][3]f32{ .{ -1, 0, -0.5 }, .{ -1, 0, 0.5 }, .{ 1, 0, 0.5 }, .{ 1, 0, -0.5 } };
    var index = try MeshIndex.init(arena.allocator(), &positions, &.{ 0, 1, 2, 0, 2, 3 });
    for ([_][3]f32{ .{ 1, 1, 1 }, .{ -1, 1, 1 } }) |scale| {
        // A quarter turn round y: the long side now lies along z.
        const shape = Shape.ofSurface(&index, .of(.{ 4, 0.75, 4 }, .{ 0, 1, 0, 1 }, scale));
        try testing.expectApproxEqAbs(@as(f32, 3.5), shape.bounds.min[0], 1e-5);
        try testing.expectApproxEqAbs(@as(f32, 5), shape.bounds.max[2], 1e-5);
        var rasterizer = try Rasterizer.init(arena.allocator(), &settings, .of(&settings, 0, 0));
        try shape.emit(arena.allocator(), &rasterizer);
        const field = try rasterizer.finish();
        const column = field.column(field.grid.columnAt(field.grid.spanX(4, 4).?[0], field.grid.spanZ(4.8, 4.8).?[0]));
        try testing.expectEqual(@as(usize, 1), column.len);
        try testing.expectEqual(@as(u8, 1), column[0].top.area);
        try testing.expectApproxEqAbs(@as(f32, 0.75), column[0].top.floor, 1e-5);
    }
}
