//! Rasterise only nearby UV triangles. The footprint, facing and occlusion
//! are all measured in the posed world. Duplicate UV islands therefore
//! receive the same stroke, with an extra texel around their boundaries.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const edits = @import("edits.zig");
const maps = @import("maps.zig");
const blade = @import("blade.zig");
const surface = @import("surface.zig");
const World = @import("../ecs/world.zig").World;
const Vec = math.Vec;
const float = maps.float;
const dot = surface.dot;
const scale = surface.scale;
const blend = surface.blend;
const unit = surface.unit;
const zero = math.vec3_zero;
const Pixel = edits.Pixel;
const Hit = surface.Hit;
const Animal = surface.Animal;
const Part = surface.Part;

pub const Tool = enum { cut, brush, dye, wet, dirt, grow };
/// Root labels allowed to change. No filter and an empty set are distinct.
pub const Regions = std.StaticBitSet(256);
pub const Options = struct {
    regions: ?Regions = null,
    tool: Tool,
    radius: f32 = 0.04,
    strength: f32 = 1,
    guard: f32 = 0.005,
    /// A cut with a guard only: how far past `radius` the hair rises from the guard back to
    /// its own length. Zero leaves a step.
    fade: f32 = 0,
    amount: ?f32 = null,
    direction: Vec = math.vec3_down,
    color: Vec = math.vec3_one,
    center: ?Vec = null,
    normal: ?Vec = null,
    end: ?Vec = null,
    /// With `end`: a straight blade that stands this deep in the coat.
    depth: ?f32 = null,
    /// Signed distances along the ray from hit.point to the sample.
    depth_near: f32 = -std.math.floatMax(f32),
    depth_far: f32 = std.math.floatMax(f32),
    stencil: ?@import("../image/png.zig").Image = null,
    /// Radians counterclockwise in the plane of the stamp.
    turn: f32 = 0,

    // A plain guard rides on the skin. Giving the blade an explicit pose
    // instead asks for a cut through the hair in world space.
    fn footprint(self: *const Options) Footprint {
        return switch (self.tool) {
            .cut => if (self.center == null and self.normal == null and self.end == null) .guard else .blade,
            .dye => if (self.stencil != null) .stamp else .tips,
            .wet, .dirt => if (self.stencil != null) .stamp else .roots,
            else => .roots,
        };
    }
};
pub const Result = struct {
    changed: u32 = 0,
    removed: f32 = 0,
    color: Vec = zero,
    samples: [6]Vec = undefined,
    count: usize = 0,
};

/// Short hair stands up, long hair falls over by its own weight. How much a hair
/// of this many metres leans, as a share of what it does from four centimetres on.
pub fn leaning(length: f32) f32 {
    return 0.25 + 0.75 * std.math.pow(f32, @min(length / 0.04, 1), 0.8);
}

/// The way a hair leans once its length goes from so many metres to so many.
fn relean(shape: *Pixel, before: f32, after: f32) void {
    const by = leaning(after) / leaning(before);
    for (shape[0..3]) |*part| part.* = @intFromFloat(@round(std.math.clamp(127.5 + (float(part.*) - 127.5) * by, 0, 255)));
}

/// How high above its root a hair ends that leans this far, as a share of its
/// length: the curve of `surface.zig` without wind and weight.
fn rise(angle: f32) f32 {
    return 0.28 + 0.72 * zm.cos(angle);
}

/// The share of its length at which a hair, standing up as it is cut, ends at the
/// height where the one that still leans would end at `keep`. `now` is its length
/// in metres and `original` the one it grew to.
fn settle(shape: Pixel, now: f32, original: f32, keep: f32) f32 {
    const lean = scale(maps.unpack(shape), 2) - math.vec3_one;
    const angle = @min(@sqrt(dot(lean, lean)), 1) * std.math.pi / 2.0;
    var share = keep;
    for (0..4) |_| share = keep * rise(angle) / rise(angle * leaning(share * original) / leaning(now));
    return share;
}

// Blend all three lanes together. As in the scalar stroke, divide by
// 255 before mixing and round only after clamping. Preserve length/alpha.
fn mixRgb(pixel: Pixel, target: Vec, strength: f32) Pixel {
    const full: Vec = @splat(255);
    const start = @as(Vec, @floatFromInt(@as(@Vector(4, u8), pixel))) / full;
    const mixed = surface.mix(start, target, strength);
    const bytes: @Vector(4, u8) = @intFromFloat(@round(@min(@max(mixed, zero), @as(Vec, @splat(1))) * full));
    return .{ bytes[0], bytes[1], bytes[2], pixel[3] };
}

// Orthographic depth of the skin along the stroke. Shadows on the far
// side of a fold are rejected even when both surfaces face the brush.
const Depth = struct {
    const size = 36;
    grid: [size * size]f32,
    factor: f32,
    fn cell(self: *const Depth, point: Vec) Vec {
        return scale(point, self.factor) + math.vec2(size / 2, size / 2);
    }
    fn visible(self: *const Depth, point: Vec) bool {
        const xy = self.cell(point);
        if (!(xy[0] >= 0 and xy[0] < size and xy[1] >= 0 and xy[1] < size)) return false;
        if (!std.math.isFinite(point[2])) return false;
        const col: usize = @intFromFloat(xy[0]);
        const row: usize = @intFromFloat(xy[1]);
        return point[2] <= self.grid[row * size + col] + 1.6 / self.factor;
    }
    fn fill(self: *Depth, first: Vec, second: Vec, third: Vec, min: Vec, max: Vec) void {
        const low = self.cell(min);
        const high = self.cell(max);
        // A cell matters only at its centre. Most distant triangles do
        // not cover even one cell, including at the edge of the brush.
        const left = maps.bound(low[0] + 0.49999, size) orelse return;
        const right = maps.bound(high[0] + 0.50001, size) orelse return;
        if (left >= right) return;
        const top = maps.bound(low[1] + 0.49999, size) orelse return;
        const bottom = maps.bound(high[1] + 0.50001, size) orelse return;
        if (top >= bottom) return;
        const one = self.cell(first);
        const two = self.cell(second);
        const three = self.cell(third);
        for (top..bottom) |row| for (left..right) |col| {
            const point = math.vec2(float(col) + 0.5, float(row) + 0.5);
            const weights = surface.intersection(one - point, two - point, three - point) orelse continue;
            const idx = row * size + col;
            self.grid[idx] = @min(self.grid[idx], blend(first, second, third, weights)[2]);
        };
    }
};

// Keep the footprint choice outside the hot loop. Only a posed blade
// needs a curve intersection. Dye and all stamps project the bent tips.
const Footprint = enum {
    guard,
    blade,
    tips,
    stamp,
    roots,

    fn atTips(kind: Footprint) bool {
        return kind == .tips or kind == .stamp;
    }
};

// A depth cell represents its centre. On steep skin or at the edge
// of a fold that can be in front of a perfectly visible root. Confirm
// a rejection at the root itself, with the same front faces and bias.
// Neighbouring hidden roots usually have the same blocker.
const Blocker = struct {
    part: *const Part,
    tri: usize,

    fn covers(self: Blocker, point: Vec) bool {
        const ia, const ib, const ic = self.part.ids(self.tri);
        return inFront(.{ self.part.projected[ia], self.part.projected[ib], self.part.projected[ic] }, point);
    }
};

/// Whether a face, seen along the stroke, lies before `point`.
pub fn inFront(face: [3]Vec, point: Vec) bool {
    const first = face[0] - point;
    const second = face[1] - point;
    const third = face[2] - point;
    if (@min(first[2], second[2], third[2]) >= 0) return false;
    const weights = surface.intersection(first, second, third) orelse return false;
    return blend(first, second, third, weights)[2] < 0;
}

// Two hairs of a stencil can stand on either side of an edge, so each point is held
// against the faces themselves. A grid over the stencil, as fine as those are many,
// knows which of them reach into a cell, and how near the nearest comes: most hair
// that shows stands before all of them.
pub const StampFaces = struct {
    /// The most cells along one side, and how often a face may be listed on average.
    const most_side = 512;
    const most_lists = 32;
    /// A face this near to a cell is in it too: a point beside an edge may round over it.
    const slack = 0.001;

    /// Its faces are the ones in `order` from `first` to the next cell's.
    const Cell = struct { first: u32 = 0, nearest: f32 = std.math.inf(f32) };

    faces: std.ArrayList([3]Vec) = .empty,
    cells: []Cell = &.{},
    order: []u32 = &.{},
    side: u32 = 0,
    factor: f32 = 0,

    pub fn deinit(self: *StampFaces, alloc: std.mem.Allocator) void {
        self.faces.deinit(alloc);
        alloc.free(self.cells);
        alloc.free(self.order);
    }

    /// Lay the grid over a stencil of `radius`, once all its faces are known.
    pub fn sort(self: *StampFaces, alloc: std.mem.Allocator, radius: f32) !void {
        const faces = self.faces.items;
        if (faces.len == 0) return;
        self.side = @intFromFloat(@min(most_side, @ceil(@sqrt(2 * float(faces.len)))));
        // Large faces that lie over one another would fill every cell of a fine grid.
        const total = while (true) : (self.side = self.side / 2 + self.side % 2) {
            self.factor = float(self.side) * 0.5 / radius;
            if (self.listed()) |sum| break sum;
        };
        // One cell more ends the last list.
        self.cells = try alloc.alloc(Cell, @as(usize, self.side) * self.side + 1);
        @memset(self.cells, .{});
        self.order = try alloc.alloc(u32, total);
        for (faces) |face| {
            const box = self.cover(face);
            const nearest = @min(face[0][2], face[1][2], face[2][2]);
            for (box.top..box.bottom) |row| for (self.cells[row * self.side ..][box.left..box.right]) |*cell| {
                cell.first += 1;
                cell.nearest = @min(cell.nearest, nearest);
            };
        }
        // From how many each has to where its list ends. Filled from there, it is where it begins.
        var end: u32 = 0;
        for (self.cells) |*cell| {
            end += cell.first;
            cell.first = end;
        }
        var index = faces.len;
        while (index > 0) {
            index -= 1;
            const box = self.cover(faces[index]);
            for (box.top..box.bottom) |row| for (self.cells[row * self.side ..][box.left..box.right]) |*cell| {
                cell.first -= 1;
                self.order[cell.first] = @intCast(index);
            };
        }
    }

    /// How long all lists are together, or null where they are too long for a grid this fine.
    /// It counts in 32 bits on every machine, as a browser does: one face more than fits adds
    /// `most_side` times `most_side` at most, and with that it ends.
    fn listed(self: *const StampFaces) ?u32 {
        const faces = self.faces.items;
        const most: u32 = @intCast(@min(most_lists * @as(u64, faces.len), std.math.maxInt(u32) - most_side * most_side));
        var sum: u32 = 0;
        for (faces) |face| {
            const box = self.cover(face);
            sum += @intCast((box.right - box.left) * (box.bottom - box.top));
            if (sum > most) return null;
        }
        return sum;
    }

    fn place(self: *const StampFaces, point: Vec) Vec {
        return scale(point, self.factor) + math.vec2(float(self.side) * 0.5, float(self.side) * 0.5);
    }

    /// The cells a face reaches into, up to but without `right` and `bottom`.
    fn cover(self: *const StampFaces, face: [3]Vec) struct { left: usize, right: usize, top: usize, bottom: usize } {
        const low = self.place(@min(face[0], face[1], face[2])) - @as(Vec, @splat(slack));
        const high = self.place(@max(face[0], face[1], face[2])) + @as(Vec, @splat(slack));
        const last = self.side - 1;
        const left = maps.bound(low[0], last) orelse return .{ .left = 0, .right = 0, .top = 0, .bottom = 0 };
        const top = maps.bound(low[1], last) orelse return .{ .left = 0, .right = 0, .top = 0, .bottom = 0 };
        const right = maps.bound(high[0], last) orelse return .{ .left = 0, .right = 0, .top = 0, .bottom = 0 };
        const bottom = maps.bound(high[1], last) orelse return .{ .left = 0, .right = 0, .top = 0, .bottom = 0 };
        return .{ .left = left, .right = @as(usize, right) + 1, .top = top, .bottom = @as(usize, bottom) + 1 };
    }

    /// Whether any face lies before `point`.
    pub fn hide(self: *const StampFaces, point: Vec) bool {
        const xy = self.place(point);
        // A point that no number holds is nowhere, so nothing is painted there.
        const column = maps.bound(xy[0], self.side -| 1) orelse return true;
        const row = maps.bound(xy[1], self.side -| 1) orelse return true;
        if (self.side == 0) return false;
        const cells = self.cells[row * self.side + column ..][0..2];
        if (point[2] <= cells[0].nearest) return false;
        for (self.order[cells[0].first..cells[1].first]) |index| if (inFront(self.faces.items[index], point)) return true;
        return false;
    }
};

const Stroke = struct {
    world: *World,
    entity: u32,
    animal: *Animal,
    hit: Hit,
    options: Options,
    cutter: blade.Blade,
    result: Result = .{},
    depth: Depth,
    view: surface.Ray,
    stamp_faces: StampFaces = .{},
    /// How far behind a face a point still counts as on it (`hidden`).
    margin: f32,
    patch: ?*edits.Patch = null,
    last_blocker: ?Blocker = null,

    fn hidden(self: *const Stroke, point: Vec) bool {
        // A hair cut to nothing ends on the very face it grows from, and rounding
        // puts that end on either side of it.
        return self.stamp_faces.hide(point - math.vec3(0, 0, self.margin));
    }

    // A tip can dip behind the skin while the bend still shows. Try the
    // remaining levels used by raycast, starting halfway up the hair.
    fn visibleBend(self: *const Stroke, hair: blade.Hair) bool {
        for ([_]f32{ 0.5, 0.75, 0.25, 0.625, 0.375, 0.875, 0.125 }) |level| {
            const point = self.view.project(hair.at(level));
            if (@abs(point[0]) > self.options.radius or @abs(point[1]) > self.options.radius) continue;
            if (!self.hidden(point)) return true;
        }
        return false;
    }

    /// What the stencil has for a hair that is bent like this. Null where it ends beside the picture, on nothing of it, outside
    /// the depth, or where none of it shows.
    fn inkOn(self: *const Stroke, hair: blade.Hair) ?Vec {
        const opt = &self.options;
        const tip = hair.root + hair.tip;
        const offset = self.view.project(tip);
        if (@abs(offset[0]) > opt.radius or @abs(offset[1]) > opt.radius) return null;
        const depth = dot(tip - self.hit.point, self.view.direction);
        if (depth < opt.depth_near or depth > opt.depth_far) return null;
        const im = opt.stencil.?;
        const u = 0.5 + offset[0] / (2 * opt.radius);
        const v = 0.5 - offset[1] / (2 * opt.radius);
        if (!(u >= 0 and u < 1 and v >= 0 and v < 1)) return null;
        const ink_x = maps.bound(u * float(im.width), im.width - 1) orelse return null;
        const ink_y = maps.bound(v * float(im.height), im.height - 1) orelse return null;
        const index = (ink_y * im.width + ink_x) * 4;
        const ink = maps.unpack(im.rgba[index..][0..4].*);
        if (ink[3] == 0) return null;
        return if (self.hidden(offset) and !self.visibleBend(hair)) null else ink;
    }

    fn occluded(self: *Stroke, point: Vec) bool {
        const limit = point - math.vec3(0, 0, 1.6 / self.depth.factor);
        if (self.last_blocker) |blocker| if (blocker.covers(limit)) return true;
        for (self.animal.parts) |*part| {
            for (part.candidates[0..part.candidate_count]) |tri| {
                const blocker = Blocker{ .part = part, .tri = tri };
                if (blocker.covers(limit)) {
                    self.last_blocker = blocker;
                    return true;
                }
            }
        }
        return false;
    }

    fn change(self: *Stroke, map: usize, x: u32, y: u32, value: Pixel) !bool {
        const pixels = self.animal.maps.pixels[map];
        if (std.meta.eql(pixels[y * self.animal.maps.width + x], value)) return false;
        if (self.patch == null) {
            const store = &self.world.fur_edits;
            const alloc = self.world.allocator;
            const animal = self.animal;
            const patch = store.get(self.entity, animal.key) orelse blk: {
                var fresh = try edits.Patch.init(alloc, animal.maps.width, animal.maps.height, animal.key);
                errdefer fresh.deinit(alloc);
                break :blk try store.put(alloc, self.entity, fresh);
            };
            store.stamp(patch);
            animal.generation = patch.generation;
            animal.revision = patch.revision;
            self.patch = patch;
        }
        try self.patch.?.write(self.world.allocator, pixels, map, x, y, value);
        return true;
    }

    fn raster(self: *Stroke, part: *Part, tri: usize, comptime kind: Footprint) !void {
        const ia, const ib, const ic = part.ids(tri);
        const first = part.roots[ia];
        const second = part.roots[ib];
        const third = part.roots[ic];
        const opt = &self.options;
        const animal = self.animal;
        const ca = part.hair(ia, animal);
        const cb = part.hair(ib, animal);
        const cc = part.hair(ic, animal);
        if (dot(ca.normal + cb.normal + cc.normal, self.hit.normal) < 0) return;
        // Water and dirt move the end of a hair that they were laid on through a stencil. So the same stencil takes them off
        // where it ends now, and where it ended before.
        const lifts = kind == .stamp and opt.strength < 0;
        const kept = if (opt.tool == .wet) math.vec2(0, 1) else math.vec2(1, 0);
        const bare: [3]surface.Curve = if (lifts) .{ part.keeping(ia, animal, kept), part.keeping(ib, animal, kept), part.keeping(ic, animal, kept) } else undefined;
        if (kind == .blade or kind.atTips()) {
            const width = opt.radius;
            const center = self.cutter.center;
            var low: Vec = @splat(std.math.inf(f32));
            var high: Vec = @splat(-std.math.inf(f32));
            inline for (.{ first, second, third }, .{ ca, cb, cc }, .{ ia, ib, ic }) |root, hair, id| {
                const magnitude = if (kind == .blade) part.bound[id] * animal.coat.length else hair.reach;
                const end = root + scale(hair.tip, magnitude);
                if (kind.atTips()) {
                    const projected = self.view.project(end);
                    low = @min(low, projected);
                    high = @max(high, projected);
                } else {
                    const control = root + scale(scale(hair.half, 2) - scale(hair.tip, 0.5), magnitude);
                    low = @min(low, root, control, end);
                    high = @max(high, root, control, end);
                }
            }
            if (lifts) for ([_]Vec{ first, second, third }, bare) |root, hair| {
                const projected = self.view.project(root + scale(hair.tip, hair.reach));
                low = @min(low, projected);
                high = @max(high, projected);
            };
            if (kind.atTips()) {
                const slack = width + 0.008;
                if (low[0] > slack or low[1] > slack or high[0] < -slack or high[1] < -slack) return;
            } else {
                const other = opt.end orelse center;
                const slack: Vec = @splat(width + 0.004);
                if (@reduce(.Or, low > @max(center, other) + slack) or @reduce(.Or, high < @min(center, other) - slack)) return;
                if (opt.end == null) {
                    // Separate the control hull along a radial axis in the
                    // blade plane before visiting the individual texels.
                    const radial = surface.tangent(scale(first + second + third, 1.0 / 3.0) - center, self.cutter.axis);
                    const projected = unit(radial);
                    var nearest: f32 = std.math.inf(f32);
                    inline for (.{ first, second, third }, .{ ca, cb, cc }, .{ ia, ib, ic }) |root, hair, id| {
                        const base = dot(root - center, projected);
                        const direction = @min(0, dot(hair.tip, projected), dot(scale(hair.half, 2) - scale(hair.tip, 0.5), projected));
                        nearest = @min(nearest, base + direction * part.bound[id] * animal.coat.length);
                    }
                    if (nearest > width + 0.002) return;
                }
            }
        }
        const extent = math.vec2(float(animal.maps.width), float(animal.maps.height));
        const origin = part.uv(ia) * extent;
        const edge1 = part.uv(ib) * extent - origin;
        const edge2 = part.uv(ic) * extent - origin;
        const det = edge1[0] * edge2[1] - edge2[0] * edge1[1];
        if (!std.math.isFinite(det) or @abs(det) < 1e-7) return;
        const dx = scale(math.vec3(edge1[1] - edge2[1], edge2[1], -edge1[1]), 1 / det);
        const dy = scale(math.vec3(edge2[0] - edge1[0], -edge2[0], edge1[0]), 1 / det);
        // A hair's length is blended from the four texels around its root. At
        // the edge of a map piece they lie up to one texel outside it.
        // One row less and long hair stays in the blend along every seam.
        const pad = scale(@abs(dx) + @abs(dy), 1.001);
        const low = origin + @min(zero, edge1, edge2);
        const high = origin + @max(zero, edge1, edge2);
        const left = maps.bound(low[0] - 0.5, animal.maps.width) orelse return;
        const right = maps.bound(high[0] + 1.5, animal.maps.width) orelse return;
        const top = maps.bound(low[1] - 0.5, animal.maps.height) orelse return;
        const bottom = maps.bound(high[1] + 1.5, animal.maps.height) orelse return;
        if (left >= right or top >= bottom) return;
        // UV coverage never changes with the pose. Remember the row
        // ends, not a second copy of every texel's weights. Inside a row
        // each of the three linear half-space tests clips one interval.
        if (part.spans[tri] == null and bottom - top <= animal.remaining_rows) {
            const rows = try animal.arena.allocator().alloc(surface.Span, bottom - top);
            animal.remaining_rows -= rows.len;
            for (rows, top..) |*span, row| {
                const start = math.vec3(1, 0, 0) + scale(dy, float(row) + 0.5 - origin[1]);
                var begin = left;
                var end = right;
                while (begin < end and @reduce(.Or, start + scale(dx, float(begin) + 0.5 - origin[0]) < -pad)) begin += 1;
                while (end > begin and @reduce(.Or, start + scale(dx, float(end - 1) + 0.5 - origin[0]) < -pad)) end -= 1;
                span.* = .{ .left = @intCast(begin), .right = @intCast(end) };
            }
            part.spans[tri] = rows;
        }
        const spans = part.spans[tri];
        const factor = animal.coat.length / 255;
        const guarded = @ceil(opt.guard / factor - 0.0001);
        const limit_depth = opt.depth_near != -std.math.floatMax(f32) or opt.depth_far != std.math.floatMax(f32);
        const combs = if (opt.tool == .brush) [3]Vec{ ca.comb(opt.direction), cb.comb(opt.direction), cc.comb(opt.direction) } else undefined;
        for (top..bottom) |row| {
            const start = math.vec3(1, 0, 0) + scale(dy, float(row) + 0.5 - origin[1]);
            const begin = if (spans) |rows| rows[row - top].left else left;
            const end = if (spans) |rows| rows[row - top].right else right;
            for (begin..end) |col| {
                const weights = start + scale(dx, float(col) + 0.5 - origin[0]);
                if (spans == null and @reduce(.Or, weights < -pad)) continue;
                const idx = row * animal.maps.width + col;
                if (animal.maps.stamp[idx] == animal.maps.stroke) continue;
                if (opt.regions) |*mask| {
                    const region = if (animal.maps.regions) |labels| labels[idx] else 0;
                    if (!mask.isSet(region)) continue;
                }
                const authored = animal.maps.original[idx];
                if (authored == 0) continue;
                var shape = animal.maps.pixels[0][idx];
                if ((kind == .guard or kind == .blade) and float(shape[3]) <= guarded) continue;
                const root = blend(first, second, third, weights);
                const endpoint = blend(ca.tip, cb.tip, cc.tip, weights);
                const length = float(shape[3]) * factor;
                const tip = root + scale(endpoint, length);
                const offset = switch (kind) {
                    .stamp => self.view.project(tip),
                    .tips => surface.tangent(tip - self.hit.point, self.view.direction),
                    else => root - self.hit.root,
                };
                if (kind == .stamp and !lifts and (@abs(offset[0]) > opt.radius or @abs(offset[1]) > opt.radius)) continue;
                const reach = dot(offset, offset) / (opt.radius * opt.radius);
                if (!std.math.isFinite(reach)) continue;
                if (kind == .guard and dot(offset, offset) > (opt.radius + opt.fade) * (opt.radius + opt.fade)) continue;
                if ((kind == .roots or kind == .tips) and reach >= 1) continue;
                if (limit_depth and kind != .stamp) {
                    const sample = if (kind == .tips) tip else root;
                    const depth = dot(sample - self.hit.point, self.view.direction);
                    if (depth < opt.depth_near or depth > opt.depth_far) continue;
                }
                const projection = blend(part.projected[ia], part.projected[ib], part.projected[ic], weights);
                const normal = blend(ca.normal, cb.normal, cc.normal, weights);
                if (dot(normal, self.view.direction) >= 0 or dot(normal, self.hit.normal) < 0.05) continue;
                if (kind != .stamp and !self.depth.visible(projection) and (kind != .guard or self.occluded(projection))) continue;
                const x: u32 = @intCast(col);
                const y: u32 = @intCast(row);
                const original = float(authored) * factor;
                var changed = false;
                if (kind == .guard or kind == .blade) {
                    if (kind == .blade and opt.end == null) {
                        const height = dot(self.cutter.center - root, self.cutter.axis);
                        // The shortened tip settles against this plane. A
                        // strand that already ends below it cannot get shorter.
                        const along = dot(endpoint, self.cutter.axis);
                        if (height > 0 and along > 0 and height >= original * along) continue;
                    }
                    const hair = blade.Hair{ .root = root, .half = scale(blend(ca.half, cb.half, cc.half, weights), original), .tip = scale(endpoint, original) };
                    const now = float(shape[3]) * factor;
                    var keep = if (kind == .guard) opt.guard / original else self.cutter.clip(hair, original);
                    if (kind == .blade and opt.end == null and keep < 1) keep = @max(opt.guard / original, settle(shape, now, original, keep));
                    var target: u8 = if (kind == .guard) @intFromFloat(guarded) else @intFromFloat(@min(255, @ceil(keep * float(authored) - 0.0001)));
                    if (kind == .guard) {
                        if (opt.amount) |amount| {
                            // Squared distance gives a smooth centre. Squaring the
                            // falloff also makes its slope zero at the rim. Round
                            // down the removal, never the length that remains.
                            const taper = 1 - reach;
                            const steps = @floor(amount * taper * taper / factor);
                            target = @intFromFloat(@max(guarded, float(shape[3]) - steps));
                            keep = float(target) / float(authored);
                        } else if (reach > 1) {
                            // The slope depends on the place alone, so a second
                            // pass takes nothing more. Its cube is flat at the
                            // guard and steep where long hair begins.
                            const out = (surface.norm(offset) - opt.radius) / opt.fade;
                            const most = opt.guard + (animal.coat.length - opt.guard) * out * out * out;
                            target = @intFromFloat(@min(255, @max(guarded, @ceil(most / factor - 0.0001))));
                            keep = float(target) / float(authored);
                        }
                    }
                    // The padded edge of the neighbour can name the same
                    // texel. Its first crossing owns it even on a repeat
                    // where the stored length is already exactly right.
                    if (target < authored) animal.maps.stamp[idx] = animal.maps.stroke;
                    if (target >= shape[3]) continue;
                    const taken = float(shape[3] - target) * factor;
                    relean(&shape, now, float(target) * factor);
                    shape[3] = target;
                    changed = try self.change(0, x, y, shape);
                    const result = &self.result;
                    result.removed += taken;
                    result.color += scale(maps.unpack(animal.maps.pixels[1][idx]), taken);
                    // Deterministic reservoir. Spread samples over the stroke.
                    const slot = if (result.changed < 6) result.changed else (result.changed *% 2654435761) % (result.changed + 1);
                    if (slot < 6) result.samples[slot] = hair.at(keep);
                    result.count = @min(6, result.changed + 1);
                } else {
                    var dye = opt.color;
                    const strength = if (kind == .stamp) stamp: {
                        var ink = self.inkOn(.{ .root = root, .half = scale(blend(ca.half, cb.half, cc.half, weights), length), .tip = scale(endpoint, length) });
                        if (lifts) if (self.inkOn(.{
                            .root = root,
                            .half = scale(blend(bare[0].half, bare[1].half, bare[2].half, weights), length),
                            .tip = scale(blend(bare[0].tip, bare[1].tip, bare[2].tip, weights), length),
                        })) |other| if (ink == null or other[3] > ink.?[3]) {
                            ink = other;
                        };
                        if (ink == null) continue;
                        dye *= ink.?;
                        break :stamp opt.strength * ink.?[3];
                    } else opt.strength * (1 - math.smoothstep(0.32, 1, reach));
                    if (strength == 0) continue;
                    switch (opt.tool) {
                        .cut => unreachable,
                        .dye => {
                            const color = mixRgb(animal.maps.pixels[1][idx], dye, strength);
                            changed = try self.change(1, x, y, color);
                        },
                        .grow => {
                            const before = float(shape[3]) * factor;
                            shape[3] = @intFromFloat(@round(math.lerpf(float(shape[3]), float(authored), strength)));
                            relean(&shape, before, float(shape[3]) * factor);
                            changed = try self.change(0, x, y, shape);
                        },
                        .brush, .wet, .dirt => {
                            var state = animal.maps.pixels[2][idx];
                            const channel: usize = if (opt.tool == .wet) 0 else if (opt.tool == .dirt) 1 else 2;
                            if (opt.tool == .brush) {
                                const way = unit(blend(combs[0], combs[1], combs[2], weights));
                                if (dot(way, way) > 0.1) {
                                    shape = mixRgb(shape, @as(Vec, @splat(0.5)) + scale(way, 0.44), strength);
                                    changed = try self.change(0, x, y, shape);
                                }
                            }
                            state[channel] = maps.byte(float(state[channel]) / 255 + strength);
                            changed = try self.change(2, x, y, state) or changed;
                        },
                    }
                }
                if (changed) self.result.changed += 1;
                animal.maps.stamp[idx] = animal.maps.stroke;
            }
        }
    }
};

pub fn apply(world: *World, entity: u32, animal: *Animal, hit: Hit, options: Options) !Result {
    var opt = options;
    if (opt.depth) |depth| opt.radius = depth;
    if (opt.tool == .cut and opt.guard >= animal.coat.length) return .{};
    const kind = opt.footprint();
    const normal = opt.normal orelse hit.normal;
    const center = opt.center orelse hit.root + scale(normal, opt.guard);
    const reach_extra = if (opt.end) |end| surface.norm(end - center) else 0;
    if (kind != .guard or opt.amount != null) opt.fade = 0;
    const footprint = opt.radius * (if (opt.stencil != null) @as(f32, 1.42) else 1) + reach_extra + opt.fade;
    const total = footprint + if (kind == .blade or kind.atTips()) animal.coat.length * 1.35 else 0;
    var view = surface.Ray.init(if (kind == .blade) center else if (kind.atTips()) hit.point else hit.root, hit.ray.direction);
    if (kind == .stamp) {
        // The picture and its depth grid turn together. Keep the wider
        // search for roots whose bent tips can still enter the picture.
        // The sines lose a huge angle, so what is left after whole turns goes in.
        const sine, const cosine = zm.sincos(@rem(opt.turn, std.math.tau));
        const right = view.right;
        view.right = scale(right, cosine) + scale(view.up, sine);
        view.up = scale(view.up, cosine) - scale(right, sine);
    }
    const grid_factor = if (kind == .stamp) Depth.size * 0.5 / opt.radius else (Depth.size * 0.5 - 1) / total;
    var stroke = Stroke{
        .world = world,
        .entity = entity,
        .animal = animal,
        .hit = hit,
        .options = opt,
        .view = view,
        .cutter = .{ .center = center, .axis = normal, .radius = opt.radius, .guard = opt.guard, .end = opt.end, .depth = opt.depth },
        .depth = .{ .factor = grid_factor, .grid = @splat(std.math.inf(f32)) },
        // A fiftieth of a cell, and what the world's coordinates round away out there.
        .margin = 0.02 / grid_factor + 4 * std.math.floatEps(f32) * @reduce(.Max, @abs(hit.point)),
    };
    defer stroke.stamp_faces.deinit(world.allocator);
    // Limit the depth pass to the footprint and account for bare parts too.
    for (animal.parts) |*part| {
        part.candidate_count = 0;
        if (!part.inView(view, total)) continue;
        part.project(view);
        if (part.min[0] > total or part.max[0] < -total or part.min[1] > total or part.max[1] < -total or part.min[2] > total) continue;
        for (0..part.triangleCount()) |tri| {
            const ia, const ib, const ic = part.ids(tri);
            const first = part.projected[ia];
            const second = part.projected[ib];
            const third = part.projected[ic];
            const low = @min(first, second, third);
            const high = @max(first, second, third);
            if (low[2] > total or low[0] > total or low[1] > total or high[0] < -total or high[1] < -total) continue;
            if ((second[0] - first[0]) * (third[1] - first[1]) < (third[0] - first[0]) * (second[1] - first[1])) continue;
            if (kind == .stamp) {
                if (low[0] <= opt.radius and high[0] >= -opt.radius and low[1] <= opt.radius and high[1] >= -opt.radius) {
                    try stroke.stamp_faces.faces.append(world.allocator, .{ first, second, third });
                }
            } else stroke.depth.fill(first, second, third, low, high);
            // A guard may need any front face for an exact depth query,
            // including bare skin and folds in front of the footprint.
            if (kind != .guard and (!part.coated or high[2] < -total)) continue;
            if (kind == .blade or kind.atTips()) {
                const reach = footprint + @max(part.bound[ia], part.bound[ib], part.bound[ic]) * animal.coat.length * 1.4;
                if (low[0] > reach or high[0] < -reach or low[1] > reach or high[1] < -reach or low[2] > reach or high[2] < -reach) continue;
            }
            part.candidates[part.candidate_count] = @intCast(tri);
            part.candidate_count += 1;
        }
    }
    try stroke.stamp_faces.sort(world.allocator, opt.radius);
    animal.maps.stroke +%= 1;
    if (animal.maps.stroke == 0) {
        @memset(animal.maps.stamp, 0);
        animal.maps.stroke = 1;
    }
    // Water and dirt press the hair down as they are laid on. Each hair is measured as it stood before the stroke, not after
    // the triangle beside it had its share.
    if (kind == .stamp) for (animal.parts) |*part| {
        if (part.coated) for (part.candidates[0..part.candidate_count]) |tri| for (part.ids(tri)) |id| {
            _ = part.hair(id, animal);
        };
    };
    for (animal.parts) |*part| {
        if (!part.coated) continue;
        switch (kind) {
            inline else => |mode| for (part.candidates[0..part.candidate_count]) |tri| {
                try stroke.raster(part, tri, mode);
            },
        }
    }
    if (stroke.result.changed > 0 and (opt.tool == .cut or opt.tool == .brush or opt.tool == .grow)) {
        animal.shape_version +%= 1;
        for (animal.parts) |*part| @memset(part.valid, false);
    } else if (stroke.result.changed > 0 and (opt.tool == .wet or opt.tool == .dirt)) {
        // Water and mud press the hair down, so the next ray meets it elsewhere.
        for (animal.parts) |*part| @memset(part.valid, false);
    }
    if (stroke.result.removed > 0) stroke.result.color = scale(stroke.result.color, 1 / stroke.result.removed);
    return stroke.result;
}
