//! **How closely a mesh packs its pictures**: how much of a picture a metre of
//! its surface shows, where that is least. With the distance it says which mip
//! level the nearest pixel of a mesh reads (docs/ASSETS.md → "Streamed
//! textures"), so the ones above it need not be in memory.
//!
//! The low end is what counts: a picture stretched over a wall is looked at
//! closer than the same one on a bolt. A few badly stretched triangles are let
//! go (`spared`), or every model would ask for everything.
//!
//! Core tier, one pass over the triangles, nothing allocated.
const std = @import("std");

/// The share of the surface that may show less of a picture than the answer.
const spared = 0.02;

/// Quarters of a level, from 2^-20 of a picture a metre to 2^12.
const bins = 128;
const lowest_log = -20.0;
const per_log = 4.0;

/// Areas by density.
pub const Tally = struct {
    /// Under every bin: the whole triangle shows one point of the picture.
    none: f64 = 0,
    areas: [bins]f64 = @splat(0),
    total: f64 = 0,

    pub fn add(self: *Tally, corners: [3][3]f32, uvs: [3][2]f32) void {
        const one = [3]f64{ corners[1][0] - corners[0][0], corners[1][1] - corners[0][1], corners[1][2] - corners[0][2] };
        const two = [3]f64{ corners[2][0] - corners[0][0], corners[2][1] - corners[0][1], corners[2][2] - corners[0][2] };
        const cross = [3]f64{ one[1] * two[2] - one[2] * two[1], one[2] * two[0] - one[0] * two[2], one[0] * two[1] - one[1] * two[0] };
        const area = @sqrt(cross[0] * cross[0] + cross[1] * cross[1] + cross[2] * cross[2]);
        if (!(area > 0) or !std.math.isFinite(area)) return;
        self.total += area;
        const shown = @abs(@as(f64, uvs[1][0] - uvs[0][0]) * (uvs[2][1] - uvs[0][1]) - @as(f64, uvs[2][0] - uvs[0][0]) * (uvs[1][1] - uvs[0][1]));
        const place = (@log2(@sqrt(shown / area)) - lowest_log) * per_log;
        if (!(place >= 0) or !std.math.isFinite(place)) {
            self.none += area;
            return;
        }
        self.areas[@intFromFloat(@min(place, bins - 1))] += area;
    }

    /// Pictures a metre, or 0: of so much of it one point is shown that no
    /// level can be left out.
    pub fn low(self: *const Tally) f32 {
        var under = self.none;
        const allowed = self.total * spared;
        if (under > allowed or self.total == 0) return 0;
        for (self.areas, 0..) |area, bin| {
            under += area;
            if (under > allowed) return @floatCast(@exp2(@as(f64, @floatFromInt(bin)) / per_log + lowest_log));
        }
        return 0;
    }
};

/// Of a mesh's own UVs. `vertices` are any with `px py pz u v`.
pub fn of(vertices: anytype, indices: []const u32) f32 {
    var tally = Tally{};
    const Corner = struct {
        fn at(list: @TypeOf(vertices), index: usize) ?struct { [3]f32, [2]f32 } {
            if (index >= list.len) return null;
            const vertex = &list[index];
            return .{ .{ vertex.px, vertex.py, vertex.pz }, .{ vertex.u, vertex.v } };
        }
    };
    const count = if (indices.len > 0) indices.len else vertices.len;
    var first: usize = 0;
    while (first + 3 <= count) : (first += 3) {
        var corners: [3][3]f32 = undefined;
        var uvs: [3][2]f32 = undefined;
        const whole = for (0..3) |corner| {
            const index = if (indices.len > 0) indices[first + corner] else first + corner;
            corners[corner], uvs[corner] = Corner.at(vertices, index) orelse break false;
        } else true;
        if (whole) tally.add(corners, uvs);
    }
    return tally.low();
}

/// `of` for UVs that are a list of their own, one a vertex.
pub fn ofLayout(vertices: anytype, uvs: []const [2]f32, indices: []const u32) f32 {
    var tally = Tally{};
    const count = if (indices.len > 0) indices.len else vertices.len;
    var first: usize = 0;
    while (first + 3 <= count) : (first += 3) {
        var corners: [3][3]f32 = undefined;
        var shown: [3][2]f32 = undefined;
        const whole = for (0..3) |corner| {
            const index = if (indices.len > 0) indices[first + corner] else first + corner;
            if (index >= vertices.len or index >= uvs.len) break false;
            corners[corner] = .{ vertices[index].px, vertices[index].py, vertices[index].pz };
            shown[corner] = uvs[index];
        } else true;
        if (whole) tally.add(corners, shown);
    }
    return tally.low();
}

test {
    _ = @import("uv_density_tests.zig");
}
