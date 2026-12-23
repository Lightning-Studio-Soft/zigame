//! **What is worth hiding behind** (docs/RENDERING.md → "What hides what"): of
//! the meshes in view, the few that cover the most of the picture for each of
//! their triangles. A wall is two triangles a side and hides a street; a tree
//! as large as it is thousands, and hides little.
//!
//! Only how much is saved depends on the answer, never the picture: what is
//! drawn into the depth pyramid is each mesh itself, so a poor choice hides
//! less and costs more, and nothing else.
//!
//! Pure: no GPU. `gpu/world_hiding.zig` asks.
const std = @import("std");

const Lanes = @Vector(8, f32);
const Row = @Vector(4, f32);

/// A box at any angle in the world: its centre and its three half axes.
pub const Box = struct {
    center: [3]f32,
    axes: [3][3]f32,
};

/// What the frame is seen through.
pub const View = struct {
    /// Row vectors (`math.Mat`): the matrix the main pass draws with.
    view_proj: [4]Row,
    width: f32,
    height: f32,

    pub fn area(self: *const View) f32 {
        return self.width * self.height;
    }

    /// About how many pixels `box` covers: its outline's area, as much of it as
    /// is on the screen. One that reaches behind the camera counts as all of it.
    pub fn pixels(self: *const View, box: *const Box) f32 {
        const middle = self.project(box.center) + self.view_proj[3];
        const sides = [3]Row{ self.project(box.axes[0]), self.project(box.axes[1]), self.project(box.axes[2]) };
        // The eight corners: bit 0 of each one's number is the first axis's way.
        const signs = [3][8]f32{
            .{ -1, 1, -1, 1, -1, 1, -1, 1 },
            .{ -1, -1, 1, 1, -1, -1, 1, 1 },
            .{ -1, -1, -1, -1, 1, 1, 1, 1 },
        };
        var clip: [4]Lanes = undefined;
        inline for (&clip, 0..) |*lanes, part| {
            lanes.* = @splat(middle[part]);
            for (sides, signs) |side, sign| lanes.* += @as(Lanes, sign) * @as(Lanes, @splat(side[part]));
        }
        if (!(@reduce(.Min, clip[3]) > 1e-4)) return self.area();
        const across: [8]f32 = (clip[0] / clip[3] + @as(Lanes, @splat(1))) * @as(Lanes, @splat(self.width * 0.5));
        const down: [8]f32 = (clip[1] / clip[3] + @as(Lanes, @splat(1))) * @as(Lanes, @splat(self.height * 0.5));
        const wide = shareOf(&across, self.width);
        const high = shareOf(&down, self.height);
        if (!(wide > 0) or !(high > 0)) return 0;
        return outline(&across, &down) * wide * high;
    }

    fn project(self: *const View, vector: [3]f32) Row {
        return self.view_proj[0] * @as(Row, @splat(vector[0])) + self.view_proj[1] * @as(Row, @splat(vector[1])) + self.view_proj[2] * @as(Row, @splat(vector[2]));
    }

    /// How much of what the corners reach over is on the screen's `size`. One
    /// at a time: the pinned Zig's own backend (a Debug build on Linux) takes
    /// the last of eight lanes for the largest.
    fn shareOf(places: *const [8]f32, size: f32) f32 {
        var low = places[0];
        var high = places[0];
        for (places) |place| {
            low = @min(low, place);
            high = @max(high, place);
        }
        return (@min(high, size) - @max(low, 0)) / (high - low);
    }

    /// The area of the box's outline: half of what its six faces cover, since
    /// each point in it has one face in front and one behind.
    fn outline(x: *const [8]f32, y: *const [8]f32) f32 {
        // Each face's corners going round.
        const faces = [6][4]u8{ .{ 0, 2, 6, 4 }, .{ 1, 3, 7, 5 }, .{ 0, 1, 5, 4 }, .{ 2, 3, 7, 6 }, .{ 0, 1, 3, 2 }, .{ 4, 5, 7, 6 } };
        var sum: f32 = 0;
        for (faces) |face| {
            const one = [2]f32{ x[face[2]] - x[face[0]], y[face[2]] - y[face[0]] };
            const other = [2]f32{ x[face[3]] - x[face[1]], y[face[3]] - y[face[1]] };
            sum += @abs(one[0] * other[1] - one[1] * other[0]) * 0.5;
        }
        return sum * 0.5;
    }
};

pub const Candidate = struct {
    /// `View.pixels`.
    pixels: f32,
    triangles: u32,
    /// The caller's number for it.
    id: u32,

    fn worth(self: *const Candidate) f32 {
        return self.pixels / @as(f32, @floatFromInt(@max(self.triangles, 1)));
    }

    fn worthMore(_: void, left: Candidate, right: Candidate) bool {
        const one = left.worth();
        const other = right.worth();
        if (one != other) return one > other;
        return left.id < right.id;
    }
};

/// How much drawing the occluders may cost.
pub const Budget = struct {
    meshes: u32 = 1024,
    triangles: u32 = 65536,
    /// How often the whole picture may be drawn over.
    pictures: f32 = 8,
    /// What covers fewer pixels for each of its triangles hides nothing worth
    /// drawing it for. A hill's ground is some thousands, and may be far off.
    least: f32 = 2,
};

/// The candidates to draw, the best first; `candidates` is put in another order.
pub fn choose(candidates: []Candidate, view: *const View, budget: Budget) []const Candidate {
    std.mem.sortUnstable(Candidate, candidates, {}, Candidate.worthMore);
    var count: usize = 0;
    var triangles: u32 = 0;
    var pixels: f32 = 0;
    for (candidates) |candidate| {
        if (count == budget.meshes or candidate.worth() < budget.least) break;
        // One too heavy for what is left; a lighter one may still fit.
        if (triangles + candidate.triangles > budget.triangles or pixels > budget.pictures * view.area()) continue;
        triangles += candidate.triangles;
        pixels += candidate.pixels;
        candidates[count] = candidate;
        count += 1;
    }
    return candidates[0..count];
}

test {
    _ = @import("occluder_choice_tests.zig");
}
