//! The prediction half of the Draco decoder (`draco.zig`): an attribute is
//! stored as how far each value is from a guess made out of the values before
//! it, and these are the guesses. Integers throughout, so the answer is the
//! encoder's on every machine. Ported from Google's Draco 1.5.7 (Apache-2.0;
//! see PORTING.md).
//!
//! Numbers here come from the file. Sums and products wrap (the reference
//! relies on the same), and a value that has not been decoded yet is
//! `error.BadData`, never a stale read.
const std = @import("std");
const entropy = @import("draco_entropy.zig");
const corners = @import("draco_corners.zig");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;
const Error = entropy.Error;
const Reader = entropy.Reader;
const BitDecoder = entropy.BitDecoder;
const none = corners.none;

/// How one attribute's stored values sit on the mesh.
pub const Layout = struct {
    view: corners.View,
    /// The corner each stored value was written for.
    corners_of: []const u32,
    /// The stored value of each of the view's vertices.
    value_of: []const u32,

    fn valueAt(self: Layout, corner: u32) u32 {
        const of = self.view.vertex(corner);
        return if (of < self.value_of.len) self.value_of[of] else none;
    }
};

/// The quantized positions, as another attribute's values look them up.
pub const Positions = struct {
    values: []const i32,
    value_of_point: []const u32,
    /// The point each stored value of the attribute being decoded stands for.
    points: []const u32,

    fn at(self: Positions, value: u32) Error![3]i64 {
        if (value >= self.points.len) return error.BadData;
        const start = @as(usize, self.value_of_point[self.points[value]]) * 3;
        if (start + 3 > self.values.len) return error.BadData;
        return .{ self.values[start], self.values[start + 1], self.values[start + 2] };
    }
};

/// How a guess and a correction make a value: `wrap` keeps the sum inside the
/// attribute's own range.
pub const Wrap = struct {
    lowest: i32,
    highest: i32,
    span: i32,

    pub fn read(reader: *Reader) Error!Wrap {
        const lowest = try reader.int(i32);
        const highest = try reader.int(i32);
        const difference = @as(i64, highest) - lowest;
        if (difference < 0 or difference >= std.math.maxInt(i32)) return error.BadData;
        return .{ .lowest = lowest, .highest = highest, .span = @intCast(difference + 1) };
    }

    fn apply(self: Wrap, guess: i32, correction: i32) i32 {
        const sum = std.math.clamp(guess, self.lowest, self.highest) +% correction;
        if (sum > self.highest) return sum -% self.span;
        if (sum < self.lowest) return sum +% self.span;
        return sum;
    }
};

/// Every value from the one before it.
pub fn delta(transform: anytype, components: usize, values: []i32) void {
    const zero: [256]i32 = @splat(0);
    applyAll(transform, zero[0..components], values[0..components]);
    var start = components;
    while (start < values.len) : (start += components) {
        applyAll(transform, values[start - components ..][0..components], values[start..][0..components]);
    }
}

fn applyAll(transform: anytype, guess: []const i32, values: []i32) void {
    if (@TypeOf(transform) == Octahedron) {
        values[0..2].* = transform.apply(guess[0..2].*, values[0..2].*);
    } else for (values, guess) |*value, from| value.* = transform.apply(from, value.*);
}

/// The fourth corner of the parallelogram the neighbouring triangle makes, or
/// false when one of its values comes later.
fn parallelogram(layout: Layout, corner: u32, index: usize, components: usize, values: []const i32, guess: []i32) bool {
    const across = layout.view.opposite(corner);
    if (across == none) return false;
    const far = layout.valueAt(across);
    const after = layout.valueAt(corners.next(across));
    const before = layout.valueAt(corners.previous(across));
    if (far >= index or after >= index or before >= index) return false;
    for (guess, 0..) |*value, component| {
        value.* = values[after * components + component] +% values[before * components + component] -% values[far * components + component];
    }
    return true;
}

pub fn parallelograms(wrap: Wrap, layout: Layout, components: usize, values: []i32) void {
    var room: [256]i32 = @splat(0);
    const guess = room[0..components];
    applyAll(wrap, guess, values[0..components]);
    for (layout.corners_of[1..], 1..) |corner, index| {
        const here = values[index * components ..][0..components];
        if (parallelogram(layout, corner, index, components, values, guess)) {
            applyAll(wrap, guess, here);
        } else {
            applyAll(wrap, values[(index - 1) * components ..][0..components], here);
        }
    }
}

/// The average of up to four parallelograms around the vertex, each with a bit
/// saying whether it lies across a crease and is left out.
pub const Constrained = struct {
    const most = 4;

    creases: [most][]bool,
    wrap: Wrap,

    pub fn read(scratch: Allocator, budget: *Budget, reader: *Reader, corner_count: usize) Error!Constrained {
        var creases: [most][]bool = @splat(&.{});
        for (&creases) |*flags| {
            const count = try reader.varint(u32);
            if (count > corner_count) return error.BadData;
            if (count == 0) continue;
            try budget.spend(count);
            flags.* = try scratch.alloc(bool, count);
            var bits = try BitDecoder.init(reader);
            for (flags.*) |*flag| flag.* = bits.next();
        }
        return .{ .creases = creases, .wrap = try .read(reader) };
    }

    pub fn decode(self: *const Constrained, layout: Layout, components: usize, values: []i32) Error!void {
        var room: [most][256]i32 = @splat(@splat(0));
        var used: [most]usize = @splat(0);
        applyAll(self.wrap, room[0][0..components], values[0..components]);
        for (layout.corners_of[1..], 1..) |corner, index| {
            var found: usize = 0;
            var ring = corners.Ring.init(layout.view, corner);
            while (ring.corner != none and found < most) : (ring.advance()) {
                if (parallelogram(layout, ring.corner, index, components, values, room[found][0..components])) found += 1;
            }
            var sum: [256]i32 = @splat(0);
            var kept: i32 = 0;
            for (0..found) |each| {
                const flags = self.creases[found - 1];
                if (used[found - 1] >= flags.len) return error.BadData;
                const crease = flags[used[found - 1]];
                used[found - 1] += 1;
                if (crease) continue;
                kept += 1;
                for (sum[0..components], room[each][0..components]) |*total, part| total.* +%= part;
            }
            const here = values[index * components ..][0..components];
            if (kept == 0) {
                applyAll(self.wrap, values[(index - 1) * components ..][0..components], here);
            } else {
                for (sum[0..components]) |*total| total.* = @divTrunc(total.*, kept);
                applyAll(self.wrap, sum[0..components], here);
            }
        }
    }
};

fn minus(comptime size: usize, left: [size]i64, right: [size]i64) [size]i64 {
    var out: [size]i64 = undefined;
    for (&out, left, right) |*value, from, take| value.* = from -% take;
    return out;
}

fn dot(left: [3]i64, right: [3]i64) i64 {
    return left[0] *% right[0] +% left[1] *% right[1] +% left[2] *% right[2];
}

/// Signed division that answers what two's complement does for the one
/// quotient that does not fit.
fn divide(number: i64, by: i64) i64 {
    return if (by == -1) 0 -% number else @divTrunc(number, by);
}

fn largest(of: []const i64) u64 {
    var most: u64 = 0;
    for (of) |value| most = @max(most, @abs(value));
    return most;
}

fn squareRoot(number: u64) u64 {
    if (number == 0) return 0;
    var left = number;
    var root: u64 = 1;
    while (left >= 2) : (left /= 4) root *= 2;
    while (true) {
        root = (root + number / root) / 2;
        if (root *% root <= number) return root;
    }
}

/// Texture coordinates from the triangle's shape in space: where the third
/// corner would land if the picture were laid on without stretching, and one
/// bit for which side of the edge it is on.
pub const TexCoords = struct {
    sides: []bool,
    wrap: Wrap,

    pub fn read(scratch: Allocator, budget: *Budget, reader: *Reader, value_count: usize) Error!TexCoords {
        const count = try reader.int(i32);
        if (count < 0 or count > value_count) return error.BadData;
        try budget.spend(@intCast(count));
        const sides = try scratch.alloc(bool, @intCast(count));
        var bits = try BitDecoder.init(reader);
        var last = true;
        for (sides) |*side| {
            if (!bits.next()) last = !last;
            side.* = last;
        }
        return .{ .sides = sides, .wrap = try .read(reader) };
    }

    pub fn decode(self: *TexCoords, layout: Layout, positions: Positions, values: []i32) Error!void {
        for (layout.corners_of, 0..) |corner, index| {
            const guess = try self.predict(layout, positions, values, corner, @intCast(index));
            applyAll(self.wrap, &guess, values[index * 2 ..][0..2]);
        }
    }

    fn predict(self: *TexCoords, layout: Layout, positions: Positions, values: []const i32, corner: u32, index: u32) Error![2]i32 {
        const after = layout.valueAt(corners.next(corner));
        const before = layout.valueAt(corners.previous(corner));
        if (after < index and before < index) {
            const after_uv = [2]i64{ values[after * 2], values[after * 2 + 1] };
            const before_uv = [2]i64{ values[before * 2], values[before * 2 + 1] };
            if (after_uv[0] == before_uv[0] and after_uv[1] == before_uv[1]) return values[before * 2 ..][0..2].*;
            const tip = try positions.at(index);
            const start = try positions.at(after);
            const edge = minus(3, try positions.at(before), start);
            const edge_squared = dot(edge, edge);
            if (edge_squared != 0) return self.unfold(after_uv, minus(2, before_uv, after_uv), tip, start, edge, edge_squared);
        }
        if (after < index) return values[after * 2 ..][0..2].*;
        if (index > 0) return values[(index - 1) * 2 ..][0..2].*;
        return .{ 0, 0 };
    }

    fn unfold(self: *TexCoords, start_uv: [2]i64, edge_uv: [2]i64, tip: [3]i64, start: [3]i64, edge: [3]i64, edge_squared: i64) Error![2]i32 {
        const limit: u64 = std.math.maxInt(i64);
        const along = dot(edge, minus(3, tip, start));
        if (largest(&start_uv) > limit / @as(u64, @bitCast(edge_squared))) return error.BadData;
        if (@abs(along) > limit / largest(&edge_uv)) return error.BadData;
        if (@abs(along) > limit / largest(&edge)) return error.BadData;
        // The foot of the tip on the edge, then how far the tip is from it.
        var foot: [3]i64 = undefined;
        for (&foot, start, edge) |*value, from, side| value.* = from +% divide(along *% side, edge_squared);
        const away = minus(3, tip, foot);
        const height: i64 = @bitCast(squareRoot(@bitCast(dot(away, away) *% edge_squared)));
        if (self.sides.len == 0) return error.BadData;
        const side = self.sides[self.sides.len - 1];
        self.sides = self.sides[0 .. self.sides.len - 1];
        const across = [2]i64{ edge_uv[1] *% height, (0 -% edge_uv[0]) *% height };
        var out: [2]i32 = undefined;
        for (&out, start_uv, edge_uv, across) |*value, from, by, off| {
            const on_edge = from *% edge_squared +% along *% by;
            value.* = @truncate(divide(if (side) on_edge +% off else on_edge -% off, edge_squared));
        }
        return out;
    }
};

/// Normals as two numbers: the point of an octahedron the direction passes
/// through, unfolded into a square.
pub const Octahedron = struct {
    bits: u5,
    /// The square is `2 * centre` wide.
    centre: i32,
    turn_to_corner: bool = false,

    pub fn init(bits: u32) Error!Octahedron {
        if (bits < 2 or bits > 30) return error.BadData;
        return .{ .bits = @intCast(bits), .centre = (@as(i32, 1) << @intCast(bits - 1)) - 1 };
    }

    /// `turned` is the later form, where every guess is first turned into the
    /// same quarter of the square.
    pub fn read(reader: *Reader, turned: bool) Error!Octahedron {
        const highest = try reader.int(i32);
        if (turned) _ = try reader.int(i32);
        if (highest <= 0 or @rem(highest, 2) == 0) return error.BadData;
        var octahedron = try init(32 - @clz(@as(u32, @intCast(highest))));
        octahedron.turn_to_corner = turned;
        return octahedron;
    }

    fn apply(self: Octahedron, guess: [2]i32, correction: [2]i32) [2]i32 {
        var from = [2]i32{ guess[0] -% self.centre, guess[1] -% self.centre };
        const inside = self.inDiamond(from);
        if (!inside) from = self.invert(from);
        const turns: u2 = if (self.turn_to_corner) quarterTurns(from) else 0;
        from = turn(from, turns);
        var out = [2]i32{ self.around(from[0] +% correction[0]), self.around(from[1] +% correction[1]) };
        out = turn(out, 0 -% turns);
        if (!inside) out = self.invert(out);
        return .{ out[0] +% self.centre, out[1] +% self.centre };
    }

    fn inDiamond(self: Octahedron, point: [2]i32) bool {
        return @abs(point[0]) +% @abs(point[1]) <= @as(u32, @intCast(self.centre));
    }

    /// Back into the square from one step outside it.
    fn around(self: Octahedron, value: i32) i32 {
        const width = 2 * self.centre + 1;
        if (value > self.centre) return value -% width;
        if (value < -self.centre) return value +% width;
        return value;
    }

    /// Fold the outer triangles in and the diamond out.
    fn invert(self: Octahedron, point: [2]i32) [2]i32 {
        const sign: [2]i32 = if (point[0] >= 0 and point[1] >= 0)
            .{ 1, 1 }
        else if (point[0] <= 0 and point[1] <= 0)
            .{ -1, -1 }
        else
            .{ if (point[0] > 0) 1 else -1, if (point[1] > 0) 1 else -1 };
        const corner = [2]i32{ sign[0] * self.centre, sign[1] * self.centre };
        const doubled = [2]i32{ point[0] *% 2 -% corner[0], point[1] *% 2 -% corner[1] };
        const swapped: [2]i32 = if (sign[0] == sign[1])
            .{ 0 -% doubled[1], 0 -% doubled[0] }
        else
            .{ doubled[1], doubled[0] };
        return .{ @divTrunc(swapped[0] +% corner[0], 2), @divTrunc(swapped[1] +% corner[1], 2) };
    }

    fn quarterTurns(point: [2]i32) u2 {
        if (point[0] == 0) {
            if (point[1] == 0) return 0;
            return if (point[1] > 0) 3 else 1;
        }
        if (point[0] > 0) return if (point[1] >= 0) 2 else 1;
        return if (point[1] <= 0) 0 else 3;
    }

    fn turn(point: [2]i32, quarters: u2) [2]i32 {
        return switch (quarters) {
            0 => point,
            1 => .{ point[1], 0 -% point[0] },
            2 => .{ 0 -% point[0], 0 -% point[1] },
            3 => .{ 0 -% point[1], point[0] },
        };
    }

    /// The square's coordinates for a direction of whole numbers.
    fn project(self: Octahedron, heading: [3]i32, flipped: bool) [2]i32 {
        const centre: i64 = self.centre;
        var point = [3]i64{ centre, 0, 0 };
        const total = @as(i64, @abs(heading[0])) + @abs(heading[1]) + @abs(heading[2]);
        if (total != 0) {
            point[0] = @divTrunc(heading[0] * centre, total);
            point[1] = @divTrunc(heading[1] * centre, total);
            const rest = centre - @as(i64, @intCast(@abs(point[0]))) - @as(i64, @intCast(@abs(point[1])));
            point[2] = if (heading[2] >= 0) rest else -rest;
        }
        if (flipped) for (&point) |*value| {
            value.* = -value.*;
        };
        const width = 2 * centre;
        var out: [2]i64 = undefined;
        if (point[0] >= 0) {
            out = .{ point[1] + centre, point[2] + centre };
        } else {
            const low: i64 = @intCast(@abs(point[2]));
            const high: i64 = @intCast(@abs(point[1]));
            out = .{ if (point[1] < 0) low else width - low, if (point[2] < 0) high else width - high };
        }
        // One name for the points that lie on the square's folded edges.
        if ((out[0] == 0 and (out[1] == 0 or out[1] == width)) or (out[0] == width and out[1] == 0)) {
            out = .{ width, width };
        } else if (out[0] == 0 and out[1] > centre) {
            out[1] = width - out[1];
        } else if (out[0] == width and out[1] < centre) {
            out[1] = width - out[1];
        } else if (out[1] == width and out[0] < centre) {
            out[0] = width - out[0];
        } else if (out[1] == 0 and out[0] > centre) {
            out[0] = width - out[0];
        }
        return .{ @intCast(out[0]), @intCast(out[1]) };
    }

    /// The unit direction a pair of stored numbers stands for.
    pub fn direction(self: Octahedron, stored: [2]i32) [3]f32 {
        const scale = @as(f32, 2) / @as(f32, @floatFromInt(2 * self.centre));
        var y = @as(f32, @floatFromInt(stored[0])) * scale - 1;
        var z = @as(f32, @floatFromInt(stored[1])) * scale - 1;
        const x = 1 - @abs(y) - @abs(z);
        const fold = @max(-x, 0);
        y += if (y < 0) fold else -fold;
        z += if (z < 0) fold else -fold;
        const squared = x * x + y * y + z * z;
        if (!(squared >= 1e-6)) return .{ 0, 0, 0 };
        const shorten = 1 / @sqrt(squared);
        return .{ x * shorten, y * shorten, z * shorten };
    }
};

/// Normals from the triangles around the vertex, weighed by their size, and
/// one bit for whether the answer points the other way.
pub const GeometricNormal = struct {
    octahedron: Octahedron,
    flips: BitDecoder,

    pub fn read(reader: *Reader, turned: bool) Error!GeometricNormal {
        const octahedron = try Octahedron.read(reader, turned);
        return .{ .octahedron = octahedron, .flips = try .init(reader) };
    }

    pub fn decode(self: *GeometricNormal, layout: Layout, positions: Positions, values: []i32) Error!void {
        for (layout.corners_of, 0..) |corner, index| {
            const guess = self.octahedron.project(try around(layout, positions, corner), self.flips.next());
            applyAll(self.octahedron, &guess, values[index * 2 ..][0..2]);
        }
    }

    fn around(layout: Layout, positions: Positions, corner: u32) Error![3]i32 {
        const centre = try positions.at(layout.valueAt(corner));
        var normal: [3]i64 = @splat(0);
        var ring = corners.Ring.init(layout.view, corner);
        while (ring.corner != none) : (ring.advance()) {
            const after = minus(3, try positions.at(layout.valueAt(corners.next(ring.corner))), centre);
            const before = minus(3, try positions.at(layout.valueAt(corners.previous(ring.corner))), centre);
            normal[0] +%= after[1] *% before[2] -% after[2] *% before[1];
            normal[1] +%= after[2] *% before[0] -% after[0] *% before[2];
            normal[2] +%= after[0] *% before[1] -% after[1] *% before[0];
        }
        const bound = 1 << 29;
        var total: u64 = 0;
        for (normal) |value| total = @min(total +| @abs(value), std.math.maxInt(i64));
        const shrink: i64 = if (total > bound) @intCast(total / bound) else 1;
        var out: [3]i32 = undefined;
        for (&out, normal) |*value, long| value.* = @truncate(divide(long, shrink));
        return out;
    }
};
