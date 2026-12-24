//! **Flat ground in few triangles** (docs/PROCGEN.md → "Collision"). The cells of a
//! cave are 6 cm wide: a level metre of its floor is five hundred triangles, and whoever
//! stands there was held against two hundred of them in every step. What is solid of such
//! a chunk is thinned where it is flat: a vertex goes when the ground without it is within
//! a few millimetres of where it was.
//!
//! One after the other is drawn into one beside it, and the edge between them collapses
//! (Hoppe, DeRose, Duchamp, McDonald and Stuetzle, "Mesh Optimization", SIGGRAPH 1993),
//! only where the hole it leaves closes well (Schroeder, Zarge and Lorensen, "Decimation
//! of Triangle Meshes", SIGGRAPH 1992). Every vertex that went stays known to the triangle
//! it is under, and is measured again whenever that one changes, so small errors never add
//! up to a big one. No vertex moves and none is new. Those at the edges of the chunk all
//! stay: the chunks beside it have the same ones, and together they are one surface still.
//!
//! From the mesh alone, in one order: the same bytes on every machine and any thread.
const std = @import("std");
const mesher = @import("chunk_mesher.zig");

const ChunkMesh = mesher.ChunkMesh;
const Vertex = mesher.Vertex;
const Vector = [3]f32;

/// The widest cells whose ground is thinned, metres. Of wider ones there are few under one
/// body.
const widest_cell: f32 = 0.15;

/// Triangles around a vertex, at most: who stands on it is held against them all.
const most_around = 16;

/// How far a triangle may lean from the one that was at its outer edge at first: six
/// degrees, as the square of the cosine.
const least_upright: f32 = 0.98907;

/// How thin a triangle may be: its height over its longest side to that side, squared.
const thinnest: f32 = 1.0 / 144.0;

/// No vertex, no corner, and a triangle that is gone.
const none = std.math.maxInt(u32);

/// How far from where it was the ground may come, metres, in a world with finest cells of
/// `cell` metres; null where it is not thinned.
pub fn toleranceOf(cell: f32) ?f32 {
    return if (cell <= widest_cell) @min(cell / 16, 0.004) else null;
}

/// Thin the ground of `mesh`, a chunk with cells of `cell` metres (`toleranceOf`). What goes
/// on under a map stays as it is, and so does all of it when there is no memory.
pub fn thin(mesh: *ChunkMesh, cell: f32) error{OutOfMemory}!void {
    const tolerance = toleranceOf(cell) orelse return;
    const allocator = mesh.allocator;
    const ground = mesh.surface().len;
    var thinner = try Thinner.init(allocator, mesh.vertices, mesh.indices[0..ground], tolerance);
    defer thinner.deinit(allocator);
    thinner.run();
    if (thinner.gone == 0) return;
    const indices = try allocator.alloc(u32, mesh.indices.len - 3 * thinner.gone);
    var count: u32 = 0;
    for (mesh.parts) |*part| {
        const first = count;
        var index = part.first;
        while (index < part.first + part.count) : (index += 3) {
            const triangle = if (index < ground) thinner.corners[index..][0..3] else mesh.indices[index..][0..3];
            if (triangle[0] == none) continue;
            indices[count..][0..3].* = triangle.*;
            count += 3;
        }
        part.* = .{ .material = part.material, .first = first, .count = count - first };
    }
    std.debug.assert(count == indices.len);
    allocator.free(mesh.indices);
    mesh.indices = indices;
}

/// The triangles while they are thinned.
const Thinner = struct {
    vertices: []const Vertex,
    tolerance: f32,
    /// All of the lists below but `faced`.
    words: []u32,
    /// Three a triangle. The first is `none` when it is gone.
    corners: []u32,
    /// The first corner at each vertex, and the next one at the same.
    first: []u32,
    next: []u32,
    /// The first vertex that went and is under each triangle, and the next one there.
    over: []u32,
    after: []u32,
    /// The look (`looks`) that last had each vertex around the one it was at.
    seen: []u32,
    /// The pass from which on each vertex is to be looked at.
    turn: []u32,
    /// Which way each triangle faced at first. One that takes the place of another is at
    /// the same outer edge.
    faced: []Vector,
    looks: u32 = 0,
    /// Triangles.
    gone: usize = 0,

    /// Not before something around it has changed.
    const waits = none - 1;
    /// It stays: at an edge of the ground, where it is no single sheet, or where it bends.
    const never = none;

    fn init(allocator: std.mem.Allocator, vertices: []const Vertex, indices: []const u32, tolerance: f32) error{OutOfMemory}!Thinner {
        const triangles = indices.len / 3;
        const faced = try allocator.alloc(Vector, triangles);
        errdefer allocator.free(faced);
        const words = try allocator.alloc(u32, 2 * indices.len + triangles + 4 * vertices.len);
        const by_vertex = words[2 * indices.len + triangles ..];
        const self = Thinner{
            .vertices = vertices,
            .tolerance = tolerance,
            .words = words,
            .corners = words[0..indices.len],
            .next = words[indices.len..][0..indices.len],
            .over = words[2 * indices.len ..][0..triangles],
            .first = by_vertex[0..vertices.len],
            .after = by_vertex[vertices.len..][0..vertices.len],
            .seen = by_vertex[2 * vertices.len ..][0..vertices.len],
            .turn = by_vertex[3 * vertices.len ..][0..vertices.len],
            .faced = faced,
        };
        @memcpy(self.corners, indices);
        @memset(self.over, none);
        @memset(self.first, none);
        @memset(self.seen, 0);
        @memset(self.turn, 0);
        for (indices, 0..) |vertex, corner| {
            self.next[corner] = self.first[vertex];
            self.first[vertex] = @intCast(corner);
        }
        for (faced, 0..) |*facing, triangle| {
            const corners = indices[triangle * 3 ..][0..3];
            const start = placeOf(&vertices[corners[0]]);
            const across = cross(minus(placeOf(&vertices[corners[1]]), start), minus(placeOf(&vertices[corners[2]]), start));
            const size = dot(across, across);
            const share = if (size > 0) 1 / @sqrt(size) else 0;
            facing.* = .{ across[0] * share, across[1] * share, across[2] * share };
        }
        return self;
    }

    fn deinit(self: *Thinner, allocator: std.mem.Allocator) void {
        allocator.free(self.words);
        allocator.free(self.faced);
    }

    /// In one pass no two go that are side by side, so that those left are as dense
    /// everywhere.
    fn run(self: *Thinner) void {
        var pass: u32 = 0;
        while (true) : (pass += 1) {
            const before = self.gone;
            for (0..self.vertices.len) |vertex| {
                if (self.turn[vertex] <= pass) self.look(@intCast(vertex), pass);
            }
            if (self.gone == before) return;
        }
    }

    /// Let `vertex` go into the nearest beside it that the ground is as good with.
    fn look(self: *Thinner, vertex: u32, pass: u32) void {
        var ring: Ring = undefined;
        self.turn[vertex] = self.goRound(vertex, &ring);
        if (self.turn[vertex] != waits or ring.count == 0) return;
        const view = View.over(&self.vertices[vertex]) orelse return;
        self.looks += 1;
        var lowest = std.math.inf(f32);
        var highest = -std.math.inf(f32);
        for (0..ring.count) |index| {
            const place = view.place(&self.vertices[ring.at[index]]);
            lowest = @min(lowest, place[2]);
            highest = @max(highest, place[2]);
            self.seen[ring.at[index]] = self.looks;
            ring.places[index] = place;
            ring.near[index] = dot(place, place);
            ring.faced[index] = view.turned(self.faced[ring.own[index] / 3]);
        }
        // From here on it is never looked at again where the ground bends too much for it:
        // what is around it only gets wider.
        self.turn[vertex] = never;
        if (lowest > self.tolerance or highest < -self.tolerance) return;
        // Seen from above it has to be a hole that one can close.
        for (0..ring.count) |index| if (!(aside(ring.places[index], ring.places[ring.past(index, 1)]) > 0)) {
            self.turn[vertex] = waits;
            return;
        };
        var fan: Fan = undefined;
        for (0..ring.count) |_| {
            const into = ring.takeNearest();
            switch (fan.from(&ring, into)) {
                .good => if (!self.mayTake(&ring, into)) {
                    self.turn[vertex] = waits;
                    continue;
                },
                .bent => continue,
                .poor => {
                    self.turn[vertex] = waits;
                    continue;
                },
            }
            if (!self.fits(&ring, &view, &fan)) continue;
            return self.close(vertex, &ring, &view, &fan, into, pass);
        }
    }

    /// Find what is around `vertex`, one after the other: `never` when that is no closed
    /// round, at the edge of the ground or where two sheets of it touch, and else `waits`,
    /// `ring` empty when there is too much of it.
    fn goRound(self: *const Thinner, vertex: u32, ring: *Ring) u32 {
        var ends: [most_around]u32 = undefined;
        var count: usize = 0;
        ring.count = 0;
        var corner = self.first[vertex];
        while (corner != none) : (corner = self.next[corner]) {
            const triangle = self.corners[corner / 3 * 3 ..][0..3];
            if (triangle[0] == none) continue;
            if (count == most_around) return waits;
            const side = corner % 3;
            ring.own[count] = corner;
            ring.at[count] = triangle[(side + 1) % 3];
            ends[count] = triangle[(side + 2) % 3];
            if (ring.at[count] == vertex or ends[count] == vertex) return never;
            count += 1;
        }
        if (count < 3) return never;
        for (1..count) |index| {
            const following = for (index..count) |other| {
                if (ring.at[other] == ends[index - 1]) break other;
            } else return never;
            for ([_][]u32{ &ring.at, &ring.own, &ends }) |list| {
                const there = list[index];
                list[index] = list[following];
                list[following] = there;
            }
        }
        if (ends[count - 1] != ring.at[0]) return never;
        ring.count = count;
        return waits;
    }

    /// Whether the one at `into` may have all of the ring around it: none of them is beside
    /// it yet but its two neighbours there, and they are not too many.
    fn mayTake(self: *const Thinner, ring: *const Ring, into: usize) bool {
        const vertex = ring.at[into];
        const left = ring.at[ring.past(into, ring.count - 1)];
        const right = ring.at[ring.past(into, 1)];
        var count: usize = 0;
        var corner = self.first[vertex];
        while (corner != none) : (corner = self.next[corner]) {
            const triangle = self.corners[corner / 3 * 3 ..][0..3];
            if (triangle[0] == none) continue;
            count += 1;
            var beside: usize = 0;
            for (triangle) |other| {
                if (other == vertex or self.seen[other] != self.looks) continue;
                if (other != left and other != right) return false;
                beside += 1;
            }
            // The other side of a sheet with nothing in it.
            if (beside == 2 and ring.count == 3) return false;
        }
        // Two go, and of the ring's others each brings one but two.
        return count + ring.count <= most_around + 4;
    }

    /// Whether all that is under the hole, and what is about to go, is as near to the
    /// triangles that close it as it may be.
    fn fits(self: *const Thinner, ring: *const Ring, view: *const View, fan: *const Fan) bool {
        if (!fan.isNear(@splat(0), self.tolerance)) return false;
        for (ring.own[0..ring.count]) |corner| {
            var under = self.over[corner / 3];
            while (under != none) : (under = self.after[under]) {
                if (!fan.isNear(view.place(&self.vertices[under]), self.tolerance)) return false;
            }
        }
        return true;
    }

    /// Draw `vertex` into the one at `into`.
    fn close(self: *Thinner, vertex: u32, ring: *const Ring, view: *const View, fan: *const Fan, into: usize, pass: u32) void {
        // All that is under the hole now, in one list.
        var under = vertex;
        self.after[vertex] = none;
        for (ring.own[0..ring.count]) |corner| {
            const start = self.over[corner / 3];
            if (start == none) continue;
            var last = start;
            while (self.after[last] != none) last = self.after[last];
            self.after[last] = under;
            under = start;
            self.over[corner / 3] = none;
        }
        const taker = ring.at[into];
        for (0..ring.count) |index| {
            const corner = ring.own[ring.past(into, index)];
            // The two with the edge that is no more.
            if (index == 0 or index == ring.count - 1) {
                self.corners[corner / 3 * 3] = none;
                continue;
            }
            self.corners[corner] = taker;
            self.next[corner] = self.first[taker];
            self.first[taker] = corner;
        }
        self.gone += 2;
        while (under != none) {
            const following = self.after[under];
            const triangle = ring.own[ring.past(into, fan.under(view.place(&self.vertices[under])) + 1)] / 3;
            self.after[under] = self.over[triangle];
            self.over[triangle] = under;
            under = following;
        }
        self.turn[vertex] = never;
        for (ring.at[0..ring.count]) |other| if (self.turn[other] != never) {
            self.turn[other] = pass + 1;
        };
    }
};

/// What is around a vertex, one after the other.
const Ring = struct {
    count: usize,
    at: [most_around]u32,
    /// The corner of the vertex itself in the triangle with this one and the next.
    own: [most_around]u32,
    /// As the vertex has it (`View`): where each of them is, how far off, squared, and which
    /// way the triangle with the next one faced at first.
    places: [most_around]Vector,
    near: [most_around]f32,
    faced: [most_around]Vector,

    fn past(self: *const Ring, index: usize, steps: usize) usize {
        const sum = index + steps;
        return if (sum < self.count) sum else sum - self.count;
    }

    fn takeNearest(self: *Ring) usize {
        var nearest: usize = 0;
        for (self.near[0..self.count], 0..) |near, index| {
            if (near < self.near[nearest]) nearest = index;
        }
        self.near[nearest] = std.math.inf(f32);
        return nearest;
    }
};

/// The triangles that close a hole from one of its corners.
const Fan = struct {
    base: Vector,
    /// Of the triangles.
    count: usize,
    /// From the base to all others, and which way the triangle between one and the next
    /// faces.
    edges: [most_around]Vector,
    facing: [most_around]Vector,

    const Verdict = enum {
        good,
        /// One of them leans too much from the ground that was there.
        bent,
        /// One of them is turned over or too thin.
        poor,
    };

    /// Those from the one at `into` to all others of the `ring`, as far as they are good.
    fn from(self: *Fan, ring: *const Ring, into: usize) Verdict {
        self.base = ring.places[into];
        self.count = ring.count - 2;
        self.edges[0] = minus(ring.places[ring.past(into, 1)], self.base);
        var before = dot(self.edges[0], self.edges[0]);
        for (0..self.count) |index| {
            const one = self.edges[index];
            const other = minus(ring.places[ring.past(into, index + 2)], self.base);
            const facing = cross(one, other);
            if (!(facing[2] > 0)) return .poor;
            const size = dot(facing, facing);
            const along = dot(facing, ring.faced[ring.past(into, index + 1)]);
            if (!(along > 0 and along * along >= least_upright * size)) return .bent;
            const third = minus(other, one);
            const following = dot(other, other);
            const longest = @max(before, following, dot(third, third));
            if (!(size >= thinnest * longest * longest)) return .poor;
            self.edges[index + 1] = other;
            self.facing[index] = facing;
            before = following;
        }
        return .good;
    }

    /// The triangle that `place` is over or under; the one it is least beside when a
    /// rounding has it over none.
    fn under(self: *const Fan, place: Vector) usize {
        const way = minus(place, self.base);
        var best: usize = 0;
        var most = -std.math.inf(f32);
        var before = aside(self.edges[0], way);
        for (0..self.count) |index| {
            const following = aside(self.edges[index + 1], way);
            const inside = @min(before, -following);
            if (inside >= 0) return index;
            if (inside > most) {
                most = inside;
                best = index;
            }
            before = following;
        }
        return best;
    }

    fn isNear(self: *const Fan, place: Vector, tolerance: f32) bool {
        const facing = self.facing[self.under(place)];
        const off = dot(minus(place, self.base), facing);
        return off * off <= tolerance * tolerance * dot(facing, facing);
    }
};

/// The ground as a vertex has it: itself in the middle, the third axis up from the ground.
const View = struct {
    middle: Vector,
    axes: [3]Vector,

    fn over(vertex: *const Vertex) ?View {
        const up = Vector{ vertex.nx, vertex.ny, vertex.nz };
        // One that faces nowhere, or is no number, has none.
        if (!(@abs(dot(up, up) - 1) < 0.01)) return null;
        var least: usize = 0;
        for (1..3) |axis| if (@abs(up[axis]) < @abs(up[least])) {
            least = axis;
        };
        var helper: Vector = @splat(0);
        helper[least] = 1;
        const along = cross(helper, up);
        const share = 1 / @sqrt(dot(along, along));
        const side = Vector{ along[0] * share, along[1] * share, along[2] * share };
        return .{ .middle = placeOf(vertex), .axes = .{ side, cross(up, side), up } };
    }

    fn place(self: *const View, vertex: *const Vertex) Vector {
        return self.turned(minus(placeOf(vertex), self.middle));
    }

    fn turned(self: *const View, vector: Vector) Vector {
        return .{ dot(vector, self.axes[0]), dot(vector, self.axes[1]), dot(vector, self.axes[2]) };
    }
};

fn placeOf(vertex: *const Vertex) Vector {
    return .{ vertex.px, vertex.py, vertex.pz };
}

fn minus(left: Vector, right: Vector) Vector {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

fn dot(left: Vector, right: Vector) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

fn cross(left: Vector, right: Vector) Vector {
    return .{ left[1] * right[2] - left[2] * right[1], left[2] * right[0] - left[0] * right[2], left[0] * right[1] - left[1] * right[0] };
}

/// How far `way` is to the left of `edge`, seen from above, as long as that edge is.
fn aside(edge: Vector, way: Vector) f32 {
    return edge[0] * way[1] - edge[1] * way[0];
}

test {
    _ = @import("chunk_thin_tests.zig");
}
