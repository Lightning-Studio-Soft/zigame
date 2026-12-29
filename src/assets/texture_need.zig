//! **Which mip level the nearest pixel of a mesh reads** (docs/ASSETS.md →
//! "Streamed textures"): from where the mesh stands, how closely it packs its
//! pictures (`uv_density.zig`) and what the camera sees. The levels above it
//! change no pixel, so they need not be in memory.
//!
//! **Never too coarse.** A graphics card picks a level by the longer side of
//! what a pixel covers on the picture. This takes the nearest part of the mesh
//! the picture can show, and there the area a pixel covers of a surface that
//! faces the camera: no pixel covers less, so the card never asks for a finer
//! level. The material samplers read without anisotropy: one that did would
//! read finer levels at a slant.
//!
//! Core tier: no GPU; `gpu/world_textures.zig` asks for every draw.
const std = @import("std");
const math = @import("../math/vec.zig");
const tilemap_chunks = @import("tilemap_chunks.zig");

const Box = tilemap_chunks.Box;

/// Nothing is looked at from closer, in metres.
const nearest = 0.05;

pub const View = struct {
    eye: [3]f32 = .{ 0, 0, 0 },
    forward: [3]f32 = .{ 0, 0, -1 },
    /// From the middle of the picture to its right edge and to its top, a metre
    /// ahead.
    across: [3]f32 = .{ 1, 0, 0 },
    up: [3]f32 = .{ 0, 1, 0 },
    /// Metres a pixel covers a metre ahead; with `flat`, anywhere.
    pixel: f32 = 0,
    /// An orthographic camera: distance changes nothing.
    flat: bool = false,
    /// The cosine of the angle between the middle of the picture and its corner.
    corner: f32 = 1,
    /// How many pixels the picture has, and how many it is high.
    pixels: f32 = 1,
    high: f32 = 1,
    /// Levels finer (below 0) or coarser that the samplers are told to read.
    bias: f32 = 0,

    /// From a view-projection matrix (row vectors) and the picture's size.
    pub fn of(view_proj: math.Mat, eye: [3]f32, width: u32, height: u32, bias: f32) View {
        const right_column = [3]f32{ view_proj[0][0], view_proj[1][0], view_proj[2][0] };
        const top_column = [3]f32{ view_proj[0][1], view_proj[1][1], view_proj[2][1] };
        const across = lengthOf(right_column);
        const up = lengthOf(top_column);
        const forward = [3]f32{ view_proj[0][3], view_proj[1][3], view_proj[2][3] };
        const depth = lengthOf(forward);
        const wide: f32 = @floatFromInt(@max(width, 1));
        const high: f32 = @floatFromInt(@max(height, 1));
        var self = View{ .eye = eye, .flat = depth == 0, .pixels = wide * high, .high = high, .bias = bias };
        // The finer way of the two, for a picture stretched to its window.
        const pixel = @min(2 / (across * wide), 2 / (up * high));
        self.pixel = if (std.math.isFinite(pixel)) pixel else 0;
        if (self.flat) return self;
        for (&self.forward, forward) |*slot, value| slot.* = value / depth;
        for (&self.across, right_column) |*slot, value| slot.* = value / (across * across);
        for (&self.up, top_column) |*slot, value| slot.* = value / (up * up);
        self.corner = 1 / @sqrt(1 + 1 / (across * across) + 1 / (up * up));
        if (!std.math.isFinite(self.corner)) self.corner = 0;
        return self;
    }
};

/// How a mesh stands before the camera.
pub const Sight = struct {
    /// The side of a square as large as the least a pixel covers of it, in the
    /// mesh's own units. 0: a point.
    pixel: f32,
    /// How much of the picture it can fill, of 1.
    cover: f32,
    /// How many times wider a surface of it is than it was made.
    wider: f32 = 1,

    /// The first level a pixel reads of a picture whose `size_log` is log2 of
    /// its side, laid out with `density` pictures a unit: a fraction, below 0
    /// where even the largest is stretched. Minus infinity when not known.
    pub fn levelOf(self: Sight, density: f32, size_log: f32, bias: f32) f32 {
        const pictures = self.pixel * density;
        if (!(pictures > 0)) return -std.math.inf(f32);
        return @log2(pictures) + size_log + bias;
    }
};

/// **What many copies of one mesh show together**: the finest any of them needs.
/// Of nearly all of them the distance says that they need less than another.
pub const Copies = struct {
    /// The least a pixel covers of any of them, in the mesh's own units and in
    /// the world's.
    pixel: f32 = std.math.inf(f32),
    wide: f32 = std.math.inf(f32),
    cover: f32 = 0,

    /// One that can be seen, or with `in_view` false may come in. Nothing of it
    /// is nearer than `away`, and `scale` is the most it is stretched.
    pub fn add(self: *Copies, view: *const View, box: Box, placed: math.Mat, away: f32, scale: f32, in_view: bool) void {
        // No point in the picture is less far ahead than its distance by the
        // cosine of the corner (`sightOf`).
        const least = if (view.flat) view.pixel else @max(away, nearest) * view.corner * @sqrt(view.corner) * view.pixel;
        if (least >= self.wide and least >= self.pixel * scale) return;
        const seen = sightOf(view, box, placed, in_view);
        self.pixel = @min(self.pixel, seen.pixel);
        self.wide = @min(self.wide, seen.pixel * seen.wider);
    }

    /// Null: there is none of them.
    pub fn sight(self: *const Copies) ?Sight {
        if (self.pixel == std.math.inf(f32)) return null;
        return .{ .pixel = self.pixel, .cover = self.cover, .wider = if (self.pixel > 0) self.wide / self.pixel else 1 };
    }
};

/// `box` is the mesh's own, and `placed` where it stands. One the camera does
/// not see now is taken as if it stood at the picture's corner, where it would
/// come in.
pub fn sightOf(view: *const View, box: Box, placed: math.Mat, in_view: bool) Sight {
    const model = [4][4]f32{ placed[0], placed[1], placed[2], placed[3] };
    var scales: [3]f32 = undefined;
    for (&scales, 0..) |*scale, axis| {
        scale.* = lengthOf(.{ model[axis][0], model[axis][1], model[axis][2] });
        if (!std.math.isFinite(scale.*)) return .{ .pixel = 0, .cover = 0 };
    }
    // How much wider a surface of the mesh is than it was made: by its two
    // longest ways at most.
    const wider = @sqrt(@max(scales[0] * scales[1], scales[0] * scales[2], scales[1] * scales[2]));
    if (!(wider > 0)) return .{ .pixel = 0, .cover = 0 };
    const middle = box.center();
    var to_center: [3]f32 = undefined;
    for (&to_center, view.eye, 0..) |*slot, eye, axis| slot.* = middle[0] * model[0][axis] + middle[1] * model[1][axis] + middle[2] * model[2][axis] + model[3][axis] - eye;

    // From the eye to the nearest point of the box, along its own axes, and how
    // far ahead its nearest corner is.
    const distance = lengthOf(to_center);
    if (!std.math.isFinite(distance)) return .{ .pixel = 0, .cover = 0 };
    const ahead = dotOf(to_center, view.forward);
    var to_box: [3]f32 = @splat(0);
    var radius: f32 = 0;
    var depth = ahead;
    for (scales, 0..) |scale, axis| {
        if (scale == 0) continue;
        const half = (box.max[axis] - box.min[axis]) * 0.5 * scale;
        radius += half * half;
        const way = [3]f32{ model[axis][0] / scale, model[axis][1] / scale, model[axis][2] / scale };
        const along = dotOf(to_center, way);
        const past = std.math.copysign(@max(@abs(along) - half, 0), along);
        for (&to_box, way) |*slot, part| slot.* += part * past;
        depth -= half * @abs(dotOf(way, view.forward));
    }
    radius = @sqrt(radius);
    var away = lengthOf(to_box);
    // Axes that are not square to each other measure too far: the ball it is in does not.
    if (sheared(model, scales)) {
        away = @max(distance - radius, 0);
        for (&to_box, to_center) |*slot, part| slot.* = part / distance * away;
        depth = ahead - radius;
    }
    if (view.flat) return .{ .pixel = view.pixel / wider, .cover = coverOf(view, radius, 1), .wider = wider };

    // A pixel covers what is as far ahead as it by the square root of the
    // cosine of its angle, on a surface that faces it.
    var edge = view.corner;
    if (in_view) {
        if (distance > radius) {
            const middle_cos = std.math.clamp(ahead / distance, -1, 1);
            const wide_sin = radius / distance;
            const outer = middle_cos * @sqrt(1 - wide_sin * wide_sin) - @sqrt(1 - middle_cos * middle_cos) * wide_sin;
            edge = std.math.clamp(outer, view.corner, 1);
        }
        // All of the box is behind the plane that touches it at its nearest
        // point: how far ahead that plane is where the picture shows most of it.
        const reach = (dotOf(to_box, view.forward) + @abs(dotOf(to_box, view.across)) + @abs(dotOf(to_box, view.up))) / away;
        if (reach > 0) depth = @max(depth, away / reach);
    } else depth = away * edge;
    const pixel = @max(depth, nearest) * view.pixel * @sqrt(edge) / wider;
    return .{ .pixel = if (std.math.isFinite(pixel)) pixel else 0, .cover = if (in_view) coverOf(view, radius, @max(distance, nearest)) else 0, .wider = wider };
}

fn dotOf(one: [3]f32, two: [3]f32) f32 {
    return one[0] * two[0] + one[1] * two[1] + one[2] * two[2];
}

/// How much of the picture a ball fills, of 1.
pub fn coverOf(view: *const View, radius: f32, distance: f32) f32 {
    const across = radius / (distance * view.pixel);
    const share = std.math.pi * across * across / view.pixels;
    return if (std.math.isFinite(share)) @min(share, 1) else 1;
}

fn sheared(model: [4][4]f32, scales: [3]f32) bool {
    for ([3][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 } }) |pair| {
        const one = model[pair[0]];
        const two = model[pair[1]];
        const dot = one[0] * two[0] + one[1] * two[1] + one[2] * two[2];
        if (!(@abs(dot) <= 1e-3 * scales[pair[0]] * scales[pair[1]])) return true;
    }
    return false;
}

fn lengthOf(vector: [3]f32) f32 {
    return @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
}

test {
    _ = @import("texture_need_tests.zig");
}
