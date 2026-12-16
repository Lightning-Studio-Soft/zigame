//! **A mesh with fewer triangles** (docs/ASSETS.md → "Detail levels"): corners
//! are moved onto a neighbour, the move that changes the surface least first,
//! and every level says how far it strays from the full mesh, in the mesh's
//! own units. The renderer turns that into pixels.
//!
//! - A level is a list of triangles over the **same vertices**, so a skin,
//!   colours, morph targets and the outline's normals need no second copy.
//! - What counts as straying: the surface itself, the picture and the skin
//!   sliding over it (`Input.moves`), and its shading turning (`Input.shades`).
//! - An open border moves only along itself. A vertex the file holds several
//!   times at one point (a UV seam, a hard edge) moves all its copies, each
//!   onto the copy on its own side.
//! - A separate part (a bolt, a roof tile, a leaf) keeps most of its surface
//!   and bends by no more than a quarter of its own size. Once it is smaller than
//!   the error already reached it may go as a whole, until a few hundredths of
//!   the mesh's surface have gone that way: a roof made of tiles and a crown made
//!   of leaves do not let the sky through.
//!
//! Quadric error metrics (Garland and Heckbert), in the form meshoptimizer's
//! simplifier gives them (Arseny Kapoulkine, MIT: THIRD_PARTY_NOTICES.md).
//!
//! Core tier: no GPU. Deterministic: the same mesh gives the same levels.
const std = @import("std");

const Allocator = std.mem.Allocator;
const none = std.math.maxInt(u32);

/// Numbers each vertex carries, `count` of them, one vertex after another.
pub const Attributes = struct {
    count: usize = 0,
    values: []const f32 = &.{},
};

pub const Input = struct {
    positions: []const [3]f32,
    indices: []const u32,
    /// What is measured as a distance on the surface, in the mesh's units.
    moves: Attributes = .{},
    /// What changes how the surface is lit or coloured: a change of 1 over a
    /// patch counts as much as moving the patch by its own size.
    shades: Attributes = .{},
};

pub const Options = struct {
    /// A level has at most this share of the triangles of the one before.
    share: f32 = 0.5,
    /// No level is made of fewer triangles.
    fewest: usize = 24,
    /// And none strays further, as a share of the mesh's longest side.
    furthest: f32 = 0.15,
    /// How much of the surface may go with the small parts left out.
    loss_share: f32 = 0.08,
    /// What a part that stays keeps of its own surface.
    part_keeps: f32 = 0.6,
    most_levels: usize = 6,
};

pub const Level = struct {
    indices: []const u32,
    /// How far it strays from the full mesh, in the mesh's units.
    err: f32,
};

/// The levels of `input`, finest first, the full mesh not among them. Empty
/// when nothing can be won. The result is `out`'s; `scratch` is given back.
pub fn chain(out: Allocator, scratch: Allocator, input: Input, options: Options) error{OutOfMemory}![]Level {
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    var levels: std.ArrayList(Level) = .empty;
    errdefer {
        for (levels.items) |level| out.free(level.indices);
        levels.deinit(out);
    }
    var work = try Work.init(arena.allocator(), input, options) orelse return &.{};
    var last = work.count;
    while (levels.items.len < options.most_levels and last / 3 > options.fewest) {
        const target = @max(options.fewest * 3, @as(usize, @intFromFloat(@as(f32, @floatFromInt(last)) * options.share)));
        try work.reduce(target);
        // Not worth a level of its own: three quarters of the last one.
        if (work.count * 4 > last * 3 or work.count == 0) break;
        const indices = try out.dupe(u32, work.indices[0..work.count]);
        errdefer out.free(indices);
        try levels.append(out, .{ .indices = indices, .err = @floatCast(@sqrt(work.reached) * work.extent) });
        if (work.count > target + target / 4) break;
        last = work.count;
    }
    return levels.toOwnedSlice(out);
}

// ─── Quadrics ──────────────────────────────────────────────────────────────

const Vec3 = struct {
    x: f64,
    y: f64,
    z: f64,

    fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }
    fn scaled(a: Vec3, by: f64) Vec3 {
        return .{ .x = a.x * by, .y = a.y * by, .z = a.z * by };
    }
    fn dot(a: Vec3, b: Vec3) f64 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }
    fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x };
    }
    /// The direction, and the length it had.
    fn unit(a: Vec3) struct { Vec3, f64 } {
        const length = @sqrt(a.dot(a));
        return .{ if (length > 0) a.scaled(1 / length) else a, length };
    }
};

/// A sum of squared distances to planes, weighted: what it costs to be at a point.
const Quadric = struct {
    a00: f64 = 0,
    a11: f64 = 0,
    a22: f64 = 0,
    a10: f64 = 0,
    a20: f64 = 0,
    a21: f64 = 0,
    b0: f64 = 0,
    b1: f64 = 0,
    b2: f64 = 0,
    c: f64 = 0,
    w: f64 = 0,

    fn add(self: *Quadric, other: Quadric) void {
        inline for (comptime std.meta.fieldNames(Quadric)) |name| @field(self, name) += @field(other, name);
    }

    fn ofPlane(n: Vec3, d: f64, w: f64) Quadric {
        const a = n.scaled(w);
        return .{
            .a00 = a.x * n.x,
            .a11 = a.y * n.y,
            .a22 = a.z * n.z,
            .a10 = a.x * n.y,
            .a20 = a.x * n.z,
            .a21 = a.y * n.z,
            .b0 = a.x * d,
            .b1 = a.y * d,
            .b2 = a.z * d,
            .c = d * d * w,
            .w = w,
        };
    }

    fn at(q: *const Quadric, p: Vec3) f64 {
        const x = q.a00 * p.x + 2 * (q.b0 + q.a10 * p.y);
        const y = q.a11 * p.y + 2 * (q.b1 + q.a21 * p.z);
        const z = q.a22 * p.z + 2 * (q.b2 + q.a20 * p.x);
        return q.c + x * p.x + y * p.y + z * p.z;
    }
};

/// The part of an attribute's cost that depends on the value it is given.
const Gradient = struct { x: f64 = 0, y: f64 = 0, z: f64 = 0, w: f64 = 0 };

/// One set of attributes: for each vertex, what the surface around it carries,
/// so a value at any point can be compared with what was there.
const Carried = struct {
    count: usize,
    values: []const f32,
    /// Divided out of `moves`, which are in the mesh's units.
    scale: f64,
    quadrics: []Quadric,
    gradients: []Gradient,

    fn init(arena: Allocator, attributes: Attributes, scale: f64, vertex_count: usize) error{OutOfMemory}!Carried {
        const used = attributes.count > 0;
        const quadrics = try arena.alloc(Quadric, if (used) vertex_count else 0);
        @memset(quadrics, .{});
        const gradients = try arena.alloc(Gradient, if (used) vertex_count * attributes.count else 0);
        @memset(gradients, .{});
        return .{ .count = attributes.count, .values = attributes.values, .scale = scale, .quadrics = quadrics, .gradients = gradients };
    }

    fn value(self: *const Carried, vertex: u32, index: usize) f64 {
        return self.values[vertex * self.count + index] * self.scale;
    }

    /// What a triangle carries, added to its three corners.
    fn addTriangle(self: *Carried, corners: [3]u32, p: [3]Vec3) void {
        if (self.count == 0) return;
        const u = p[1].sub(p[0]);
        const v = p[2].sub(p[0]);
        const area = u.cross(v).unit()[1];
        const uu = u.dot(u);
        const uv = u.dot(v);
        const vv = v.dot(v);
        const size = uu * vv - uv * uv;
        const inverse = if (size == 0) 0 else 1 / size;
        // How the value climbs along the surface, per unit of each corner's own.
        const one = u.scaled(vv).sub(v.scaled(uv)).scaled(inverse);
        const two = v.scaled(uu).sub(u.scaled(uv)).scaled(inverse);
        var q: Quadric = .{ .w = area };
        for (0..self.count) |index| {
            const a = self.value(corners[0], index);
            const b = self.value(corners[1], index) - a;
            const c = self.value(corners[2], index) - a;
            const g = Vec3{ .x = one.x * b + two.x * c, .y = one.y * b + two.y * c, .z = one.z * b + two.z * c };
            const d = a - p[0].dot(g);
            var part = Quadric.ofPlane(g, d, area);
            part.w = 0;
            q.add(part);
            for (corners) |vertex| {
                const gradient = &self.gradients[vertex * self.count + index];
                gradient.x += g.x * area;
                gradient.y += g.y * area;
                gradient.z += g.z * area;
                gradient.w += d * area;
            }
        }
        for (corners) |vertex| self.quadrics[vertex].add(q);
    }

    /// The cost of `from`'s surroundings meeting `to`'s values at `p`.
    fn at(self: *const Carried, from: u32, to: u32, p: Vec3) f64 {
        const q = &self.quadrics[from];
        var sum = q.at(p);
        for (0..self.count) |index| {
            const a = self.value(to, index);
            const g = &self.gradients[from * self.count + index];
            sum += a * (a * q.w - 2 * (g.x * p.x + g.y * p.y + g.z * p.z + g.w));
        }
        return @abs(sum);
    }

    fn merge(self: *Carried, from: u32, into: u32) void {
        if (self.count == 0 or from == into) return;
        self.quadrics[into].add(self.quadrics[from]);
        for (self.gradients[into * self.count ..][0..self.count], self.gradients[from * self.count ..][0..self.count]) |*sum, other| {
            sum.x += other.x;
            sum.y += other.y;
            sum.z += other.z;
            sum.w += other.w;
        }
    }

    /// How unlike two vertices' values are.
    fn apart(self: *const Carried, left: u32, right: u32) f64 {
        var sum: f64 = 0;
        for (0..self.count) |index| {
            const d = self.value(left, index) - self.value(right, index);
            sum += d * d;
        }
        return sum;
    }
};

// ─── The work ──────────────────────────────────────────────────────────────

/// A triangle seen from one of its corners: three raw vertices.
const Corner = struct { at: u32, next: u32, prev: u32 };

const Kind = enum {
    /// Closed all around, one vertex at the point: goes anywhere.
    inner,
    /// Closed all around, several vertices at the point: goes where each has a side.
    seam,
    /// On one open border: goes along it.
    border,
    /// Anything else stays.
    still,
};

/// The most copies of a vertex at one point that still move together.
const most_copies = 12;
/// The most triangles around a point that are still looked at one by one.
const most_around = 200;

const Move = struct {
    /// Points, by their first vertex.
    from: u32,
    to: u32,
    err: f32,
};

/// Where each copy at a point goes.
const Copies = struct {
    from: [most_copies]u32 = undefined,
    to: [most_copies]u32 = undefined,
    len: usize = 0,

    fn find(self: *const Copies, vertex: u32) ?usize {
        return std.mem.findScalar(u32, self.from[0..self.len], vertex);
    }
};

/// A part of the mesh no triangle joins to the rest.
const Part = struct {
    low: [3]f64 = @splat(std.math.floatMax(f64)),
    high: [3]f64 = @splat(-std.math.floatMax(f64)),
    area: f64 = 0,
    /// What the moves so far left of it.
    left: f64 = 0,
    gone: bool = false,

    /// Squared: what it costs to leave the part out.
    fn cost(self: *const Part) f64 {
        var sum: f64 = 0;
        for (self.low, self.high) |low, high| sum += (high - low) * (high - low);
        return sum;
    }
};

const Work = struct {
    arena: Allocator,
    options: Options,
    positions: []Vec3,
    /// The first vertex at the same point.
    point: []u32,
    /// The mesh's longest side.
    extent: f64,
    /// The triangles left: `indices[0..count]`.
    indices: []u32,
    count: usize,
    quadrics: []Quadric,
    moves: Carried,
    shades: Carried,
    /// The largest cost paid so far (a squared share of the longest side).
    reached: f64 = 0,

    // Around each point, made new for every pass.
    first: []u32,
    corners: []Corner,
    kinds: []Kind,
    border_next: []u32,
    border_prev: []u32,
    remap: []u32,
    busy: []bool,
    list: std.ArrayList(Move) = .empty,
    sorted: std.ArrayList(u32) = .empty,

    part_of: []u32,
    parts: []Part,
    /// `parts` by what each costs, the cheapest first, and how many are gone.
    parts_order: []u32,
    parts_gone: usize = 0,
    area: f64,
    area_gone: f64 = 0,

    /// Null when there is nothing to work on.
    fn init(arena: Allocator, input: Input, options: Options) error{OutOfMemory}!?Work {
        const vertex_count = input.positions.len;
        if (vertex_count < 4 or input.indices.len < 12) return null;
        var low: [3]f64 = @splat(std.math.floatMax(f64));
        var high: [3]f64 = @splat(-std.math.floatMax(f64));
        for (input.positions) |p| for (0..3) |axis| {
            if (!std.math.isFinite(p[axis])) return null;
            low[axis] = @min(low[axis], p[axis]);
            high[axis] = @max(high[axis], p[axis]);
        };
        const extent = @max(high[0] - low[0], @max(high[1] - low[1], high[2] - low[2]));
        if (!(extent > 0) or !std.math.isFinite(extent)) return null;
        const scale = 1 / extent;
        const positions = try arena.alloc(Vec3, vertex_count);
        for (positions, input.positions) |*out, p| out.* = .{ .x = (p[0] - low[0]) * scale, .y = (p[1] - low[1]) * scale, .z = (p[2] - low[2]) * scale };

        var self = Work{
            .arena = arena,
            .options = options,
            .positions = positions,
            .point = try points(arena, input.positions),
            .extent = extent,
            .indices = try arena.dupe(u32, input.indices),
            .count = input.indices.len - input.indices.len % 3,
            .quadrics = try arena.alloc(Quadric, vertex_count),
            .moves = try .init(arena, input.moves, scale, vertex_count),
            .shades = try .init(arena, input.shades, 1, vertex_count),
            .first = try arena.alloc(u32, vertex_count + 1),
            .corners = try arena.alloc(Corner, input.indices.len),
            .kinds = try arena.alloc(Kind, vertex_count),
            .border_next = try arena.alloc(u32, vertex_count),
            .border_prev = try arena.alloc(u32, vertex_count),
            .remap = try arena.alloc(u32, vertex_count),
            .busy = try arena.alloc(bool, vertex_count),
            .part_of = try arena.alloc(u32, vertex_count),
            .parts = &.{},
            .parts_order = &.{},
            .area = 0,
        };
        self.dropFlat();
        if (self.count == 0) return null;
        self.lookAround();
        self.weigh();
        try self.findParts();
        return self;
    }

    fn points(arena: Allocator, positions: []const [3]f32) error{OutOfMemory}![]u32 {
        const out = try arena.alloc(u32, positions.len);
        var seen: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
        defer seen.deinit(arena);
        try seen.ensureTotalCapacity(arena, @intCast(positions.len));
        for (out, positions, 0..) |*slot, p, index| {
            // Adding zero makes -0 the same point as 0.
            const entry = seen.getOrPutAssumeCapacity(.{ @bitCast(p[0] + 0), @bitCast(p[1] + 0), @bitCast(p[2] + 0) });
            if (!entry.found_existing) entry.value_ptr.* = @intCast(index);
            slot.* = entry.value_ptr.*;
        }
        return out;
    }

    /// Take out triangles with two corners at one point.
    fn dropFlat(self: *Work) void {
        var kept: usize = 0;
        var at: usize = 0;
        while (at < self.count) : (at += 3) {
            const corners = self.indices[at..][0..3].*;
            const a = self.point[corners[0]];
            const b = self.point[corners[1]];
            const c = self.point[corners[2]];
            if (a == b or b == c or a == c) continue;
            self.indices[kept..][0..3].* = corners;
            kept += 3;
        }
        self.count = kept;
    }

    fn around(self: *const Work, point: u32) []const Corner {
        return self.corners[self.first[point]..self.first[point + 1]];
    }

    /// Who is around each point, and what kind of point that makes it.
    fn lookAround(self: *Work) void {
        const indices = self.indices[0..self.count];
        @memset(self.first, 0);
        for (indices) |index| self.first[self.point[index] + 1] += 1;
        var sum: u32 = 0;
        for (self.first) |*slot| {
            sum += slot.*;
            slot.* = sum;
        }
        // `first[p]` walks from the start of p's list to its end, then is put back.
        var at: usize = 0;
        while (at < indices.len) : (at += 3) {
            inline for (0..3) |corner| {
                const vertex = indices[at + corner];
                const slot = &self.first[self.point[vertex]];
                self.corners[slot.*] = .{ .at = vertex, .next = indices[at + (corner + 1) % 3], .prev = indices[at + (corner + 2) % 3] };
                slot.* += 1;
            }
        }
        std.mem.copyBackwards(u32, self.first[1..], self.first[0 .. self.first.len - 1]);
        self.first[0] = 0;

        @memset(self.border_next, none);
        @memset(self.border_prev, none);
        @memset(self.kinds, .inner);
        for (self.point, 0..) |point, vertex| {
            if (point != vertex) continue;
            self.lookAtEdges(point);
        }
        for (self.point, 0..) |point, vertex| {
            if (point != vertex or self.kinds[point] == .still) continue;
            const list = self.around(point);
            var copies: Copies = .{};
            for (list) |corner| {
                if (copies.find(corner.at) != null) continue;
                if (copies.len == most_copies) break;
                copies.from[copies.len] = corner.at;
                copies.len += 1;
            }
            const open = self.border_next[point] != none or self.border_prev[point] != none;
            self.kinds[point] = if (copies.len == most_copies) .still else if (open) blk: {
                break :blk if (copies.len == 1 and self.border_next[point] != none and self.border_prev[point] != none) .border else .still;
            } else if (copies.len > 1) .seam else .inner;
        }
    }

    /// Count the triangles on both sides of every edge leaving `point`.
    fn lookAtEdges(self: *Work, point: u32) void {
        const list = self.around(point);
        if (list.len > most_around) {
            self.kinds[point] = .still;
            return;
        }
        for (list) |corner| {
            const other = self.point[corner.next];
            var out: u32 = 0;
            var back: u32 = 0;
            for (list) |beside| {
                out += @intFromBool(self.point[beside.next] == other);
                back += @intFromBool(self.point[beside.prev] == other);
            }
            if (out == back) continue;
            if (out == 1 and back == 0 and self.border_next[point] == none and self.border_prev[other] == none) {
                self.border_next[point] = other;
                self.border_prev[other] = point;
            } else {
                self.kinds[point] = .still;
                self.kinds[other] = .still;
            }
        }
        // An edge only arriving here, none leaving: seen from its other end.
    }

    /// The full mesh's surface, summed at each of its vertices.
    fn weigh(self: *Work) void {
        @memset(self.quadrics, .{});
        const border_weight = 10;
        const seam_weight = 0.5;
        var at: usize = 0;
        while (at < self.count) : (at += 3) {
            const corners = self.indices[at..][0..3].*;
            const p = [3]Vec3{ self.positions[corners[0]], self.positions[corners[1]], self.positions[corners[2]] };
            const normal, const area = p[1].sub(p[0]).cross(p[2].sub(p[0])).unit();
            const face = Quadric.ofPlane(normal, -normal.dot(p[0]), area);
            for (corners) |vertex| self.quadrics[self.point[vertex]].add(face);
            self.moves.addTriangle(corners, p);
            self.shades.addTriangle(corners, p);
            self.area += area;
            // A border and a seam also hold their own line.
            inline for (0..3) |corner| {
                const a = corners[corner];
                const b = corners[(corner + 1) % 3];
                const weight: f64 = if (self.border_next[self.point[a]] == self.point[b]) border_weight else if (self.isSeamEdge(a, b)) seam_weight else 0;
                if (weight > 0) {
                    var line = edgeQuadric(p[corner], p[(corner + 1) % 3], p[(corner + 2) % 3], weight);
                    var flat = Quadric.ofPlane(normal, -normal.dot(p[0]), @sqrt(area) * weight);
                    flat.w = 0;
                    line.add(flat);
                    self.quadrics[self.point[a]].add(line);
                    self.quadrics[self.point[b]].add(line);
                }
            }
        }
    }

    /// The plane through an edge, square to its triangle.
    fn edgeQuadric(a: Vec3, b: Vec3, c: Vec3, weight: f64) Quadric {
        const along = b.sub(a);
        const squared = along.dot(along);
        const toward = c.sub(a);
        const normal = toward.scaled(squared).sub(along.scaled(toward.dot(along))).unit()[0];
        return .ofPlane(normal, -normal.dot(a), @sqrt(squared) * weight);
    }

    /// Whether the triangle across the edge `a`→`b` uses other copies of its ends.
    fn isSeamEdge(self: *const Work, a: u32, b: u32) bool {
        if (self.kinds[self.point[a]] != .seam and self.kinds[self.point[b]] != .seam) return false;
        const other = self.point[b];
        for (self.around(self.point[a])) |corner| {
            if (self.point[corner.prev] != other) continue;
            if (corner.at != a or corner.prev != b) return true;
        }
        return false;
    }

    // ─── Parts ─────────────────────────────────────────────────────────────

    fn findParts(self: *Work) error{OutOfMemory}!void {
        const root = self.part_of;
        for (root, self.point) |*slot, point| slot.* = point;
        const top = struct {
            fn of(list: []u32, start: u32) u32 {
                var at = start;
                while (list[at] != at) {
                    list[at] = list[list[at]];
                    at = list[at];
                }
                return at;
            }
        }.of;
        var at: usize = 0;
        while (at < self.count) : (at += 3) {
            for (self.indices[at + 1 ..][0..2]) |vertex| {
                const a = top(root, self.indices[at]);
                const b = top(root, vertex);
                root[@max(a, b)] = @min(a, b);
            }
        }
        const number = try self.arena.alloc(u32, root.len);
        @memset(number, none);
        var total: u32 = 0;
        at = 0;
        while (at < self.count) : (at += 3) {
            const own = top(root, self.indices[at]);
            if (number[own] != none) continue;
            number[own] = total;
            total += 1;
        }
        self.parts = try self.arena.alloc(Part, total);
        @memset(self.parts, .{});
        at = 0;
        while (at < self.count) : (at += 3) {
            const part = &self.parts[number[top(root, self.indices[at])]];
            var p: [3]Vec3 = undefined;
            for (&p, self.indices[at..][0..3]) |*slot, vertex| {
                slot.* = self.positions[vertex];
                inline for (.{ "x", "y", "z" }, 0..) |axis, index| {
                    part.low[index] = @min(part.low[index], @field(slot, axis));
                    part.high[index] = @max(part.high[index], @field(slot, axis));
                }
            }
            part.area += p[1].sub(p[0]).cross(p[2].sub(p[0])).unit()[1];
        }
        for (self.parts) |*part| part.left = part.area;
        // Into another list first: `top` still walks this one.
        for (self.remap, 0..) |*slot, vertex| slot.* = number[top(root, @intCast(vertex))];
        @memcpy(root, self.remap);
        self.parts_order = try self.arena.alloc(u32, total);
        for (self.parts_order, 0..) |*slot, index| slot.* = @intCast(index);
        std.mem.sort(u32, self.parts_order, self.parts, struct {
            fn before(parts: []Part, left: u32, right: u32) bool {
                const a = parts[left].cost();
                const b = parts[right].cost();
                return if (a != b) a < b else left < right;
            }
        }.before);
    }

    /// What leaving out the next smallest part costs, or null when no more may go.
    fn nextPart(self: *const Work) ?f64 {
        if (self.parts_gone + 1 >= self.parts.len) return null;
        const part = &self.parts[self.parts_order[self.parts_gone]];
        if (self.area_gone + part.area > self.area * self.options.loss_share) return null;
        return part.cost();
    }

    /// Leave out the parts that cost no more than `limit`. Answers whether any went.
    fn dropParts(self: *Work, limit: f64) bool {
        const before = self.parts_gone;
        while (self.nextPart()) |cost| {
            if (cost > limit) break;
            const part = &self.parts[self.parts_order[self.parts_gone]];
            part.gone = true;
            self.area_gone += part.area;
            self.parts_gone += 1;
        }
        if (self.parts_gone == before) return false;
        var kept: usize = 0;
        var at: usize = 0;
        while (at < self.count) : (at += 3) {
            const corners = self.indices[at..][0..3].*;
            if (self.parts[self.part_of[corners[0]]].gone) continue;
            self.indices[kept..][0..3].* = corners;
            kept += 3;
        }
        self.count = kept;
        return true;
    }

    // ─── Moving corners ────────────────────────────────────────────────────

    /// Bring the triangles down to `target` indices, or as far as they go.
    fn reduce(self: *Work, target: usize) error{OutOfMemory}!void {
        const furthest = self.options.furthest * self.options.furthest;
        while (self.count > target) {
            self.lookAround();
            try self.listMoves();
            const moved = self.makeMoves((self.count - target) / 3, furthest);
            if (moved) self.dropFlat();
            const dropped = self.dropParts(self.reached);
            if (moved or dropped) continue;
            // Nothing moves any more, and leaving a part out frees nothing: the
            // smallest parts go for what they cost.
            while (self.count > target) {
                const cost = self.nextPart() orelse return;
                if (cost > furthest) return;
                _ = self.dropParts(@min(furthest, cost * 1.25));
                self.reached = @max(self.reached, cost);
            }
        }
    }

    /// Where every copy at `from` goes when the point moves onto `to`; null
    /// when the move would tear a seam or a border.
    fn copiesTo(self: *const Work, from: u32, to: u32) ?Copies {
        switch (self.kinds[from]) {
            .still => return null,
            .border => if (self.border_next[from] != to and self.border_prev[from] != to) return null,
            .inner, .seam => {},
        }
        var copies: Copies = .{};
        const list = self.around(from);
        for (list) |corner| {
            const beside: u32 = if (self.point[corner.next] == to) corner.next else if (self.point[corner.prev] == to) corner.prev else none;
            const known = copies.find(corner.at) orelse blk: {
                copies.from[copies.len] = corner.at;
                copies.to[copies.len] = none;
                copies.len += 1;
                break :blk copies.len - 1;
            };
            if (beside == none) continue;
            if (copies.to[known] != none and copies.to[known] != beside) return null;
            copies.to[known] = beside;
        }
        var without: usize = 0;
        for (copies.to[0..copies.len]) |vertex| without += @intFromBool(vertex == none);
        if (without == 0) return copies;
        // A corner where three sides meet moves along one of their edges; the
        // side that edge is not on takes what is nearest to its own.
        if (copies.len < 3 or copies.len - without < 2) return null;
        for (copies.from[0..copies.len], copies.to[0..copies.len]) |vertex, *slot| {
            if (slot.* != none) continue;
            var nearest: f64 = std.math.floatMax(f64);
            for (self.around(to)) |corner| {
                const distance = self.moves.apart(vertex, corner.at) + self.shades.apart(vertex, corner.at);
                if (distance >= nearest) continue;
                nearest = distance;
                slot.* = corner.at;
            }
            if (slot.* == none) return null;
        }
        return copies;
    }

    /// What the move costs, as a squared share of the longest side.
    fn costOf(self: *const Work, from: u32, to: u32) ?f64 {
        const copies = self.copiesTo(from, to) orelse return null;
        const p = self.positions[to];
        const q = &self.quadrics[from];
        var sum = if (q.w > 0) @abs(q.at(p)) / q.w else 0;
        if (self.moves.count > 0) {
            var slid: f64 = 0;
            var weight: f64 = 0;
            for (copies.from[0..copies.len], copies.to[0..copies.len]) |vertex, target| {
                slid += self.moves.at(vertex, target, p);
                weight += self.moves.quadrics[vertex].w;
            }
            if (weight > 0) sum += slid / weight;
        }
        if (self.shades.count > 0) for (copies.from[0..copies.len], copies.to[0..copies.len]) |vertex, target| {
            sum += self.shades.at(vertex, target, p);
        };
        return if (std.math.isFinite(sum)) sum else null;
    }

    /// Every edge's cheaper move, the cheapest first.
    fn listMoves(self: *Work) error{OutOfMemory}!void {
        self.list.clearRetainingCapacity();
        for (self.indices[0..self.count], 0..) |vertex, index| {
            const other = self.indices[if (index % 3 == 2) index - 2 else index + 1];
            const a = self.point[vertex];
            const b = self.point[other];
            // An edge with a triangle on both sides comes by twice.
            if (a > b and self.border_next[a] != b) continue;
            const there = self.costOf(a, b);
            const back = self.costOf(b, a);
            if (there == null and back == null) continue;
            const forward = back == null or (there != null and there.? <= back.?);
            try self.list.append(self.arena, if (forward) .{ .from = a, .to = b, .err = @floatCast(there.?) } else .{ .from = b, .to = a, .err = @floatCast(back.?) });
        }
        // A counting sort on the error's exponent and first bits: near enough,
        // and the same order every time.
        const shift = 19;
        var starts: [(1 << (32 - shift)) + 1]u32 = @splat(0);
        for (self.list.items) |move| starts[(@as(u32, @bitCast(move.err)) >> shift) + 1] += 1;
        var sum: u32 = 0;
        for (&starts) |*slot| {
            sum += slot.*;
            slot.* = sum;
        }
        try self.sorted.resize(self.arena, self.list.items.len);
        for (self.list.items, 0..) |move, index| {
            const slot = &starts[@as(u32, @bitCast(move.err)) >> shift];
            self.sorted.items[slot.*] = @intCast(index);
            slot.* += 1;
        }
    }

    /// Make moves until `goal` triangles are gone, each point taking part in
    /// one. Answers whether any was made.
    fn makeMoves(self: *Work, goal: usize, furthest: f64) bool {
        for (self.remap, 0..) |*slot, vertex| slot.* = @intCast(vertex);
        @memset(self.busy, false);
        var gone: usize = 0;
        var made: usize = 0;
        // Moves share their neighbours, so a pass that only took the cheapest
        // would take many passes: it may go half again past the move that
        // would end it, were none in another's way.
        const enough = goal / 2;
        const sorted = self.sorted.items;
        const worst: f64 = if (enough < sorted.len) 1.5 * self.list.items[sorted[enough]].err else std.math.floatMax(f64);
        for (sorted) |index| {
            const move = self.list.items[index];
            if (gone >= goal or move.err > furthest) break;
            if (move.err > worst and move.err > self.reached and gone > goal / 6) break;
            if (self.busy[move.from] or self.busy[move.to]) continue;
            const part = &self.parts[self.part_of[move.from]];
            if (@as(f64, move.err) * 16 > part.cost()) continue;
            const lost = self.surfaceLost(move.from, move.to) orelse continue;
            if (lost > 0 and part.left - lost < part.area * self.options.part_keeps) continue;
            part.left -= lost;
            const copies = self.copiesTo(move.from, move.to) orelse continue;
            for (copies.from[0..copies.len], copies.to[0..copies.len]) |vertex, target| {
                self.remap[vertex] = target;
                self.moves.merge(vertex, target);
                self.shades.merge(vertex, target);
            }
            // The point itself, for `surfaceLost`, even where its first copy is unused.
            if (self.remap[move.from] == move.from) self.remap[move.from] = copies.to[0];
            self.quadrics[move.to].add(self.quadrics[move.from]);
            self.busy[move.from] = true;
            self.busy[move.to] = true;
            self.reached = @max(self.reached, move.err);
            gone += if (self.kinds[move.from] == .border) 1 else 2;
            made += 1;
        }
        if (made == 0) return false;
        for (self.indices[0..self.count]) |*index| index.* = self.remap[index.*];
        return true;
    }

    /// How much less surface there is around `from` once it is on `to`, or null
    /// when a triangle around it would turn over.
    fn surfaceLost(self: *const Work, from: u32, to: u32) ?f64 {
        const c = self.positions[from];
        const d = self.positions[to];
        var lost: f64 = 0;
        for (self.around(from)) |corner| {
            const a = self.point[self.remap[self.point[corner.next]]];
            const b = self.point[self.remap[self.point[corner.prev]]];
            if (a == b) continue;
            const pa = self.positions[a];
            const side = self.positions[b].sub(pa);
            const before = side.cross(c.sub(pa));
            const old = before.dot(before);
            lost += @sqrt(old);
            // It shares the edge that goes, and goes with it.
            if (a == to or b == to) continue;
            const after = side.cross(d.sub(pa));
            const new = after.dot(after);
            if (before.dot(after) <= 0.25 * @sqrt(old * new)) return null;
            lost -= @sqrt(new);
        }
        return lost;
    }
};

test {
    _ = @import("mesh_simplify_tests.zig");
}
