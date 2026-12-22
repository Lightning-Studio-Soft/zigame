//! **The decals of a frame** (docs/RENDERING.md → "Decals"; methods of
//! `WorldRenderer`, which re-declares them): which ones the camera sees, in
//! which order they land, whose surfaces each lies on, and which meshes have to
//! say more of themselves than how far they are (`gpu/decal_surface.zig`).
//!
//! They are planned before the meshes are collected, because each mesh asks the
//! plan about itself (`receiverOf`, `askedByDecals`). A world without a decal in
//! view plans nothing, and its meshes are drawn as if there were none.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const texture_mod = @import("../assets/texture.zig");
const texture_need = @import("../assets/texture_need.zig");
const gpu_types = @import("gpu_types.zig");
const culling = @import("culling.zig");
const decal_cover = @import("decal_cover.zig");
const decal_pipeline = @import("decal_pipeline.zig");
const world_materials = @import("world_materials.zig");
const log = @import("../util/log.zig").scoped(.render);

const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const DecalInstance = decal_pipeline.DecalInstance;
const Mat = math.Mat;
const Vec = math.Vec;

/// Whose a surface is, for a decal that lies on its parent only. Whoever has
/// such decals has a number of its own, and what hangs under it has the same.
pub const Receiver = u10;
/// Nobody's in particular.
pub const anyone: Receiver = 0;
/// It takes no decal (`MeshRenderer.receive_decals`).
pub const refuses: Receiver = 1;
const first_owner: u32 = 2;
const last_owner: u32 = std.math.maxInt(Receiver);

/// The box every decal is, before its size and its place.
const unit = culling.Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };
/// How much of `Decal.fade_distance` the fade takes.
const fade_share = 0.2;
/// What a decal is made of when no `Material` beside it says.
const blank = gpu_types.InstanceData.Material{ .roughness = world_materials.default_roughness };

/// What the meshes of a frame ask about its decals.
pub const Plan = struct {
    /// The frame's camera, set before the frame is collected.
    view_proj: Mat = undefined,
    /// A decal is in view.
    seen: bool = false,
    /// Where in the picture one may be, and a lit one.
    any: decal_cover.Cover = .{},
    lit: decal_cover.Cover = .{},
    /// Whose each entity is, for all with decals of their own and what hangs
    /// under them.
    receivers: std.AutoHashMapUnmanaged(Entity, Receiver) = .empty,
    /// There were more owners than numbers: said once.
    warned: bool = false,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        self.receivers.deinit(allocator);
        self.* = undefined;
    }

    fn begin(self: *Plan) void {
        self.seen = false;
        self.any = .{};
        self.lit = .{};
        self.receivers.clearRetainingCapacity();
    }
};

/// The number of an owner and the last one under it.
const Range = struct { first: u32 = anyone, last: u32 = anyone };

/// One decal of the frame.
const Entry = struct {
    instance: DecalInstance,
    /// Whose surfaces alone it lies on.
    owner: ?Entity,
    order: i32,
    look: Look,
};

/// What two decals must share to be drawn by one call.
const Look = struct {
    material_bind_group: wgpu.WGPUBindGroup,
    scene_bind_group: ?wgpu.WGPUBindGroup,
    blend: decal_pipeline.Blend,
    lit: bool,
};

/// What the order goes by: `Decal.order`, the unlit ones before the lit, lit
/// ones of one look together, and then as the world has them. 12 bytes, so
/// sorting thousands moves no decal.
const Key = struct {
    order: i32,
    look: u32,
    index: u32,

    fn before(_: void, one: Key, two: Key) bool {
        if (one.order != two.order) return one.order < two.order;
        if (one.look != two.look) return one.look < two.look;
        return one.index < two.index;
    }
};

/// Every `Decal` the camera can see becomes one instance, in landing order, in
/// runs that are drawn by one call.
pub fn planDecals(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, camera_pos: Vec) !void {
    self.decal_instances.clearRetainingCapacity();
    self.decal_draws.clearRetainingCapacity();
    self.decal_plan.begin();
    const decals = world.entitiesWith(components.Decal);
    if (decals.len == 0) return;
    var entries: std.ArrayList(Entry) = .empty;
    try entries.ensureTotalCapacity(arena, decals.len);
    for (decals) |entity| {
        const decal = world.getComponent(entity, components.Decal) orelse continue;
        if (entryOf(self, world, entity, decal, camera_pos)) |entry| entries.appendAssumeCapacity(entry);
    }
    if (entries.items.len == 0) return;
    self.decal_plan.seen = true;
    try numberOwners(self, arena, world, entries.items);

    const keys = try arena.alloc(Key, entries.items.len);
    // Where each look of a lit decal was first seen, from 1 on.
    var looks: std.AutoHashMapUnmanaged(Look, u32) = .empty;
    for (entries.items, keys, 0..) |*entry, *key, index| {
        key.* = .{ .order = entry.order, .look = 0, .index = @intCast(index) };
        if (!entry.look.lit) continue;
        const slot = try looks.getOrPut(arena, entry.look);
        if (!slot.found_existing) slot.value_ptr.* = looks.count();
        key.look = slot.value_ptr.*;
    }
    std.mem.sort(Key, keys, {}, Key.before);

    try self.decal_instances.ensureTotalCapacity(self.allocator, keys.len);
    var last: ?*const Entry = null;
    for (keys) |key| {
        const entry = &entries.items[key.index];
        if (last != null and std.meta.eql(last.?.look, entry.look)) {
            self.decal_draws.items[self.decal_draws.items.len - 1].instance_count += 1;
        } else {
            try self.decal_draws.append(self.allocator, .{
                .instance_offset = @intCast(self.decal_instances.items.len),
                .instance_count = 1,
                .material_bind_group = entry.look.material_bind_group,
                .blend = entry.look.blend,
                .lit = entry.look.lit,
                .scene_bind_group = entry.look.scene_bind_group,
            });
        }
        last = entry;
        self.decal_instances.appendAssumeCapacity(entry.instance);
    }
}

/// `decal` as it is drawn, or null when nothing of it is. Its box is the
/// entity's world matrix times `Decal.size`.
fn entryOf(self: *WorldRenderer, world: *const World, entity: Entity, decal: *const components.Decal, camera_pos: Vec) ?Entry {
    const placed = self.world_matrices.worldOf(entity);
    const box = math.mul(math.scaling(decal.size[0], decal.size[1], decal.size[2]), placed);
    const shown = fadeOf(decal.fade_distance, math.length3(math.vec3(box[3][0], box[3][1], box[3][2]) - camera_pos)[0]);
    if (shown <= 0) {
        self.cull_stats.distance +|= 1;
        return null;
    }
    const in_view = inView(self, box);
    if (!in_view) self.cull_stats.decals +|= 1;

    const path = decal.getTexture();
    const texture = if (path.len > 0) self.assets.texture(path) else null;
    const filter: texture_mod.Filter = if (texture != null) self.assets.filterFor(path) else .linear;
    var entry = Entry{
        .instance = undefined,
        .owner = if (decal.only_parent) world.getParent(entity) orelse entity else null,
        .order = decal.order,
        .look = .{
            .material_bind_group = null,
            .scene_bind_group = null,
            .blend = switch (decal.blend) {
                .alpha => .alpha,
                .multiply => .multiply,
            },
            .lit = decal.lit,
        },
    };
    var maps = texture_mod.MaterialMaps{ .base_color = texture };
    var sampled = filter;
    var material = blank;
    if (decal.lit) {
        const resolved = self.resolveMaterial(blank, texture, world.getComponent(entity, components.MaterialComponent), filter);
        material = resolved.params;
        maps = .{ .base_color = resolved.maps.base_color, .metallic_roughness = resolved.maps.metallic_roughness, .normal = resolved.maps.normal, .emissive = resolved.maps.emissive, .occlusion = resolved.maps.occlusion };
        sampled = resolved.filter;
        entry.look.lit = !material.unlit;
        entry.look.scene_bind_group = self.probeGroupFor(placed);
    }
    askMaps(self, &maps, box, material.uv_scale, in_view);
    if (!in_view) return null;

    var color = decal.color * material.albedo;
    color[3] = decal.color[3] * material.alpha * shown;
    entry.instance = .init(box, zm.inverse(box), color, std.math.clamp(decal.normal_fade, 0.0, 1.0));
    if (entry.look.lit) {
        const has = DecalInstance.Has{ .roughness = maps.metallic_roughness != null, .occlusion_map = maps.separateOcclusion() };
        entry.instance.params[3] = @floatFromInt(@as(u2, @bitCast(has)));
        entry.instance.surface = .{ material.metallic, material.roughness, material.normal_scale, material.occlusion };
        entry.instance.emissive = .{ material.emissive[0], material.emissive[1], material.emissive[2], 0 };
        entry.instance.uv = .{ material.uv_scale[0], material.uv_scale[1], material.uv_offset[0], material.uv_offset[1] };
    } else {
        // An unlit picture is shown whole, whatever else it was given.
        entry.look.scene_bind_group = null;
    }
    entry.look.material_bind_group = self.assets.nearGroup(maps, sampled);
    if (decal_cover.Cells.of(unit, math.mul(box, self.decal_plan.view_proj))) |cells| {
        self.decal_plan.any.add(cells);
        if (entry.look.lit) self.decal_plan.lit.add(cells);
    }
    return entry;
}

/// How much of a decal is left at `away` metres from the camera.
fn fadeOf(distance: f32, away: f32) f32 {
    if (!(distance > 0)) return 1;
    return std.math.clamp((distance - away) / (distance * fade_share), 0, 1);
}

fn inView(self: *WorldRenderer, box: Mat) bool {
    const view = self.cull_view orelse return true;
    const reach = culling.transformBox(unit, box);
    return view.intersects(reach) and !self.occludedBox(reach);
}

/// Ask for the levels of its pictures the decal shows (docs/ASSETS.md →
/// "Streamed textures"): laid once over the box's width and height, whatever
/// surface is under it.
fn askMaps(self: *WorldRenderer, maps: *const texture_mod.MaterialMaps, box: Mat, scale: [2]f32, in_view: bool) void {
    const stream = self.assets.stream orelse return;
    if (!stream.asking) return;
    const sight = texture_need.sightOf(&self.texture_view, unit, box, in_view);
    // `sight` is for the largest side of the box, and the picture is on one.
    const flat = @sqrt(math.length3(box[0])[0] * math.length3(box[2])[0]);
    const density = if (flat > 0) @sqrt(@abs(scale[0] * scale[1])) * sight.wider / flat else 0;
    for (maps.slots()) |slot| {
        const record = (slot orelse continue).stream orelse continue;
        record.ask(sight.levelOf(density, record.size_log, self.texture_view.bias), sight.cover);
    }
}

/// Give whoever has decals of its own a number, depth first, and all that hangs
/// under it the same, down to the next one with some: then a decal is for the
/// numbers from that of whom it belongs to, to the last one under it.
fn numberOwners(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, entries: []Entry) !void {
    const plan = &self.decal_plan;
    var owners: std.AutoArrayHashMapUnmanaged(Entity, Range) = .empty;
    for (entries) |*entry| if (entry.owner) |owner| {
        const slot = try owners.getOrPut(arena, owner);
        if (!slot.found_existing) slot.value_ptr.* = .{};
    };
    if (owners.count() == 0) return;

    const Visit = struct { entity: Entity, number: u32, leaving: bool = false };
    var visits: std.ArrayList(Visit) = .empty;
    var next: u32 = first_owner;
    for (owners.keys()) |owner| {
        // One under another is met on the way down from that.
        if (hangsUnderAny(world, owner, &owners)) continue;
        try visits.append(arena, .{ .entity = owner, .number = anyone });
        while (visits.pop()) |visit| {
            var number = visit.number;
            if (owners.getPtr(visit.entity)) |range| {
                if (visit.leaving) {
                    range.last = next - 1;
                    continue;
                }
                if (next <= last_owner) {
                    number = next;
                    next += 1;
                    range.first = number;
                    try visits.append(arena, .{ .entity = visit.entity, .number = number, .leaving = true });
                } else if (!plan.warned) {
                    plan.warned = true;
                    log.warn("more than {d} entities in view have a decal with only_parent: the decals of the others lie on whatever is under them", .{last_owner - first_owner + 1});
                }
            }
            try plan.receivers.put(self.allocator, visit.entity, @intCast(number));
            for (world.getChildren(visit.entity) orelse &.{}) |child| try visits.append(arena, .{ .entity = child, .number = number });
        }
    }
    for (entries) |*entry| if (entry.owner) |owner| {
        const range = owners.get(owner).?;
        entry.instance.params[1] = @floatFromInt(range.first);
        entry.instance.params[2] = @floatFromInt(range.last);
    };
}

fn hangsUnderAny(world: *const World, entity: Entity, owners: *const std.AutoArrayHashMapUnmanaged(Entity, Range)) bool {
    var above = world.getParent(entity);
    while (above) |parent| : (above = world.getParent(parent)) if (owners.contains(parent)) return true;
    return false;
}

/// Whose the meshes of `entity` are; `takes` is false for one that is to have
/// no decal on it.
pub fn receiverOf(self: *const WorldRenderer, entity: Entity, takes: bool) Receiver {
    if (!self.decal_plan.seen) return anyone;
    if (!takes) return refuses;
    return self.decal_plan.receivers.get(entity) orelse anyone;
}

/// Whether a decal that may lie on this mesh has to know what it is: a lit one
/// does, and one that has to find out whose the mesh is or, `deep`, how far
/// under it its surface lies.
pub fn askedByDecals(self: *const WorldRenderer, receiver: Receiver, deep: bool, bounds: ?culling.Box, model: Mat) bool {
    const plan = &self.decal_plan;
    if (!plan.seen) return false;
    const cover = if (receiver != anyone or deep) &plan.any else &plan.lit;
    if (cover.empty) return false;
    const box = bounds orelse return true;
    return cover.meets(decal_cover.Cells.of(box, math.mul(model, plan.view_proj)) orelse return false);
}

/// Draw what the frame's decals have to know of the surfaces under them, if they
/// have to know anything, once the main pass has left its depth.
///
/// A reflection probe's six small pictures go without: there a decal for its
/// parent alone is not drawn.
pub fn drawDecalSurfaces(self: *WorldRenderer, width: u32, height: u32, hdr: bool) void {
    self.decal_surfaces = null;
    if (self.capturing or self.decal_draws.items.len == 0) return;
    const draws = self.draws.items[0..self.opaque_count];
    for (draws) |draw| {
        if (draw.decals) break;
    } else return;
    if (self.decal_surface == null) self.decal_surface = .init(self.device, self.queue);
    self.decal_surfaces = self.decal_surface.?.draw(&self.pipeline, draws, self.instances.items, width, height, hdr);
}

/// The frame's decals onto `target` (docs/RENDERING.md → "Decals"). No decal,
/// no pass.
pub fn drawDecals(self: *WorldRenderer, target: wgpu.WGPUTextureView, inv_view_proj: Mat, width: u32, height: u32, hdr: bool) void {
    self.decal_pipeline.render(&.{
        .scene_bind_group = self.pipeline.scene_bind_group,
        .target = target,
        .width = width,
        .height = height,
        .hdr = hdr,
        .depth = .{ .view = self.pipeline.depth_view, .generation = self.pipeline.depth_generation },
        .inv_view_proj = inv_view_proj,
        .surfaces = self.decal_surfaces,
    }, self.decal_instances.items, self.decal_draws.items);
}

test {
    _ = @import("decal_cover.zig");
    _ = @import("decal_lit_render_tests.zig");
}
