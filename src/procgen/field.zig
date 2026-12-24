//! **The density field** (docs/PROCGEN.md → "The planet and the volume"):
//! what a `Planet` or a `TerrainVolume` IS, as one function from a point in
//! the entity's local space to a signed distance-like number — negative
//! inside rock, positive in air, zero on the surface — with the generator
//! graph's surface, caves and biomes behind it and the edit log over it.
//!
//! - A **planet** is a sphere of `radius` displaced along its normal by the
//!   graph's surface (`max_height` metres at most, either way). The graph is
//!   sampled at the direction's point on the nominal sphere, so its
//!   frequencies are per metre of surface. Caves carve where the cave noise
//!   is above its threshold within `max_depth` of the surface.
//! - A **volume** is a height field over the ground plane of a box `size`
//!   metres across, solid from the surface down to the box's floor, air
//!   outside the box.
//!
//! Everything a chunk needs is here and pure: `density` for the samples,
//! `biomeAt` for the vertices, `boxMayHaveSurface` for the LOD walk,
//! `surfacePoint` for a camera or a dig placed "on the ground".
const std = @import("std");
const graph_mod = @import("graph.zig");
const edits_mod = @import("edits.zig");

const Window = @import("terrain_window.zig").Window;
const Graph = graph_mod.Graph;
const Frame = graph_mod.Frame;
pub const Edit = edits_mod.Edit;

/// A planet or a flat, bounded volume.
pub const Kind = enum(u8) {
    planet,
    volume,
};

/// Everything that decides what a world generates and how it is chunked.
/// The components carry these numbers; equal specs make equal chunks.
pub const Spec = struct {
    kind: Kind = .planet,
    /// A planet's nominal radius, metres.
    radius: f32 = 200,
    /// A volume's size, metres (x, y, z); the ground plane is y = 0.
    size: [3]f32 = .{ 256, 64, 256 },
    seed: i32 = 1,
    /// The graph's surface spans -1..1; this is what 1 means in metres.
    max_height: f32 = 20,
    /// Cells along a chunk's side (8..32).
    resolution: u32 = 16,
    /// Octree levels below the root (0..8): the finest chunk is the root
    /// split this many times.
    detail: u8 = 4,
    /// A chunk splits while the camera is closer than this many chunk sizes.
    lod_distance: f32 = 1.5,
    /// Chunks of different levels are drawn as one surface (`chunk_join.zig`).
    seamless: bool = false,
    /// A volume set into a height map: its ground is the map's under it, and its
    /// chunks are cut as the map's samples lie. Borrowed.
    window: ?*const Window = null,

    /// The spec with every number inside its range.
    pub fn clamped(self: Spec) Spec {
        var out = self;
        out.radius = std.math.clamp(out.radius, 1, 100_000);
        for (&out.size) |*side| side.* = std.math.clamp(side.*, 1, 100_000);
        out.max_height = std.math.clamp(out.max_height, 0, 10_000);
        out.resolution = std.math.clamp(out.resolution, 8, 32);
        out.detail = @min(out.detail, max_detail);
        out.lod_distance = std.math.clamp(out.lod_distance, 0.5, 8);
        if (out.window) |window| {
            out.resolution = window.resolution;
            out.detail = window.detail;
            out.seamless = true;
        }
        return out;
    }

    /// Half the side of the cube a volume's octree covers.
    fn volumeHalf(self: Spec) f32 {
        return @max(self.size[0], @max(self.size[1], self.size[2])) * 0.5 * 1.0625;
    }

    /// The finest cell of a volume that stands by itself.
    pub fn volumeCell(self: Spec) f32 {
        const given = self.clamped();
        return given.volumeHalf() * 2 / @as(f32, @floatFromInt(given.resolution << @intCast(given.detail)));
    }

    /// Hash of the spec: with the graph's and the log's, which land this is, on every
    /// machine. How its levels meet is no part of it: that is how a machine draws it.
    pub fn digest(self: Spec) u64 {
        var hasher: std.hash.Wyhash = .init(0x5EED_0000_0000_5EED);
        hasher.update(&.{ @backingInt(self.kind), self.detail });
        hasher.update(std.mem.asBytes(&self.radius));
        hasher.update(std.mem.asBytes(&self.size));
        hasher.update(std.mem.asBytes(&self.seed));
        hasher.update(std.mem.asBytes(&self.max_height));
        hasher.update(std.mem.asBytes(&self.resolution));
        hasher.update(std.mem.asBytes(&self.lod_distance));
        if (self.window) |window| hasher.update(std.mem.asBytes(&window.digest));
        return hasher.final();
    }
};

/// Most octree levels a spec may ask for (a root split eight times is 256
/// chunks across, 16.7 M at the finest level — nobody wants them all).
pub const max_detail: u8 = 8;

/// Where the surface can be: a planet's radii range, a volume's height range.
pub const Shell = struct {
    inner: f32,
    outer: f32,
};

/// How a chunk reads the density, beyond where.
pub const Reading = struct {
    /// How far from a point a `smooth` reads its neighbours, metres.
    step: f32,
    /// How far outside the shell a sample may answer a bound instead of the
    /// graph (`Field.baseWithin`), metres.
    margin: f32,
    /// A dig or a fill further than this from a point leaves its density alone.
    /// It could change the number and never the side, but which edits a chunk
    /// looks at is up to the chunk: with a limit inside what each of them looks
    /// at, a point has one density whoever asks.
    limit: f32 = std.math.inf(f32),

    /// A chunk of cells of `cell` metres.
    pub fn of(cell: f32) Reading {
        return .{ .step = cell, .margin = cell * band_cells };
    }
};

/// How many metres of air one unit of cave noise past the threshold is.
const cave_air_scale: f32 = 6;

/// Cells beyond the shell a lattice sample must be before `density` may
/// answer a bound instead of the graph (`baseWithin`): a cliff steeper than
/// this many cells per cell would move a vertex slightly, never open a hole.
const band_cells: f32 = 4;

pub const Field = struct {
    graph: *const Graph,
    spec: Spec,

    pub fn init(graph: *const Graph, spec: Spec) Field {
        return .{ .graph = graph, .spec = spec.clamped() };
    }

    /// The frame the graph is evaluated in for `p`: a planet's direction
    /// on the nominal sphere with tangents, a volume's ground point.
    pub fn frameAt(self: *const Field, p: [3]f32) Frame {
        switch (self.spec.kind) {
            .planet => {
                const normal = normalize(p) orelse [3]f32{ 0, 1, 0 };
                const radius = self.spec.radius;
                const tangents = tangentsOf(normal);
                return .{
                    .p = .{ normal[0] * radius, normal[1] * radius, normal[2] * radius },
                    .t1 = tangents[0],
                    .t2 = tangents[1],
                    .radius = radius,
                };
            },
            .volume => return .{ .p = .{ p[0], 0, p[2] }, .t1 = .{ 1, 0, 0 }, .t2 = .{ 0, 0, 1 }, .radius = 0 },
        }
    }

    /// The surface height at `frame`, metres, within ±`max_height`; in a height
    /// map, the map's.
    pub fn heightAt(self: *const Field, frame: Frame) f32 {
        if (self.spec.window) |window| return window.heightAt(frame.p[0], frame.p[2]);
        const normalised = std.math.clamp(self.graph.surfaceAt(frame, self.spec.seed), -1, 1);
        return normalised * self.spec.max_height;
    }

    /// The density before any edit.
    pub fn base(self: *const Field, p: [3]f32) f32 {
        return self.baseWithin(p, 0);
    }

    /// `base`, except that a point more than `margin` metres above the
    /// highest possible peak or below the deepest possible cave answers a
    /// bound instead of evaluating the graph: such a sample can share no
    /// crossing edge with any other (a lattice edge is one cell, and the
    /// mesher passes several cells), so the mesh is the same and the graph
    /// runs only in the band where the surface can be. 0 evaluates always.
    pub fn baseWithin(self: *const Field, p: [3]f32, margin: f32) f32 {
        return self.baseOver(p, margin, null);
    }

    /// `baseWithin`, a volume's surface height at the point's `x` and `z` kept
    /// in `column` (NaN until it is first needed): the samples of a lattice
    /// column all stand over one ground point, so the graph runs once for them
    /// and not once a sample. A planet's samples share no direction, and
    /// ignore it.
    fn baseOver(self: *const Field, p: [3]f32, margin: f32, column: ?*f32) f32 {
        const where = self.shell();
        var surface: f32 = undefined;
        var value: f32 = undefined;
        switch (self.spec.kind) {
            .planet => {
                const distance = length(p);
                if (distance < 1e-4) return -self.spec.radius;
                if (margin > 0) {
                    if (distance > where.outer + margin) return distance - where.outer;
                    if (distance < where.inner - margin) return distance - where.inner;
                }
                const height = self.heightAt(self.frameAt(p));
                surface = distance - (self.spec.radius + height);
                value = surface;
            },
            // A map's height is a read, so it is asked for everywhere: a sample
            // is the map's ground exactly where nothing changed it.
            .volume => if (self.spec.window != null) {
                surface = p[1] - self.columnHeight(p, column);
                value = surface;
            } else {
                if (margin > 0) {
                    if (p[1] > where.outer + margin) return @max(p[1] - where.outer, boxDistance(p, self.spec.size));
                    if (p[1] < where.inner - margin) return @max(p[1] - where.inner, boxDistance(p, self.spec.size));
                }
                const height = self.columnHeight(p, column);
                surface = p[1] - height;
                value = @max(surface, boxDistance(p, self.spec.size));
            },
        }
        // Deeper than any cave is rock, whatever the cave noise says there.
        const depth = -surface;
        if (surface < 0 and depth < self.graph.caveDepth()) {
            if (self.graph.caveAt(p, self.spec.seed)) |cave| {
                if (depth < cave.max_depth) {
                    const fade_span = @max(cave.surface_fade, 1e-3);
                    const fade_in = @min(depth / fade_span, 1);
                    const fade_out = @min((cave.max_depth - depth) / fade_span, 1);
                    const carve = (cave.value - cave.threshold) / @max(1 - cave.threshold, 1e-3);
                    // In a map only what a cave carves is changed ground: the rock
                    // beside it is as deep as it was, not less so up to the grass.
                    const fades = self.spec.window == null or carve > 0;
                    const air = carve * cave_air_scale * (if (fades) fade_in * fade_out else 1);
                    value = @max(value, air);
                }
            }
        }
        return value;
    }

    /// A volume's surface height over the ground point under `p`, from `column`
    /// when it has been asked for before.
    fn columnHeight(self: *const Field, p: [3]f32, column: ?*f32) f32 {
        const kept = column orelse return self.heightAt(self.frameAt(p));
        if (std.math.isNan(kept.*)) kept.* = self.heightAt(self.frameAt(p));
        return kept.*;
    }

    /// The density with every edit of `edits` applied in order. `step` is
    /// the distance a `smooth` reads its neighbours at (a chunk's cell).
    pub fn density(self: *const Field, p: [3]f32, edits: []const Edit, step: f32) f32 {
        return self.densityOver(p, edits, .of(step), null);
    }

    /// `density` read as `reading` says, with the surface height of the
    /// sample's lattice column kept in `column` (`baseOver`).
    pub fn densityOver(self: *const Field, p: [3]f32, edits: []const Edit, reading: Reading, column: ?*f32) f32 {
        const window = self.spec.window orelse return self.changedOver(p, edits, reading, column);
        const open = window.openness(p);
        const ground = p[1] - self.columnHeight(p, column);
        if (open == 0) return ground;
        const changed = self.changedOver(p, edits, reading, column);
        return if (open == 1) changed else ground + (changed - ground) * open;
    }

    fn changedOver(self: *const Field, p: [3]f32, edits: []const Edit, reading: Reading, column: ?*f32) f32 {
        const step = reading.step;
        var value = self.baseOver(p, reading.margin, column);
        for (edits, 0..) |edit, index| {
            const shape = edit.shapeDistance(p);
            if (shape > reading.limit) continue;
            switch (edit.op) {
                .dig => value = @max(value, -shape),
                .fill => value = @min(value, shape),
                .smooth => {
                    if (shape >= 0) continue;
                    const reach: f32 = switch (edit.shape) {
                        .sphere => edit.radius,
                        .box => @min(edit.half_extents[0], @min(edit.half_extents[1], edit.half_extents[2])),
                    };
                    const weight = @min(-shape / @max(reach * 0.5, 1e-3), 1);
                    const prior = edits[0..index];
                    var mean: f32 = 0;
                    const offsets = [6][3]f32{ .{ step, 0, 0 }, .{ -step, 0, 0 }, .{ 0, step, 0 }, .{ 0, -step, 0 }, .{ 0, 0, step }, .{ 0, 0, -step } };
                    for (offsets) |offset| {
                        mean += self.densityNoSmooth(.{ p[0] + offset[0], p[1] + offset[1], p[2] + offset[2] }, prior, reading.limit);
                    }
                    mean *= 1.0 / 6.0;
                    value += (mean - value) * weight;
                },
            }
        }
        return value;
    }

    /// The density with the digs and fills of `edits` (a smooth's neighbour
    /// reads: bounded, never recursive).
    fn densityNoSmooth(self: *const Field, p: [3]f32, edits: []const Edit, limit: f32) f32 {
        var value = self.baseWithin(p, 0);
        for (edits) |edit| {
            const shape = edit.shapeDistance(p);
            if (shape > limit) continue;
            switch (edit.op) {
                .dig => value = @max(value, -shape),
                .fill => value = @min(value, shape),
                .smooth => {},
            }
        }
        return value;
    }

    /// The biome id at `p` (the graph's classifier over the height there).
    pub fn biomeAt(self: *const Field, p: [3]f32) u8 {
        const frame = self.frameAt(p);
        const height = self.heightAt(frame);
        const normalised = if (self.spec.max_height > 0) height / self.spec.max_height else 0;
        return self.graph.biomeAt(frame, self.spec.seed, normalised);
    }

    /// Whether a planet or a volume has ground over or under `p` at all.
    pub fn covers(self: *const Field, p: [3]f32) bool {
        if (self.spec.kind == .planet) return true;
        if (self.spec.window) |window| return window.covers(p[0], p[2]);
        return @abs(p[0]) <= self.spec.size[0] * 0.5 and @abs(p[2]) <= self.spec.size[2] * 0.5;
    }

    /// The point on the unedited surface in direction `dir` (a planet), or
    /// above the ground point `dir.xz` (a volume).
    pub fn surfacePoint(self: *const Field, dir: [3]f32) [3]f32 {
        const frame = self.frameAt(dir);
        const height = self.heightAt(frame);
        switch (self.spec.kind) {
            .planet => {
                const normal = normalize(dir) orelse [3]f32{ 0, 1, 0 };
                const distance = self.spec.radius + height;
                return .{ normal[0] * distance, normal[1] * distance, normal[2] * distance };
            },
            .volume => return .{ dir[0], height, dir[2] },
        }
    }

    /// Where the surface can be: a planet's radii, a volume's heights —
    /// caves included below, the highest peak above.
    pub fn shell(self: *const Field) Shell {
        // Over a map a hole can go as deep as there are chunks.
        if (self.spec.window) |window| return .{ .inner = window.base[1], .outer = window.top };
        const cave_depth = self.graph.caveDepth();
        return switch (self.spec.kind) {
            .planet => .{ .inner = @max(self.spec.radius - self.spec.max_height - cave_depth, 0), .outer = self.spec.radius + self.spec.max_height },
            .volume => .{ .inner = -self.spec.max_height - cave_depth, .outer = self.spec.max_height },
        };
    }

    /// Half the side of the cube the octree covers.
    pub fn rootHalf(self: *const Field) f32 {
        return switch (self.spec.kind) {
            .planet => self.shell().outer * 1.0625,
            .volume => self.spec.volumeHalf(),
        };
    }

    /// Whether a box (min, max) can hold any surface: it reaches into the
    /// shell, or — for a volume — touches the box's own walls or floor. A
    /// box that cannot is neither split nor sampled.
    pub fn boxMayHaveSurface(self: *const Field, min: [3]f32, max: [3]f32) bool {
        const where = self.shell();
        switch (self.spec.kind) {
            .planet => {
                // Nearest and farthest distance from the centre to the box.
                var near_sq: f32 = 0;
                var far_sq: f32 = 0;
                for (0..3) |axis| {
                    const below = @max(min[axis], 0);
                    const above = @max(-max[axis], 0);
                    const near = @max(below, above);
                    near_sq += near * near;
                    const far = @max(@abs(min[axis]), @abs(max[axis]));
                    far_sq += far * far;
                }
                return far_sq >= where.inner * where.inner and near_sq <= where.outer * where.outer;
            },
            .volume => {
                const half = [3]f32{ self.spec.size[0] * 0.5, self.spec.size[1] * 0.5, self.spec.size[2] * 0.5 };
                // Outside the box entirely: air only.
                if (min[0] > half[0] or max[0] < -half[0] or min[2] > half[2] or max[2] < -half[2]) return false;
                if (min[1] > half[1] or max[1] < -half[1]) return false;
                // Through the height band, or touching a wall or the floor.
                if (max[1] >= where.inner and min[1] <= where.outer) return true;
                if (min[0] <= -half[0] or max[0] >= half[0] or min[2] <= -half[2] or max[2] >= half[2]) return true;
                return min[1] <= -half[1];
            },
        }
    }
};

fn length(p: [3]f32) f32 {
    return @sqrt(p[0] * p[0] + p[1] * p[1] + p[2] * p[2]);
}

fn normalize(p: [3]f32) ?[3]f32 {
    const len = length(p);
    if (len < 1e-6) return null;
    const inv = 1.0 / len;
    return .{ p[0] * inv, p[1] * inv, p[2] * inv };
}

/// Two unit tangents perpendicular to a unit normal, chosen from the axis
/// least aligned with it — a fixed rule, so the same point always gets the
/// same frame.
fn tangentsOf(normal: [3]f32) [2][3]f32 {
    const ax = @abs(normal[0]);
    const ay = @abs(normal[1]);
    const az = @abs(normal[2]);
    const helper: [3]f32 = if (ax <= ay and ax <= az) .{ 1, 0, 0 } else if (ay <= az) .{ 0, 1, 0 } else .{ 0, 0, 1 };
    const t1 = normalize(cross(helper, normal)) orelse [3]f32{ 1, 0, 0 };
    const t2 = cross(normal, t1);
    return .{ t1, t2 };
}

fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// Signed distance to a box of `size` centred on the origin.
fn boxDistance(p: [3]f32, size: [3]f32) f32 {
    const qx = @abs(p[0]) - size[0] * 0.5;
    const qy = @abs(p[1]) - size[1] * 0.5;
    const qz = @abs(p[2]) - size[2] * 0.5;
    const ox = @max(qx, 0);
    const oy = @max(qy, 0);
    const oz = @max(qz, 0);
    return @sqrt(ox * ox + oy * oy + oz * oz) + @min(@max(qx, @max(qy, qz)), 0);
}

test {
    _ = @import("field_tests.zig");
}
