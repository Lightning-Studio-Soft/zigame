//! World-space cutting tools. Intersect the bent hair in short segments.
//! For a flat head, also solve for the end of the shortened shell: the
//! shader draws a shorter copy of the whole bend after a trim.
const std = @import("std");
const surface = @import("surface.zig");
const math = @import("../math/vec.zig");
const Vec = math.Vec;
const dot = surface.dot;
const scale = surface.scale;
const mix = surface.mix;

pub const Hair = struct {
    root: Vec,
    half: Vec,
    tip: Vec,
    pub fn at(self: Hair, level: f32) Vec {
        return self.root + scale(self.tip, level) + scale(self.half - scale(self.tip, 0.5), 4 * level * (1 - level));
    }
};
pub const Blade = struct {
    center: Vec,
    axis: Vec,
    radius: f32,
    guard: f32,
    end: ?Vec = null,
    /// Between `center` and `end` stands a straight blade, as of scissors, that
    /// reaches this far into the coat against `axis`, and as far out of it.
    depth: ?f32 = null,

    /// Returns a fraction of the original length, or one on a miss.
    pub fn clip(self: Blade, hair: Hair, length: f32) f32 {
        if (length <= self.guard or length <= 0) return 1;
        const minimum = self.guard / length;
        if (self.end) |tip| {
            if (self.depth) |depth| return self.scissor(hair, tip, depth, minimum);
            var start = hair.root;
            for (1..5) |step| {
                const stop = hair.at(@as(f32, @floatFromInt(step)) * 0.25);
                if (segment(start, stop, self.center, tip, self.radius)) |fraction| {
                    return @max(minimum, (@as(f32, @floatFromInt(step - 1)) + fraction) * 0.25);
                }
                start = stop;
            }
            return 1;
        }
        const along = dot(hair.tip, self.axis);
        const height = dot(self.center - hair.root, self.axis);
        const crossing = outward(along, dot(hair.half, self.axis), height) orelse return 1;
        if (!(crossing >= 0 and crossing <= 1)) return 1;
        const offset = surface.tangent(hair.at(crossing) - self.center, self.axis);
        if (dot(offset, offset) > self.radius * self.radius) return 1;
        const settled = if (along > 0 and height > 0) @min(1, height / along) else crossing;
        return @max(minimum, settled);
    }

    /// Whatever crosses the blade ends at it. The shortened copy of the bend has to
    /// end there, not the piece up to the crossing, or the edge would be a smear.
    fn scissor(self: Blade, hair: Hair, tip: Vec, depth: f32, minimum: f32) f32 {
        const line = tip - self.center;
        const edge = surface.unit(line);
        var side = surface.unit(math.cross3(edge, self.axis));
        var height = dot(self.center - hair.root, side);
        if (height < 0) {
            side = -side;
            height = -height;
        }
        const along = dot(hair.tip, side);
        if (along <= height) return 1;
        const crossing = outward(along, dot(hair.half, side), height) orelse return 1;
        if (crossing > 1) return 1;
        const point = hair.at(crossing) - self.center;
        const run = dot(point, edge);
        if (run < 0 or run > surface.norm(line)) return 1;
        if (@abs(dot(point, surface.unit(surface.tangent(self.axis, edge)))) > depth) return 1;
        return @max(minimum, height / along);
    }
};

/// Where a bend that gets to `half` in the middle and to `along` at its tip first
/// passes `height`: s(t) = a*t^2 + b*t - height. Null when it never does.
fn outward(along: f32, half: f32, height: f32) ?f32 {
    if (height <= 0) return 0;
    const quadratic = 2 * along - 4 * half;
    const linear = along - quadratic;
    const disc = linear * linear + 4 * quadratic * height;
    if (disc < 0) return null;
    if (@abs(quadratic) < 1e-7) return height / @max(1e-8, along);
    return if (linear >= 0) 2 * height / (linear + @sqrt(disc)) else (@sqrt(disc) - linear) / (2 * quadratic);
}

fn sphere(start: Vec, delta: Vec, radius: f32) ?f32 {
    const base = dot(start, start) - radius * radius;
    if (base <= 0) return 0;
    const rate = dot(delta, delta);
    const slope = dot(start, delta);
    const disc = slope * slope - base * rate;
    if (rate < 1e-16 or slope >= 0 or disc < 0) return null;
    const at = base / (-slope + @sqrt(disc));
    return if (at <= 1) at else null;
}

/// The barrel and both rounded ends. Includes a zero-length capsule.
fn segment(start: Vec, stop: Vec, first: Vec, last: Vec, radius: f32) ?f32 {
    const axis = last - first;
    const delta = stop - start;
    const offset = start - first;
    const size = dot(axis, axis);
    var nearest = sphere(offset, delta, radius) orelse 2;
    if (size > 1e-14) {
        nearest = @min(nearest, sphere(start - last, delta, radius) orelse 2);
        const along = dot(offset, axis) / size;
        const rate = dot(delta, axis) / size;
        if (sphere(offset - scale(axis, along), delta - scale(axis, rate), radius)) |at| {
            const foot = along + rate * at;
            if (foot >= 0 and foot <= 1) nearest = @min(nearest, at);
        }
    }
    return if (nearest <= 1) nearest else null;
}
