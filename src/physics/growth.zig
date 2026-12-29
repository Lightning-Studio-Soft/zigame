//! **What grows, as the shapes a body meets** (docs/PHYSICS.md → "What grows,
//! solid"): every place of a solid `TerrainScatter` rule as one simple form, turned,
//! sized and put where it is drawn. `jolt_growth.zig` makes a body of them.
//!
//! - **As it is drawn.** A cube, a cone, a cylinder, a torus and a sheet are the
//!   renderer's to the millimetre. So is a sphere more than `boulder_from` in
//!   radius; a smaller one is within a hundredth of its radius, and cheaper. On a
//!   terrain stretched unevenly, nearly: a form cannot be sheared.
//! - **The same on every machine.** Sums, products and square roots alone, in the
//!   order written: a library's own sine is not the same everywhere, and a body
//!   that rolls against one of these would tell.
const std = @import("std");
const scatter = @import("../terrain/scatter.zig");
const terrain_scatter = @import("../components/terrain_scatter.zig");
const asset_path = @import("../assets/asset_path.zig");

const ScatterRule = terrain_scatter.ScatterRule;

/// A shape there is one of, a metre each way, for all the things that have it.
pub const Form = enum(u32) {
    /// A `cube`.
    box,
    /// A small `sphere`, as big one way as the others.
    ball,
    /// A small `sphere` that is not.
    pebble,
    /// A big `sphere`: the triangles that are drawn.
    boulder,
    /// A `cylinder`.
    drum,
    /// A `cone`.
    cone,
    /// A `torus`.
    ring,
    /// A `plane`, `sheet_thickness` thick.
    sheet,
    /// A trunk.
    post,
    /// From `form_count` on: a model of the project's (`Model.form`).
    _,
};
pub const form_count = @typeInfo(Form).@"enum".field_names.len;

/// A model of the project's as a body meets it: a few of its triangles, there once for all its copies.
pub const Model = struct {
    /// No other model has it, and neither has this one once its file is another.
    form: Form,
    /// Metres along the longest side of its box. Its corners and its box are
    /// multiples of that, so a model of a millimetre that is drawn a metre large
    /// is as good a shape as one of a metre.
    unit: f32,
    corners: []const [3]f32,
    triangles: []const u32,
    bounds: Bounds,
    /// Metres from its own origin to the furthest corner of its box.
    radius: f32,
};

/// Metres of radius from which a `sphere` is made of its triangles.
pub const boulder_from: f32 = 1.5;
/// How thick a `plane` is.
const sheet_thickness: f32 = 0.02;
/// The side of a `plane` at a scale of 1 (`world_renderer.plane_size`).
const sheet_side: f32 = 10;
/// Between a ball as it is drawn at its corners and in the middle of its faces.
const ball_share: f32 = 0.996;
/// What is thinner than this many metres one way stops nothing.
const thinnest: f32 = 0.001;
const longest: f32 = 1.0e4;

/// One thing, in the space of the body it is part of (`JPC_ZG_Grown`).
pub const Thing = extern struct {
    position: [3]f32,
    /// x, y, z, w.
    rotation: [4]f32,
    scale: [3]f32,
    form: Form,
    /// Metres across, from whichever side it is widest: a camera looks past what
    /// is narrower than it says (`StaticCast.min_width`).
    width: f32,

    comptime {
        std.debug.assert(@sizeOf(Thing) == 48);
    }
};

/// From its low corner to its high one.
pub const Bounds = struct {
    min: [3]f32 = @splat(std.math.inf(f32)),
    max: [3]f32 = @splat(-std.math.inf(f32)),

    pub fn empty(self: Bounds) bool {
        return !(self.min[0] <= self.max[0]);
    }

    fn add(self: *Bounds, middle: [3]f32, half: [3]f32) void {
        for (&self.min, &self.max, middle, half) |*low, *high, at, reach| {
            low.* = @min(low.*, at - reach);
            high.* = @max(high.*, at + reach);
        }
    }
};

/// The meshes a rule may name, as the renderer knows them.
const Mesh = enum { cube, sphere, plane, cylinder, cone, torus, model };

/// What a solid rule grows: what every place of it has in common.
pub const Kind = struct {
    mesh: Mesh,
    trunk: bool,
    /// Metres across of the trunk of one as tall as the rule says.
    trunk_width: f32,
    /// How tall that is.
    height: f32,
    /// What it is a copy of, for a `model`.
    model: ?*const Model = null,

    /// Null for a rule nothing of which stops a body: it says so, or nothing of it
    /// is ever drawn.
    pub fn of(rule: *const ScatterRule) ?Kind {
        return ofRule(rule, null);
    }

    /// `of`, with the model the rule names, once it was read.
    pub fn ofRule(rule: *const ScatterRule, model: ?*const Model) ?Kind {
        if (rule.solid == .none or scatter.pitchOf(rule) == null) return null;
        if (!(rule.draw_distance > 0) or !std.math.isFinite(rule.draw_distance)) return null;
        // A trunk is a post whatever its crown looks like.
        const named = std.meta.stringToEnum(Mesh, rule.getMesh());
        if (named == .model) return null;
        const mesh = if (isModel(rule.getMesh())) Mesh.model else named orelse return null;
        if (mesh == .model and rule.solid == .whole and model == null) return null;
        const height = @abs(rule.scale[1]);
        const trunk = rule.solid == .trunk;
        if (trunk and !(height > thinnest and rule.trunk_width > thinnest and std.math.isFinite(rule.trunk_width))) return null;
        return .{ .mesh = mesh, .trunk = trunk, .trunk_width = rule.trunk_width, .height = height, .model = model };
    }

    /// Copies of a model, each as it was put.
    pub fn ofCopies(model: *const Model) Kind {
        return .{ .mesh = .model, .trunk = false, .trunk_width = 0, .height = 1, .model = model };
    }

    /// Metres of the terrain's own space the furthest part of one may be from the
    /// point it stands on, sideways.
    pub fn reachOf(self: Kind, rule: *const ScatterRule) f32 {
        const larger = 1 + std.math.clamp(finiteOr(rule.scale_jitter, 0), 0, 0.9);
        const tall = @abs(finiteOr(rule.scale[1], 1));
        // One that leans has its top to the side of its foot.
        const leaning: f32 = if (rule.tilt > 0) tall else 0;
        if (self.trunk) return (leaning + self.trunk_width) * larger;
        if (self.mesh == .model) return self.model.?.radius * @max(tall, @abs(finiteOr(rule.scale[0], 1)), @abs(finiteOr(rule.scale[2], 1))) * larger;
        const across = @abs(finiteOr(rule.scale[0], 1)) + @abs(finiteOr(rule.scale[2], 1));
        const wide: f32 = switch (self.mesh) {
            .plane => sheet_side,
            .torus => 1.3,
            else => 1,
        };
        return (leaning + across * wide) * larger;
    }

    /// How far up or down one may reach from the point it stands on, before the rule sinks it.
    pub fn tallOf(self: Kind, rule: *const ScatterRule) f32 {
        const tall = @abs(finiteOr(rule.scale[1], 1)) * 2;
        return if (self.mesh == .model and !self.trunk) @max(tall, self.reachOf(rule)) else tall;
    }

    /// The thing at a place, in the space of a body that stands where the terrain's
    /// own space has `anchor` once it is stretched, or null for one that is too thin
    /// to stop anything. `bounds` grows to hold it.
    pub fn thingAt(self: Kind, placed: *const scatter.Placed, stretch: [3]f32, anchor: [3]f32, bounds: *Bounds) ?Thing {
        const along_x = stretched(placed.axis_x, stretch);
        const along_y = stretched(placed.axis_y, stretch);
        const along_z = stretched(placed.axis_z, stretch);
        const sizes = [3]f32{ lengthOf(along_x), lengthOf(along_y), lengthOf(along_z) };
        // What is modelled small may be drawn larger by as much.
        const own = if (self.mesh == .model and !self.trunk) self.model.?.unit else 1;
        for (sizes) |size| if (!(size * @min(own, 1) <= longest)) return null;
        // Its own turn, with its height kept where it points: a terrain that is
        // stretched unevenly may lean the other two against each other.
        const up = unit(along_y, sizes[1]) orelse return null;
        const side = perpendicular(along_x, up) orelse perpendicular(along_z, up) orelse return null;
        const front = cross(side, up);
        const axes = [3][3]f32{ side, up, front };

        var form: Form = .post;
        var scale: [3]f32 = undefined;
        var lift: f32 = 0.5;
        if (self.trunk) {
            const larger = lengthOf(placed.axis_y) / self.height;
            const width = self.trunk_width * larger * (stretch[0] + stretch[2]) * 0.5;
            scale = .{ width, sizes[1], width };
        } else switch (self.mesh) {
            .plane => {
                form = .sheet;
                lift = 0;
                scale = .{ sizes[0] * sheet_side, sheet_thickness, sizes[2] * sheet_side };
            },
            .sphere => {
                const widest = @max(sizes[0], sizes[1], sizes[2]);
                const even = widest - @min(sizes[0], sizes[1], sizes[2]) <= 0.001 * widest;
                form = if (widest > 2 * boulder_from) .boulder else if (even) .ball else .pebble;
                scale = if (form == .ball) @splat(widest * ball_share) else sizes;
            },
            .cube => {
                form = .box;
                scale = sizes;
            },
            .cylinder => {
                form = .drum;
                scale = sizes;
            },
            .cone => {
                form = .cone;
                scale = sizes;
            },
            .torus => {
                form = .ring;
                scale = sizes;
            },
            .model => {
                form = self.model.?.form;
                lift = 0;
                for (&scale, sizes) |*by, size| by.* = size * own;
                // A copy that is turned inside out stays so.
                if (front[0] * along_z[0] + front[1] * along_z[1] + front[2] * along_z[2] < 0) scale[2] = -scale[2];
            },
        }
        for (scale) |size| if (!(@abs(size) >= thinnest)) return null;

        var position: [3]f32 = undefined;
        for (&position, placed.position, stretch, along_y, anchor) |*lane, at, by, tall, from| lane.* = (at * by - from) + tall * lift;
        var middle = position;
        var half: [3]f32 = undefined;
        if (form == .post or self.mesh != .model) {
            half = halfExtents(form, axes, scale);
        } else {
            const box = &self.model.?.bounds;
            var size: [3]f32 = undefined;
            for (axes, scale, box.min, box.max, &size) |axis, by, low, high, *whole| {
                whole.* = (high - low) * by;
                for (&middle, axis) |*lane, share| lane.* += share * by * (low + high) * 0.5;
            }
            half = halfExtents(.box, axes, size);
        }
        for (position, middle, half) |at, about, reach| if (!std.math.isFinite(at) or !std.math.isFinite(about) or !std.math.isFinite(reach)) return null;
        bounds.add(middle, half);
        return .{ .position = position, .rotation = quaternionOf(axes), .scale = scale, .form = form, .width = 2 * @max(half[0], half[2]) };
    }
};

/// Whether a rule's mesh is a file of the project's.
pub fn isModel(mesh: []const u8) bool {
    return asset_path.kindOf(asset_path.parseRef(mesh).path) == .gltf;
}

/// Half of what a form takes up along x, y and z.
fn halfExtents(form: Form, axes: [3][3]f32, scale: [3]f32) [3]f32 {
    var half: [3]f32 = undefined;
    for (&half, 0..) |*lane, axis| {
        const wide = axes[0][axis] * scale[0];
        const tall = axes[1][axis] * scale[1];
        const deep = axes[2][axis] * scale[2];
        lane.* = 0.5 * switch (form) {
            .box, .sheet => @abs(wide) + @abs(tall) + @abs(deep),
            .ball, .pebble, .boulder => @sqrt(wide * wide + tall * tall + deep * deep),
            .drum, .cone, .post => @sqrt(wide * wide + deep * deep) + @abs(tall),
            .ring => 1.3 * @sqrt(wide * wide + deep * deep) + 0.3 * @abs(tall),
            // A model has a box of its own.
            _ => unreachable,
        };
    }
    return half;
}

/// The turn that takes x, y and z to three axes square to each other.
fn quaternionOf(axes: [3][3]f32) [4]f32 {
    const right = axes[0];
    const up = axes[1];
    const front = axes[2];
    var turn: [4]f32 = undefined;
    const trace = right[0] + up[1] + front[2];
    // Whichever of the four is far from nothing is worked out first.
    if (trace > 0) {
        const root = @sqrt(trace + 1) * 2;
        turn = .{ (up[2] - front[1]) / root, (front[0] - right[2]) / root, (right[1] - up[0]) / root, 0.25 * root };
    } else if (right[0] >= up[1] and right[0] >= front[2]) {
        const root = @sqrt(@max(1 + right[0] - up[1] - front[2], 0)) * 2;
        turn = .{ 0.25 * root, (up[0] + right[1]) / root, (front[0] + right[2]) / root, (up[2] - front[1]) / root };
    } else if (up[1] >= front[2]) {
        const root = @sqrt(@max(1 + up[1] - right[0] - front[2], 0)) * 2;
        turn = .{ (up[0] + right[1]) / root, 0.25 * root, (front[1] + up[2]) / root, (front[0] - right[2]) / root };
    } else {
        const root = @sqrt(@max(1 + front[2] - right[0] - up[1], 0)) * 2;
        turn = .{ (front[0] + right[2]) / root, (front[1] + up[2]) / root, 0.25 * root, (right[1] - up[0]) / root };
    }
    const length = @sqrt(turn[0] * turn[0] + turn[1] * turn[1] + turn[2] * turn[2] + turn[3] * turn[3]);
    if (!(length > 0.5)) return .{ 0, 0, 0, 1 };
    for (&turn) |*lane| lane.* /= length;
    return turn;
}

fn finiteOr(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

fn stretched(vector: [3]f32, by: [3]f32) [3]f32 {
    return .{ vector[0] * by[0], vector[1] * by[1], vector[2] * by[2] };
}

fn lengthOf(vector: [3]f32) f32 {
    return @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
}

fn unit(vector: [3]f32, length: f32) ?[3]f32 {
    if (!(length > 1e-9)) return null;
    return .{ vector[0] / length, vector[1] / length, vector[2] / length };
}

/// `vector` without what of it goes along `up`, a metre long.
fn perpendicular(vector: [3]f32, up: [3]f32) ?[3]f32 {
    const length = lengthOf(vector);
    const along = vector[0] * up[0] + vector[1] * up[1] + vector[2] * up[2];
    const left = [3]f32{ vector[0] - up[0] * along, vector[1] - up[1] * along, vector[2] - up[2] * along };
    const rest = lengthOf(left);
    if (!(rest > 1e-3 * length)) return null;
    return unit(left, rest);
}

fn cross(one: [3]f32, other: [3]f32) [3]f32 {
    return .{ one[1] * other[2] - one[2] * other[1], one[2] * other[0] - one[0] * other[2], one[0] * other[1] - one[1] * other[0] };
}

// ─── The forms ─────────────────────────────────────────────────────────────

/// How the renderer cuts what is round (`world_renderer.Primitive`).
const segments = 32;
const rings = 20;
const tube_segments = 16;
/// The corners of a pebble: as many as a hull takes, less two.
const pebble_corners = 254;

/// A form as corners, and for one that is no hull of them the triangles between.
pub const Solid = struct {
    corners: []const [3]f32,
    triangles: []const u32,

    pub fn deinit(self: Solid, allocator: std.mem.Allocator) void {
        allocator.free(self.corners);
        allocator.free(self.triangles);
    }
};

/// The corners of the forms that have any: null for a box, a ball, a sheet and a
/// post.
pub fn solidOf(allocator: std.mem.Allocator, form: Form) error{OutOfMemory}!?Solid {
    var corners: std.ArrayList([3]f32) = .empty;
    errdefer corners.deinit(allocator);
    var triangles: std.ArrayList(u32) = .empty;
    errdefer triangles.deinit(allocator);
    switch (form) {
        .box, .ball, .sheet, .post, _ => return null,
        .drum => for (0..segments) |step| {
            const at = turned(step * (parts / segments));
            try corners.append(allocator, scaledPoint(.{ at[0], 1, at[1] }, 0.5));
            try corners.append(allocator, scaledPoint(.{ at[0], -1, at[1] }, 0.5));
        },
        .cone => {
            try corners.append(allocator, .{ 0, 0.5, 0 });
            for (0..segments) |step| {
                const at = turned(step * (parts / segments));
                try corners.append(allocator, scaledPoint(.{ at[0], -1, at[1] }, 0.5));
            }
        },
        .pebble => {
            // Evenly spread: each a little lower than the last and the golden angle
            // further round.
            const golden = [2]f64{ -0.73736887807831974, 0.67549029426152385 };
            var at = [2]f64{ 1, 0 };
            for (0..pebble_corners) |index| {
                const height = 1 - @as(f64, @floatFromInt(2 * index + 1)) / pebble_corners;
                const wide = @sqrt(1 - height * height);
                try corners.append(allocator, scaledPoint(.{ at[0] * wide, height, at[1] * wide }, 0.5));
                turnBy(&at, golden);
            }
        },
        .boulder => {
            try corners.append(allocator, .{ 0, 0.5, 0 });
            for (1..rings) |ring| {
                const down = turned(ring * (parts / (2 * rings)));
                for (0..segments) |step| {
                    const at = turned(step * (parts / segments));
                    try corners.append(allocator, scaledPoint(.{ down[1] * at[0], down[0], down[1] * at[1] }, 0.5));
                }
            }
            try corners.append(allocator, .{ 0, -0.5, 0 });
            const last: u32 = @intCast(corners.items.len - 1);
            for (0..segments) |step| {
                const here: u32 = @intCast(step);
                const next: u32 = @intCast((step + 1) % segments);
                try triangles.appendSlice(allocator, &.{ 0, 1 + next, 1 + here });
                for (0..rings - 2) |ring| {
                    const above: u32 = @intCast(1 + ring * segments);
                    try quad(allocator, &triangles, above + here, above + next, above + segments + here, above + segments + next);
                }
                try triangles.appendSlice(allocator, &.{ last - segments + here, last - segments + next, last });
            }
        },
        .ring => {
            for (0..segments) |step| {
                const at = turned(step * (parts / segments));
                for (0..tube_segments) |round| {
                    const tube = turned(round * (parts / tube_segments));
                    const out = 0.5 + 0.15 * tube[0];
                    try corners.append(allocator, scaledPoint(.{ out * at[0], 0.15 * tube[1], out * at[1] }, 1));
                }
            }
            for (0..segments) |step| for (0..tube_segments) |round| {
                const here: u32 = @intCast(step * tube_segments);
                const next: u32 = @intCast((step + 1) % segments * tube_segments);
                const one: u32 = @intCast(round);
                const other: u32 = @intCast((round + 1) % tube_segments);
                try quad(allocator, &triangles, here + one, here + other, next + one, next + other);
            };
        },
    }
    const owned = try corners.toOwnedSlice(allocator);
    errdefer allocator.free(owned);
    return .{ .corners = owned, .triangles = try triangles.toOwnedSlice(allocator) };
}

/// Two triangles, seen from outside against the clock as every mesh's.
fn quad(allocator: std.mem.Allocator, triangles: *std.ArrayList(u32), top_left: u32, top_right: u32, bottom_left: u32, bottom_right: u32) error{OutOfMemory}!void {
    try triangles.appendSlice(allocator, &.{ top_left, top_right, bottom_left, top_right, bottom_right, bottom_left });
}

fn scaledPoint(point: [3]f64, by: f64) [3]f32 {
    return .{ @floatCast(point[0] * by), @floatCast(point[1] * by), @floatCast(point[2] * by) };
}

/// Parts of a full turn every form's angles are whole numbers of.
const parts = 160;

/// The cosine and the sine of so many parts of a turn.
fn turned(count: usize) [2]f64 {
    var at = [2]f64{ 1, 0 };
    for (0..count % parts) |_| turnBy(&at, .{ 0.99922903624072290, 0.03925981575906861 });
    return at;
}

/// Turn `at` by the angle whose cosine and sine `by` holds.
fn turnBy(at: *[2]f64, by: [2]f64) void {
    const across = at[0] * by[0] - at[1] * by[1];
    const down = at[0] * by[1] + at[1] * by[0];
    at.* = .{ across, down };
}

test {
    _ = @import("growth_tests.zig");
}
