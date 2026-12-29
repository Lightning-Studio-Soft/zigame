//! File and ground placements feed the same mesh batches as MeshRenderer.
//! One lookup per model and primitive, one detail history per visible copy.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const places = @import("../assets/places.zig");
const scatter = @import("../terrain/scatter.zig");
const culling = @import("culling.zig");
const detail = @import("world_detail.zig");
const detail_choice = @import("detail_choice.zig");
const forward = @import("forward_pipeline.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const Material = @import("world_materials.zig").ResolvedMaterial;
const Mat = math.Mat;
const Vec = math.Vec;
pub const shadow_distance = 80;

pub const Source = union(enum) {
    file: *const places.Grid,
    ground: []const @import("height_scatter.zig").Shown,
};

pub const Set = struct {
    owner: Entity,
    parent: Mat,
    mesh: []const u8,
    material: []const u8 = "",
    overrides: ?*const components.MaterialComponent = null,
    rule: u32 = 0,
    reach: f32,
    casts: bool,
    receives: bool = true,
};

/// A game that only asked for primitive growth keeps its old motion vectors.
pub fn inScene(world: *const World) bool {
    if (world.entitiesWith(components.ModelScatter).len != 0) return true;
    if (!world.rules_grow_models) return false;
    for (world.entitiesWith(components.TerrainScatter)) |entity| {
        for (world.getComponent(entity, components.TerrainScatter).?.used()) |*rule| {
            if (asset_path.isAssetRef(rule.getMesh())) return true;
        }
    }
    return false;
}

/// Resolve both requests together, even on the first frame of a background load.
pub fn collect(renderer: *WorldRenderer, world: *const World, camera: Vec) !void {
    for (world.entitiesWith(components.ModelScatter)) |entity| {
        const set = world.getComponent(entity, components.ModelScatter).?;
        if (!(set.draw_distance > 0) or set.mesh_len == 0 or set.places_len == 0) continue;
        const parent = renderer.world_matrices.worldOf(entity);
        const grid = renderer.assets.places(set.getPlaces());
        if (grid == null) {
            _ = renderer.assets.mesh(asset_path.parseRef(set.getMesh()).path);
            continue;
        }
        renderer.draw_scene_group = renderer.probeGroupFor(parent);
        try draw(renderer, .{
            .owner = entity,
            .parent = parent,
            .mesh = set.getMesh(),
            .overrides = world.getComponent(entity, components.MaterialComponent),
            .reach = set.draw_distance,
            .casts = set.cast_shadows,
        }, .{ .file = grid.? }, camera);
    }
    try renderer.height_scatter.models.flush(renderer);
}

pub fn draw(renderer: *WorldRenderer, set: Set, source: Source, camera: Vec) !void {
    const ref = asset_path.parseRef(set.mesh);
    const asset = renderer.assets.mesh(ref.path) orelse return;
    const choice = renderer.materialChoice(set.material);
    const overrides = set.overrides orelse renderer.materialFileFor(set.material);
    const inverse = zm.inverse(set.parent);
    const eye = zm.mul(math.vec4(camera[0], camera[1], camera[2], 1), inverse);
    const local_reach = set.reach * @max(columnLength(inverse, 0), columnLength(inverse, 2));
    if (!std.math.isFinite(local_reach)) return;
    for (asset.model.primitives, asset.buffers, 0..) |*primitive, *mesh, index| {
        if (ref.fragment) |name| if (!std.mem.eql(u8, name, primitive.name)) continue;
        const box = try renderer.primitiveBounds(primitive) orelse continue;
        var material = renderer.modelMaterial(asset, primitive.wear(null), choice, overrides);
        renderer.stylizeMaterial(&material, overrides, null, set.parent, null, false);
        if (material.custom != null) material.params.style = if (mesh.color_buffer != null) 1 else 0;
        var part = Part{
            .version = asset.version,
            .set = set,
            .camera = camera,
            .mesh = mesh,
            .material = material,
            .node = primitive.transform,
            .box = box,
            .index = @intCast(index),
            .previous = renderer.previousWorld(set.owner, set.parent),
        };
        for (mesh.allLevels(), 0..) |level, which| part.errors[which] = level.err;
        part.shadow = shadowLevel(part.errors[0..mesh.level_count], box);
        switch (source) {
            .file => |grid| {
                if (try renderer.height_scatter.models.draw(renderer, &part, grid)) continue;
                const extent = reachOf(culling.transformBox(box, primitive.transform));
                const radius = local_reach + extent * grid.max_scale;
                for (grid.columns(eye[0] - radius, eye[0] + radius)) |cell| {
                    const x = @as(f32, @floatFromInt(cell.x)) * places.side;
                    const z = @as(f32, @floatFromInt(cell.z)) * places.side;
                    if (z > eye[2] + radius or z + places.side < eye[2] - radius) continue;
                    const pad = extent * cell.scale;
                    const bounds = culling.Box{
                        .min = .{ x - pad, cell.low - pad, z - pad },
                        .max = .{ x + places.side + pad, cell.high + pad, z + places.side + pad },
                    };
                    if (renderer.visibilityOf(bounds, set.parent, set.casts) == .culled) continue;
                    for (grid.inCell(cell), 0..) |*place, offset| try part.one(renderer, place, cell.first + @as(u32, @intCast(offset)));
                }
            },
            .ground => |shown| {
                var grown: usize = 0;
                for (shown) |patch| {
                    grown += patch.count;
                    for (patch.cell.placed[0..patch.count]) |*place| {
                        const id = std.hash.Wyhash.hash(set.rule, std.mem.asBytes(&place.position));
                        try part.one(renderer, place, @truncate(id));
                    }
                }
                try renderer.height_scatter.models.apart.note(renderer.allocator, &set, grown, if (renderer.detail.view == null or renderer.capturing) .aside else .grown);
            },
        }
    }
}

fn columnLength(matrix: Mat, comptime index: usize) f32 {
    return math.length3(math.vec3(matrix[0][index], matrix[1][index], matrix[2][index]))[0];
}

fn reachOf(box: culling.Box) f32 {
    var squared: f32 = 0;
    for (box.min, box.max) |low, high| squared += @max(low * low, high * high);
    return @sqrt(squared);
}

/// A stable rank gives each copy its own end distance and subpixel threshold.
pub fn reachFraction(rank: f32) f32 {
    return 1 - 0.18 * rank;
}

fn kept(rank: f32, distance: f32, reach: f32, radius: f32, pixel: f32) bool {
    return distance < reach * reachFraction(rank) and radius * 2 >= pixel * (0.5 + 1.5 * rank);
}

/// Retain the ordinary one-pixel tolerance on a large silhouette. On a
/// small one the final edges are expensive slivers. Grow the allowance
/// smoothly to three pixels, using the same model levels and fade as usual.
pub fn detailAllowance(pixel: f32, diameter: f32) f32 {
    if (pixel <= 0) return 0;
    const small = std.math.clamp((320 - diameter / pixel) / 256, 0, 1);
    return pixel * (detail.pixels + 2 * small);
}

/// A shadow may lose small twigs. Use only the ordinary, shape-preserving
/// levels for this extra reduction. Keeping the tolerance in model units
/// avoids another transition as the camera approaches the caster.
fn shadowLevel(errors: []const f32, box: culling.Box) u8 {
    var longest: f32 = 0;
    for (box.min, box.max) |low, high| longest = @max(longest, high - low);
    var level: u8 = 0;
    for (errors) |err| {
        if (err > longest * 0.04) break;
        level += 1;
    }
    return level;
}

pub const Part = struct {
    version: u64,
    set: Set,
    camera: Vec,
    previous: Mat,
    mesh: *const forward.MeshBuffer,
    material: Material,
    node: Mat,
    box: culling.Box,
    index: u32,
    errors: [forward.most_scatter_levels]f32 = undefined,
    shadow: u8 = 0,

    fn one(self: *const Part, renderer: *WorldRenderer, place: *const scatter.Placed, id: u32) !void {
        const local = math.mul(self.node, scatter.matrixOf(place, 0));
        const model = math.mul(local, self.set.parent);
        const bounds = culling.transformBox(self.box, model);
        const middle = bounds.center();
        var squared: f32 = 0;
        for (bounds.min, bounds.max) |low, high| squared += (high - low) * (high - low);
        const radius = @sqrt(squared) * 0.5;
        const distance = @max(0, math.length3(math.vec3(middle[0], middle[1], middle[2]) - self.camera)[0] - radius);
        const view = renderer.detail.view orelse renderer.fur_view;
        const pixel = view.pixel * (if (view.flat) 1 else distance);
        if (!kept(place.rank, distance, self.set.reach, radius, pixel)) return;
        const casts = self.set.casts and distance < shadow_distance and !self.material.isTranslucent() and !self.material.params.unlit;
        const visible = @import("world_visibility.zig").worldVisibility(renderer, bounds, casts);
        if (visible == .culled) return;
        var shown = detail_choice.Shown{ .level = 0 };
        if (self.mesh.allLevels().len > 0 and renderer.detail.view != null and !self.material.isTranslucent()) {
            const scale = @max(math.length3(model[0])[0], math.length3(model[1])[0], math.length3(model[2])[0]);
            if (!(scale > 0)) return;
            const key = detail_choice.Key{
                .entity = (@as(u64, self.set.owner) << 32) | 0x80000000 | (self.set.rule << 24) | self.index,
                .primitive = id,
            };
            shown = try renderer.detail.choices.show(renderer.allocator, key, self.errors[0..self.mesh.allLevels().len], detailAllowance(pixel, 2 * radius) / scale);
        }
        const previous = math.mul(local, self.previous);
        try self.submit(renderer, model, previous, shown, casts, visible);
    }

    /// Ordinary submission also handles a kept row while it changes levels.
    pub fn submit(self: *const Part, renderer: *WorldRenderer, model: Mat, previous: Mat, shown: detail_choice.Shown, casts: bool, visible: culling.Visibility) !void {
        const separate = casts and renderer.detail.view != null and self.shadow > shown.level;
        if (separate) {
            const caster = detail.atLevel(self.mesh, self.shadow);
            _ = try @import("world_instances.zig").pushWithVisibility(renderer, &caster, model, previous, self.material, .{}, true, self.camera, null, 0, self.box, self.box, .shadow_only);
            if (visible == .shadow_only) return;
        }
        const parts = detail.partsFor(self.mesh, shown, 0);
        for (parts.meshes[0..parts.len], parts.fades[0..parts.len], 0..) |*mesh, fade, part| {
            if (visible == .shadow_only and !parts.casts(part)) continue;
            const visibility = try @import("world_instances.zig").pushWithVisibility(renderer, mesh, model, previous, self.material, .{ .receive_shadows = self.set.receives, .fade = fade }, casts and !separate and parts.casts(part), self.camera, null, 0, self.box, self.box, visible);
            if (renderer.kept.ready and visibility == .drawn and !self.material.isTranslucent()) renderer.kept.in_picture += @import("world_instances.zig").meshTriangles(mesh.*);
        }
    }
};

test "ModelScatter shadows keep the coarse silhouette independently of the camera" {
    const box = culling.Box{ .min = .{ -5, -1, -1 }, .max = .{ 5, 1, 1 } };
    try std.testing.expectEqual(2, shadowLevel(&.{ 0.05, 0.3, 0.42, 1.2 }, box));
    try std.testing.expectEqual(0, shadowLevel(&.{0.9}, box));
    try std.testing.expectEqual(0, shadowLevel(&.{}, box));
}

test "ModelScatter keeps full tolerance up close and spends less on small silhouettes" {
    try std.testing.expectEqual(0, detailAllowance(0, 1));
    try std.testing.expectEqual(1, detailAllowance(1, 320));
    try std.testing.expectEqual(2, detailAllowance(1, 192));
    try std.testing.expectEqual(3, detailAllowance(1, 64));
    try std.testing.expectEqual(6, detailAllowance(2, 1));
}

test "ModelScatter detail histories of two copies do not cross during a fade" {
    var choices = detail_choice.Choices{};
    defer choices.deinit(std.testing.allocator);
    const left = detail_choice.Key{ .entity = 0x180000000, .primitive = 1 };
    const right = detail_choice.Key{ .entity = left.entity, .primitive = 2 };
    const errors = [_]f32{ 0.02, 0.04 };
    choices.begin();
    try std.testing.expectEqual(0, (try choices.show(std.testing.allocator, left, &errors, 0.019)).level);
    try std.testing.expectEqual(2, (try choices.show(std.testing.allocator, right, &errors, 0.06)).level);
    choices.begin();
    const fade = try choices.show(std.testing.allocator, left, &errors, 0.025);
    try std.testing.expectEqual(1, fade.level);
    try std.testing.expectEqual(0, fade.leaving.?);
    try std.testing.expect(fade.gone > 0 and fade.gone < 1);
    try std.testing.expect((try choices.show(std.testing.allocator, right, &errors, 0.06)).leaving == null);
}

test "ModelScatter thins between ranks by size and distance without cutting a row" {
    try std.testing.expect(kept(0.999, 82, 100, 1, 1));
    try std.testing.expect(!kept(0.999, 83, 100, 1, 1));
    try std.testing.expect(kept(0.1, 90, 100, 1, 1));
    try std.testing.expect(!kept(0.9, 90, 100, 1, 1));
    try std.testing.expect(kept(0.1, 10, 100, 0.5, 1));
    try std.testing.expect(!kept(0.9, 10, 100, 0.5, 1));
    try std.testing.expect(!kept(0, 10, 100, 0.1, 1));
}
