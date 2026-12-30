//! Query the moving shell in the simulation. No readback, presentation
//! interpolation, random dither or dependence on the graphics backend.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const gltf = @import("../assets/gltf.zig");
const animation = @import("../animation/animation.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const world_matrices = @import("../scene/world_matrices.zig");
const Primitive = @import("../scene/mesh/primitive.zig").Primitive;
const mesh_mod = @import("../scene/mesh/mesh.zig");
const edits = @import("edits.zig");
const maps_mod = @import("maps.zig");
const Maps = maps_mod.Maps;
const Fur = components.Fur;
const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const vec3 = math.vec3;
const cross = math.cross3;
const float = maps_mod.float;
const zero = math.vec3_zero;

pub inline fn dot(left: Vec, right: Vec) f32 {
    return math.dot3(left, right)[0];
}
pub inline fn scale(value: Vec, factor: f32) Vec {
    return value * @as(Vec, @splat(factor));
}
pub inline fn norm(value: Vec) f32 {
    return @sqrt(dot(value, value));
}
pub inline fn unit(value: Vec) Vec {
    return scale(value, 1 / @sqrt(@max(1e-12, dot(value, value))));
}
pub inline fn tangent(value: Vec, normal: Vec) Vec {
    return value - scale(normal, dot(value, normal));
}
pub inline fn mix(first: Vec, second: Vec, factor: f32) Vec {
    return first + scale(second - first, factor);
}
pub inline fn blend(first: Vec, second: Vec, third: Vec, weights: Vec) Vec {
    return scale(first, weights[0]) + scale(second, weights[1]) + scale(third, weights[2]);
}
fn basis(matrix: Mat, value: Vec) Vec {
    return blend(matrix[0], matrix[1], matrix[2], value);
}
fn xyz(value: Vec) Vec {
    return vec3(value[0], value[1], value[2]);
}
pub fn perpendicular(direction: Vec) Vec {
    return unit(cross(direction, if (@abs(direction[1]) < 0.95) math.vec3_up else math.vec3_back));
}

pub const Ray = struct {
    origin: Vec,
    direction: Vec,
    right: Vec,
    up: Vec,
    pub fn init(origin: Vec, direction: Vec) Ray {
        const axis = unit(direction);
        const right = perpendicular(axis);
        return .{ .origin = origin, .direction = axis, .right = right, .up = cross(right, axis) };
    }
    pub inline fn project(self: Ray, point: Vec) Vec {
        const offset = point - self.origin;
        return vec3(dot(self.right, offset), dot(self.up, offset), dot(self.direction, offset));
    }
};
pub const Hit = struct { point: Vec, root: Vec, normal: Vec, uv: Vec, distance: f32, ray: Ray, region: u8 = 0 };

/// A quadratic between the skin and the tip, with the curl sampled at
/// mid-length as well. Coordinates are in metres regardless of entity scale.
pub const Curve = struct {
    normal: Vec,
    half: Vec,
    tip: Vec,
    rest: Vec,
    inverse: [3]Vec,
    reach: f32,
    pub fn at(self: *const Curve, level: f32) Vec {
        return scale(self.tip, level) + scale(self.half - scale(self.tip, 0.5), 4 * level * (1 - level));
    }
    pub fn comb(self: *const Curve, stroke: Vec) Vec {
        const flat = tangent(stroke, self.normal);
        const rest = vec3(dot(flat, self.inverse[0]), dot(flat, self.inverse[1]), dot(flat, self.inverse[2]));
        return unit(tangent(rest, self.rest));
    }
};

/// Same lean encoding, cofactor normal, gravity, wind and strand_wave as
/// shell_vertex. Keep the two evaluations together when changing the shader.
/// zmath's sines round alike on every machine, a C library's do not, and a
/// stroke is part of what machines in a match share.
pub fn curve(coat: *const Fur, matrix: Mat, pos: Vec, rest: Vec, shape: Vec, heavy: f32, seconds: f32) Curve {
    const cofactor = [3]Vec{ cross(matrix[1], matrix[2]), cross(matrix[2], matrix[0]), cross(matrix[0], matrix[1]) };
    const parity: f32 = if (dot(matrix[0], cofactor[0]) < 0) -1 else 1;
    const normal = scale(unit(blend(cofactor[0], cofactor[1], cofactor[2], rest)), parity);
    const rgb = scale(xyz(shape), 2) - math.vec3_one;
    const lean = @select(f32, @abs(rgb) < @as(Vec, @splat(0.004)), zero, rgb);
    const angle = @min(norm(lean), 1) * 1.5707963;
    const target = scale(rest, zm.cos(angle)) + scale(unit(tangent(lean, rest)), zm.sin(angle));
    const wind = xyz(coat.wind);
    const breeze = if (dot(wind, wind) == 0) zero else scale(wind, 0.78 + 0.22 * zm.sin(2.7 * seconds + dot(pos, vec3(4, 2, 3))));
    const force = scale(breeze, 1 - 0.8 * heavy) - vec3(0, coat.gravity + 2.2 * heavy, 0);
    const bend = scale(vec3(dot(cofactor[0], force), dot(cofactor[1], force), dot(cofactor[2], force)), parity);
    const pull = scale(unit(tangent(bend, rest)), norm(tangent(force, normal)));
    const phase = scale(vec3(pos[1], pos[2], pos[0]), 34) + scale(vec3(pos[2], pos[0], pos[1]), 13);
    var result = Curve{ .normal = normal, .rest = rest, .inverse = .{ scale(cofactor[0], parity), scale(cofactor[1], parity), scale(cofactor[2], parity) }, .reach = shape[3] * coat.length, .half = undefined, .tip = undefined };
    const longer = std.math.clamp((result.reach - 0.010) / 0.030, 0, 1);
    const flat = math.lerpf(0.55, 0.76, longer * longer * (3 - 2 * longer));
    inline for (.{ 0.5, 1.0 }) |level| {
        const lock = zm.sin(phase + @as(Vec, @splat(coat.curl * level * 5)));
        const wave = scale(tangent(lock, rest), 0.1 * (coat.clump + coat.curl));
        const turn = target - rest + pull + wave;
        const along = scale(unit(basis(matrix, turn)), @min(norm(turn), math.lerpf(8, 1.3, heavy)));
        const offset = scale(scale(normal, 1 - flat * heavy) + scale(along, 0.72 * level), level);
        if (level == 1) result.tip = offset else result.half = offset;
    }
    return result;
}

/// Half-open span of texel centres inside a padded UV triangle on one row.
pub const Span = struct { left: u16, right: u16 };

pub const Part = struct {
    mesh: mesh_mod.Mesh,
    local: Mat,
    skin: ?u32,
    influences: ?[]const gltf.SkinVertex,
    taps: []const [4]u32,
    roots: []Vec,
    projected: []Vec,
    curves: []Curve,
    valid: []bool,
    world_min: Vec = undefined,
    world_max: Vec = undefined,
    min: Vec = undefined,
    max: Vec = undefined,
    bound: []f32,
    candidates: []u32,
    spans: []?[]const Span,
    candidate_count: usize = 0,
    sampled: []Vec,
    sampled_at: []u32,
    placement: Mat = undefined,
    joints: []const Mat = &.{},
    coated: bool,

    fn init(alloc: Allocator, prim: *const gltf.Primitive, coated: bool) !Part {
        const mesh = prim.mesh;
        const count = mesh.vertices.len;
        if (count > 2000000) return error.MeshTooLarge;
        if (coated) for (mesh.vertices) |vert| {
            if (!(vert.u >= 0 and vert.u <= 1 and vert.v >= 0 and vert.v <= 1)) return error.NeedsUniqueUVs;
        };
        const lanes = if (coated) count else 0;
        const sampled_at = try alloc.alloc(u32, lanes);
        @memset(sampled_at, 0);
        const triangles = if (mesh.indices.len > 0) mesh.indices.len / 3 else count / 3;
        const spans = try alloc.alloc(?[]const Span, if (coated) triangles else 0);
        @memset(spans, null);
        return .{ .candidates = try alloc.alloc(u32, triangles), .spans = spans, .bound = try alloc.alloc(f32, lanes), .sampled = try alloc.alloc(Vec, lanes), .sampled_at = sampled_at, .mesh = mesh, .local = prim.transform, .skin = prim.skin, .influences = prim.skin_vertices, .coated = coated, .taps = if (coated) try @import("neighbours.zig").build(alloc, mesh) else &.{}, .roots = try alloc.alloc(Vec, count), .projected = try alloc.alloc(Vec, count), .curves = try alloc.alloc(Curve, if (coated) count else 0), .valid = try alloc.alloc(bool, if (coated) count else 0) };
    }
    fn matrix(self: *const Part, idx: usize) Mat {
        if (self.joints.len == 0 or self.influences == null) return self.placement;
        const skin = self.influences.?[idx];
        var out: Mat = undefined;
        for (skin.joints, skin.weights, 0..) |joint, weight, lane| {
            if (lane != 0 and weight == 0) continue;
            const transform = self.joints[joint];
            inline for (0..4) |row| {
                const weighted = scale(transform[row], weight);
                out[row] = if (lane == 0) weighted else out[row] + weighted;
            }
        }
        return out;
    }
    pub fn pose(self: *Part, world: Mat, joints: []const Mat, scratch: Allocator) !void {
        self.placement = math.mul(self.local, world);
        const placed = try scratch.alloc(Mat, joints.len);
        for (placed, joints) |*dst, src| dst.* = math.mul(src, self.placement);
        self.joints = placed;
        @memset(self.valid, false);
        self.world_min = @splat(std.math.inf(f32));
        self.world_max = @splat(-std.math.inf(f32));
        for (self.mesh.vertices, self.roots, 0..) |vertex, *root, idx| {
            const mat = self.matrix(idx);
            root.* = xyz(basis(mat, vec3(vertex.px, vertex.py, vertex.pz)) + mat[3]);
            self.world_min = @min(self.world_min, root.*);
            self.world_max = @max(self.world_max, root.*);
        }
    }

    /// Discard an entire part before projecting its vertices. For each
    /// axis the two extreme box corners bound all projected roots.
    pub fn inView(self: *const Part, ray: Ray, margin: f32) bool {
        const low = self.world_min - ray.origin;
        const high = self.world_max - ray.origin;
        inline for (.{ ray.right, ray.up }) |axis| {
            const positive = axis >= zero;
            if (dot(@select(f32, positive, low, high), axis) > margin or dot(@select(f32, positive, high, low), axis) < -margin) return false;
        }
        return true;
    }

    pub fn project(self: *Part, ray: Ray) void {
        self.min = @splat(std.math.inf(f32));
        self.max = @splat(-std.math.inf(f32));
        for (self.roots, self.projected) |point, *dest| {
            const pos = ray.project(point);
            self.min = @min(self.min, pos);
            self.max = @max(self.max, pos);
            dest.* = pos;
        }
    }
    pub fn triangleCount(self: *const Part) usize {
        return if (self.mesh.indices.len > 0) self.mesh.indices.len / 3 else self.mesh.vertices.len / 3;
    }
    pub inline fn ids(self: *const Part, tri: usize) [3]u32 {
        const base: u32 = @intCast(tri * 3);
        return if (self.mesh.indices.len > 0) self.mesh.indices[base..][0..3].* else .{ base, base + 1, base + 2 };
    }
    pub inline fn uv(self: *const Part, idx: usize) Vec {
        const vertex = self.mesh.vertices[idx];
        return math.vec2(vertex.u, vertex.v);
    }
    pub fn hair(self: *Part, idx: usize, animal: *const Animal) *const Curve {
        if (!self.valid[idx]) {
            const vertex = self.mesh.vertices[idx];
            if (self.sampled_at[idx] != animal.shape_version) {
                var shape = animal.maps.sample(self.uv(idx));
                for (self.taps[idx]) |packed_uv| {
                    const coord = scale(math.vec2(float(packed_uv & 65535), float(packed_uv >> 16)), 1.0 / 65535.0);
                    shape[3] = @max(shape[3], animal.maps.sample(coord)[3]);
                }
                self.sampled[idx] = shape;
                self.sampled_at[idx] = animal.shape_version;
            }
            self.curves[idx] = curve(&animal.coat, self.matrix(idx), vec3(vertex.px, vertex.py, vertex.pz), vec3(vertex.nx, vertex.ny, vertex.nz), self.sampled[idx], animal.maps.heavy(self.uv(idx)), animal.seconds);
            self.valid[idx] = true;
        }
        return &self.curves[idx];
    }

    /// The same hair as it stands with only this much of its wetness and its dirt: `kept` is a share of each. `hair` was
    /// asked for it before.
    pub fn keeping(self: *const Part, idx: usize, animal: *const Animal, kept: Vec) Curve {
        const vertex = self.mesh.vertices[idx];
        const state = animal.maps.state(self.uv(idx)) * kept;
        return curve(&animal.coat, self.matrix(idx), vec3(vertex.px, vertex.py, vertex.pz), vec3(vertex.nx, vertex.ny, vertex.nz), self.sampled[idx], Maps.weight(state), animal.seconds);
    }
};

/// One animal's prepared surface. All geometry references are from the
/// animation library, validated again before use across a hot reload.
pub const Animal = struct {
    arena: std.heap.ArenaAllocator,
    frame: std.heap.ArenaAllocator,
    parts: []Part,
    model: ?*const gltf.Model,
    maps: Maps,
    coat: Fur,
    key: u64,
    seconds: f32 = 0,
    shape_version: u32 = 1,
    // Bound the lazy UV cache even on overlapping or very thin triangles.
    remaining_rows: usize = 256 * 1024,
    generation: u64,
    revision: u64,
    last_tick: ?u32 = null,
    last_world: Mat = undefined,
    last_pose: u64 = 0,

    fn init(alloc: Allocator, library: *animation.Library, mesh: []const u8, coat: *const Fur, model: ?*const gltf.Model, key: u64, patch: ?*const edits.Patch) !Animal {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const mem = arena.allocator();
        const node = @import("../assets/asset_path.zig").parseRef(mesh).fragment;
        var parts: std.ArrayList(Part) = .empty;
        var any = false;
        if (model) |loaded| {
            for (loaded.primitives) |*prim| {
                if (node) |name| if (!std.mem.eql(u8, name, prim.name)) continue;
                const coated = coat.part_len == 0 or std.mem.eql(u8, prim.name, coat.partName());
                any = any or coated;
                try parts.append(mem, try Part.init(mem, prim, coated));
            }
        } else if (Primitive.fromName(mesh)) |kind| {
            const prim = gltf.Primitive{ .mesh = try kind.build(mem), .name = mesh, .material = null, .transform = math.identity() };
            any = coat.part_len == 0;
            try parts.append(mem, try Part.init(mem, &prim, true));
        }
        if (!any) return error.NoCoatedMesh;
        const maps = try Maps.init(mem, library.root, coat, patch);
        for (parts.items) |*part| if (part.coated) {
            for (part.bound, part.taps, 0..) |*bound, taps, idx| {
                var shape = maps.sample(part.uv(idx));
                var reach = shape[3];
                for (taps) |packed_uv| {
                    const coord = scale(math.vec2(float(packed_uv & 65535), float(packed_uv >> 16)), 1.0 / 65535.0);
                    reach = @max(reach, maps.sample(coord)[3]);
                }
                bound.* = reach;
                shape[3] = reach;
                part.sampled[idx] = shape;
                if (patch == null) part.sampled_at[idx] = 1;
            }
        };
        if (patch) |saved| saved.apply(maps.pixels);
        return .{ .arena = arena, .frame = std.heap.ArenaAllocator.init(alloc), .model = model, .parts = parts.items, .maps = maps, .key = key, .coat = coat.*, .generation = if (patch) |saved| saved.generation else 0, .revision = if (patch) |saved| saved.revision else 0 };
    }
    pub fn deinit(self: *Animal) void {
        self.arena.deinit();
        self.frame.deinit();
    }
    pub fn pose(self: *Animal, world: *const World, entity: u32, library: *animation.Library, seconds: f32, coat: *const Fur) !void {
        const placement = world_matrices.worldOf(world, entity);
        if (self.last_tick == library.ticks and self.last_pose == world.write_revision and std.meta.eql(self.last_world, placement) and self.seconds == seconds) return;
        _ = self.frame.reset(.retain_capacity);
        const mem = self.frame.allocator();
        const plan = if (self.model) |model| animation.layers.planOf(mem, world, entity, model) else null;
        const ik = world.getComponent(entity, animation.foot_ik.Targets);
        var skins: std.AutoHashMapUnmanaged(u32, []const Mat) = .empty;
        for (self.parts) |*part| {
            var joints: []const Mat = &.{};
            if (plan) |*motion| if (part.skin) |skin| {
                const entry = try skins.getOrPut(mem, skin);
                if (!entry.found_existing) entry.value_ptr.* = try animation.motion.evaluateSkinLayered(mem, self.model.?, motion, &self.model.?.skins[skin], if (ik != null and ik.?.any() and ik.?.weight > 0) ik else null);
                joints = entry.value_ptr.*;
            };
            try part.pose(placement, joints, mem);
        }
        self.last_world = placement;
        self.last_tick = library.ticks;
        self.last_pose = world.write_revision;
        self.seconds = seconds;
        self.coat = coat.*;
    }

    pub fn raycast(self: *Animal, ray: Ray, limit: f32) ?Hit {
        var closest = limit;
        var result: ?Hit = null;
        // Project once. Broad phase rejects triangles beyond the maximum
        // bend before sampling even one texel. Uncoated parts block the ray.
        for (self.parts) |*part| {
            const margin = if (part.coated) self.coat.length * (1.2 + 0.72 * (self.coat.gravity + norm(self.coat.wind))) else 0;
            if (!part.inView(ray, margin)) continue;
            part.project(ray);
            if (part.min[0] > margin or part.max[0] < -margin or part.min[1] > margin or part.max[1] < -margin or part.min[2] > closest + margin) continue;
            for (0..part.triangleCount()) |tri| {
                const ia, const ib, const ic = part.ids(tri);
                const first = part.projected[ia];
                const second = part.projected[ib];
                const third = part.projected[ic];
                const low = @min(first, second, third);
                const high = @max(first, second, third);
                if (low[0] > margin or high[0] < -margin or low[1] > margin or high[1] < -margin or low[2] > closest + margin or high[2] < -margin) continue;
                if (intersection(first, second, third)) |weights| {
                    const distance = blend(first, second, third, weights)[2];
                    if (distance >= 0 and distance < closest) {
                        closest = distance;
                        result = null;
                        if (part.coated) {
                            const point = ray.origin + scale(ray.direction, distance);
                            result = .{ .ray = ray, .point = point, .root = point, .normal = unit(blend(part.hair(ia, self).normal, part.hair(ib, self).normal, part.hair(ic, self).normal, weights)), .uv = blend(part.uv(ia), part.uv(ib), part.uv(ic), weights), .distance = distance };
                        }
                    }
                }
                if (!part.coated) continue;
                if ((second[0] - first[0]) * (third[1] - first[1]) < (third[0] - first[0]) * (second[1] - first[1])) continue;
                const reach_limit = margin * @max(part.bound[ia], part.bound[ib], part.bound[ic]);
                if (low[0] > reach_limit or high[0] < -reach_limit or low[1] > reach_limit or high[1] < -reach_limit or low[2] > closest + reach_limit) continue;
                const ca = part.hair(ia, self);
                const cb = part.hair(ib, self);
                const cc = part.hair(ic, self);
                const reach = vec3(ca.reach, cb.reach, cc.reach);
                const max_len = @max(ca.reach, cb.reach, cc.reach);
                if (max_len < 0.0006 or low[2] > closest + max_len * 1.5) continue;
                const reach_xy = max_len * 1.5;
                if (low[0] > reach_xy or high[0] < -reach_xy or low[1] > reach_xy or high[1] < -reach_xy) continue;
                const pa = part.roots[ia];
                const pb = part.roots[ib];
                const pc = part.roots[ic];
                const stop_a = ray.project(pa + scale(ca.tip, ca.reach));
                const stop_b = ray.project(pb + scale(cb.tip, cb.reach));
                const stop_c = ray.project(pc + scale(cc.tip, cc.reach));
                const mid_a = ray.project(pa + scale(ca.half, ca.reach));
                const mid_b = ray.project(pb + scale(cb.half, cb.reach));
                const mid_c = ray.project(pc + scale(cc.half, cc.reach));
                const control_a = scale(mid_a, 2) - scale(first + stop_a, 0.5);
                const control_b = scale(mid_b, 2) - scale(second + stop_b, 0.5);
                const control_c = scale(mid_c, 2) - scale(third + stop_c, 0.5);
                const start = @min(low, stop_a, stop_b, stop_c, control_a, control_b, control_c);
                const end = @max(high, stop_a, stop_b, stop_c, control_a, control_b, control_c);
                if (start[0] > 0 or end[0] < 0 or start[1] > 0 or end[1] < 0 or start[2] >= closest) continue;
                var level: f32 = 1;
                while (level > 0) : (level -= 0.125) {
                    const va = ray.project(pa + scale(ca.at(level), ca.reach));
                    const vb = ray.project(pb + scale(cb.at(level), cb.reach));
                    const vc = ray.project(pc + scale(cc.at(level), cc.reach));
                    if (@min(va[2], vb[2], vc[2]) >= closest) continue;
                    const weights = intersection(va, vb, vc) orelse continue;
                    const distance = blend(va, vb, vc, weights)[2];
                    if (!(distance >= 0 and distance < closest)) continue;
                    const uv = blend(part.uv(ia), part.uv(ib), part.uv(ic), weights);
                    const length = self.maps.sample(uv)[3] * self.coat.length;
                    if (length < 0.0006 or dot(reach, weights) * level > length + 0.00025) continue;
                    const normal = unit(blend(ca.normal, cb.normal, cc.normal, weights));
                    if (dot(normal, ray.direction) > 0.05) continue;
                    closest = distance;
                    result = .{ .point = ray.origin + scale(ray.direction, distance), .root = blend(pa, pb, pc, weights), .uv = uv, .normal = normal, .distance = distance, .ray = ray };
                }
            }
        }
        if (result) |*hit| hit.region = self.maps.region(hit.uv);
        return result;
    }
};

pub inline fn intersection(first: Vec, second: Vec, third: Vec) ?Vec {
    const one = second[0] * third[1] - third[0] * second[1];
    const two = third[0] * first[1] - first[0] * third[1];
    const three = first[0] * second[1] - second[0] * first[1];
    if (@min(one, two, three) < 0 and @max(one, two, three) > 0) return null;
    const area = one + two + three;
    if (!std.math.isFinite(area) or @abs(area) < 1e-14) return null;
    return scale(vec3(one, two, three), 1 / area);
}

pub const Cache = struct {
    asset_revision: u64 = 0,
    animals: std.AutoHashMapUnmanaged(u32, Animal) = .empty,
    stencils: maps_mod.Stencils = .{},
    pub fn deinit(self: *Cache, alloc: Allocator) void {
        var it = self.animals.valueIterator();
        while (it.next()) |animal| animal.deinit();
        self.animals.deinit(alloc);
        self.stencils.deinit(alloc);
        self.* = .{};
    }
    pub fn get(self: *Cache, alloc: Allocator, world: *World, library: *animation.Library, entity: u32, seconds: f32) !*Animal {
        if (library.asset_revision != self.asset_revision) {
            self.deinit(alloc);
            self.asset_revision = library.asset_revision;
        }
        const coat = world.getComponent(entity, Fur) orelse return error.NoFur;
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse return error.NoMesh;
        if (!renderer.visible or !coat.active()) return error.NoFur;
        const mesh = renderer.getMesh();
        const model = if (Primitive.fromName(mesh) != null) null else if (library.get(mesh)) |entry| &entry.model else return error.NoMesh;
        const key = edits.source(mesh, coat);
        const patch = world.fur_edits.get(entity, key);
        if (self.animals.getPtr(entity)) |animal| {
            if (animal.key == key and animal.model == model and std.mem.eql(u8, animal.coat.regionMap(), coat.regionMap()) and animal.generation == (if (patch) |saved| saved.generation else 0) and animal.revision == (if (patch) |saved| saved.revision else 0)) {
                try animal.pose(world, entity, library, seconds, coat);
                return animal;
            }
            animal.deinit();
            _ = self.animals.remove(entity);
        }
        var fresh = try Animal.init(alloc, library, mesh, coat, model, key, patch);
        errdefer fresh.deinit();
        try fresh.pose(world, entity, library, seconds, coat);
        try self.animals.put(alloc, entity, fresh);
        return self.animals.getPtr(entity).?;
    }
};
