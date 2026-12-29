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
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const components = @import("../components/mod.zig");
const decal_owner = @import("../scene/decal_owner.zig");
const texture_mod = @import("../assets/texture.zig");
const texture_need = @import("../assets/texture_need.zig");
const gpu_types = @import("gpu_types.zig");
const culling = @import("culling.zig");
const decal_cover = @import("decal_cover.zig");
const decal_pipeline = @import("decal_pipeline.zig");
const world_lighting = @import("world_lighting.zig");
const world_materials = @import("world_materials.zig");
const kept_draws = @import("kept_draws.zig");
const log = @import("../util/log.zig").scoped(.render);

const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const DecalInstance = decal_pipeline.DecalInstance;
const DrawCommand = @import("forward_pipeline.zig").DrawCommand;
const InstanceData = gpu_types.InstanceData;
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

    /// Where in the picture a decal may have to know a mesh, null when nowhere.
    /// `choosy`: some mesh takes none, or lies behind itself.
    pub fn coverOf(self: *const Plan, choosy: bool) ?*const decal_cover.Cover {
        if (!self.seen) return null;
        const cover = if (choosy or self.receivers.count() > 0) &self.any else &self.lit;
        return if (cover.empty) null else cover;
    }
};

/// **The meshes a decal has to know**, in the order they were collected: those
/// that are kept by their row, those the frame collected itself with all that
/// draws them. They are drawn from instances of their own (`drawDecalSurfaces`),
/// so whose a mesh is changes nothing about it in the picture.
pub const Marks = struct {
    list: std.ArrayList(Mark) = .empty,
    fresh: std.ArrayList(Fresh) = .empty,

    const Mark = struct {
        /// The row, or with `kept_draws.fresh_bit` the entry of `fresh`.
        id: u32,
        receiver: Receiver,
    };
    const Fresh = struct { draw: DrawCommand, instance: InstanceData };

    pub fn deinit(self: *Marks, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        self.fresh.deinit(allocator);
        self.* = undefined;
    }

    pub fn clear(self: *Marks) void {
        self.list.clearRetainingCapacity();
        self.fresh.clearRetainingCapacity();
    }

    /// The one the picture has of `mark`, which says nothing of whose it is.
    pub fn instanceOf(self: *const Marks, table: *const kept_draws.Kept, mark: Mark) *const InstanceData {
        if (mark.id & kept_draws.fresh_bit != 0) return &self.fresh.items[mark.id & ~kept_draws.fresh_bit].instance;
        return &table.rows.items(.instance)[mark.id];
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
    /// Of a lit one, the path of its picture.
    picture: []const u8 = "",
    /// What tells it from others of its order and look: the unlit land as the
    /// world has them, and that changes when one is destroyed; the lit by
    /// their entities.
    place: u32,
};

/// What two decals must share to be drawn by one call.
const Look = struct {
    material_bind_group: wgpu.WGPUBindGroup,
    scene_bind_group: ?wgpu.WGPUBindGroup,
    blend: decal_pipeline.Blend,
    lit: bool,
    /// Of a lit one, the paths of all it is made of (`pathsOf`) and the
    /// reflection probe it is in: what `rankLooks` goes by.
    paths: u64 = 0,
    probe: Entity = null_entity,
};

/// What the order goes by: `Decal.order`, the unlit ones before the lit, lit
/// ones of one look together (`rankLooks`), and `Entry.place`. 16 bytes, so
/// sorting thousands moves no decal.
const Key = struct {
    order: i32,
    look: u32,
    place: u32,
    index: u32,

    fn before(_: void, one: Key, two: Key) bool {
        if (one.order != two.order) return one.order < two.order;
        if (one.look != two.look) return one.look < two.look;
        return one.place < two.place;
    }
};

/// A mark that is nobody's `Decal`: one an effect has left (docs/EFFECTS.md →
/// "Decals").
pub const Left = struct {
    /// Its box in the world, with its size in it.
    box: Mat,
    color: Vec,
    texture: ?*const texture_mod.Texture,
    /// It darkens what it lies on; else it is painted over it.
    darkens: bool,
};

/// Over what the scene itself has on its floor.
const mark_order: i32 = 1 << 20;

/// The marks of a frame, as they are left.
pub const Marked = struct {
    renderer: *WorldRenderer,
    entries: *std.ArrayList(Entry),
    arena: std.mem.Allocator,
    /// Behind every `Decal` of the world, in the order they come.
    place: u32,

    pub fn add(self: *Marked, mark: *const Left) !void {
        const renderer = self.renderer;
        defer self.place += 1;
        if (!inView(renderer, mark.box)) {
            renderer.cull_stats.decals +|= 1;
            return;
        }
        const maps = texture_mod.MaterialMaps{ .base_color = mark.texture };
        askMaps(renderer, &maps, mark.box, .{ 1, 1 }, true);
        try self.entries.append(self.arena, .{
            .instance = .init(mark.box, zm.inverse(mark.box), mark.color, 0.7),
            .owner = null,
            .order = mark_order,
            .place = self.place,
            .look = .{
                .material_bind_group = renderer.assets.nearGroup(maps, .lying),
                .scene_bind_group = null,
                .blend = if (mark.darkens) .multiply else .alpha,
                .lit = false,
            },
        });
        if (decal_cover.Cells.of(unit, math.mul(mark.box, renderer.decal_plan.view_proj))) |cells| renderer.decal_plan.any.add(cells);
    }
};

/// Every `Decal` the camera can see and every mark an effect has left becomes
/// one instance, in landing order, in runs that are drawn by one call.
pub fn planDecals(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, camera_pos: Vec) !void {
    self.decal_instances.clearRetainingCapacity();
    self.decal_draws.clearRetainingCapacity();
    self.decal_plan.begin();
    const decals = world.entitiesWith(components.Decal);
    if (decals.len == 0 and !self.effect_draw.hasMarks()) return;
    const began = self.work.begin(true);
    defer self.work.end(.decals, began);
    var entries: std.ArrayList(Entry) = .empty;
    try entries.ensureTotalCapacity(arena, decals.len);
    for (decals, 0..) |entity, index| {
        const decal = world.getComponent(entity, components.Decal) orelse continue;
        if (entryOf(self, world, entity, @intCast(index), decal, camera_pos)) |entry| entries.appendAssumeCapacity(entry);
    }
    var marked = Marked{ .renderer = self, .entries = &entries, .arena = arena, .place = @intCast(decals.len) };
    try self.effect_draw.addMarks(&marked);
    if (entries.items.len == 0) return;
    self.decal_plan.seen = true;
    try numberOwners(self, arena, world, entries.items);

    const keys = try arena.alloc(Key, entries.items.len);
    const looks = try rankLooks(arena, entries.items);
    for (entries.items, keys, 0..) |*entry, *key, index| key.* = .{
        .order = entry.order,
        .look = if (entry.look.lit) @intCast(looks.getIndex(entry.look).? + 1) else 0,
        .place = entry.place,
        .index = @intCast(index),
    };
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

const Looks = std.AutoArrayHashMapUnmanaged(Look, []const u8);

/// The looks of the frame's lit decals in the order they land in at one
/// `Decal.order`: by what they are made of, so which of two lies on top does not
/// change with who else is there, or in view.
fn rankLooks(arena: std.mem.Allocator, entries: []const Entry) !Looks {
    var looks: Looks = .empty;
    for (entries) |*entry| if (entry.look.lit) try looks.put(arena, entry.look, entry.picture);
    const ByPath = struct {
        keys: []const Look,
        pictures: []const []const u8,

        pub fn lessThan(self: @This(), one: usize, two: usize) bool {
            switch (std.mem.order(u8, self.pictures[one], self.pictures[two])) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            const a = self.keys[one];
            const b = self.keys[two];
            if (a.paths != b.paths) return a.paths < b.paths;
            if (a.blend != b.blend) return @backingInt(a.blend) < @backingInt(b.blend);
            return a.probe < b.probe;
        }
    };
    looks.sort(ByPath{ .keys = looks.keys(), .pictures = looks.values() });
    return looks;
}

/// The paths of all a lit decal is made of, as one number.
fn pathsOf(decal: *const components.Decal, material: ?*const components.MaterialComponent) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(decal.getTexture());
    if (material) |look| for ([_][]const u8{
        look.getBaseColorTexture(),
        look.getNormalTexture(),
        look.getMetallicRoughnessTexture(),
        look.getOcclusionTexture(),
        look.getEmissiveTexture(),
    }) |path| {
        hash.update("\n");
        hash.update(path);
    };
    return hash.final();
}

/// The box of `decal`: the entity's world matrix times `Decal.size`.
fn boxOf(decal: *const components.Decal, placed: Mat) Mat {
    return math.mul(math.scaling(decal.size[0], decal.size[1], decal.size[2]), placed);
}

/// How much of `decal` is left, in its `box`, for a camera at `eye`.
fn shownOf(decal: *const components.Decal, box: Mat, eye: Vec) f32 {
    return fadeOf(decal.fade_distance, math.length3(math.vec3(box[3][0], box[3][1], box[3][2]) - eye)[0]);
}

/// What the box of `decal` reaches in the world, when anything of it is in the
/// picture that was just drawn from `eye` (`frame_costs.zig`).
pub fn boxInView(self: *WorldRenderer, entity: Entity, decal: *const components.Decal, eye: Vec) ?culling.Box {
    const box = boxOf(decal, self.world_matrices.worldOf(entity));
    if (shownOf(decal, box, eye) <= 0 or !inView(self, box)) return null;
    return culling.transformBox(unit, box);
}

/// `decal` as it is drawn, or null when nothing of it is. `index` is where the
/// world has it.
fn entryOf(self: *WorldRenderer, world: *const World, entity: Entity, index: u32, decal: *const components.Decal, camera_pos: Vec) ?Entry {
    const placed = self.world_matrices.worldOf(entity);
    const box = boxOf(decal, placed);
    const shown = shownOf(decal, box, camera_pos);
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
        // With no mesh over it, it is for its own entity: for nothing.
        .owner = if (decal.only_parent) decal_owner.of(world, entity) orelse entity else null,
        .order = decal.order,
        .place = index,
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
        const beside = world.getComponent(entity, components.MaterialComponent);
        const resolved = self.resolveMaterial(blank, texture, beside, filter);
        material = resolved.params;
        maps = .{ .base_color = resolved.maps.base_color, .metallic_roughness = resolved.maps.metallic_roughness, .normal = resolved.maps.normal, .emissive = resolved.maps.emissive, .occlusion = resolved.maps.occlusion };
        sampled = resolved.filter;
        entry.place = entity;
        entry.picture = if (path.len > 0) path else if (beside) |look| look.getBaseColorTexture() else "";
        entry.look.paths = pathsOf(decal, beside);
        if (world_lighting.probeAt(self, placed)) |probe| {
            entry.look.probe = probe.entity;
            entry.look.scene_bind_group = probe.group;
        }
    }
    askMaps(self, &maps, box, material.uv_scale, in_view);
    if (!in_view) return null;

    var color = decal.color * material.albedo;
    color[3] = decal.color[3] * material.alpha * shown;
    entry.instance = .init(box, zm.inverse(box), color, std.math.clamp(decal.normal_fade, 0.0, 1.0));
    if (entry.look.lit) {
        const has = DecalInstance.Has{ .roughness = maps.metallic_roughness != null, .occlusion_map = maps.separateOcclusion(), .unlit = material.unlit };
        entry.instance.params[3] = @floatFromInt(@as(u3, @bitCast(has)));
        entry.instance.surface = .{ material.metallic, material.roughness, material.normal_scale, material.occlusion };
        entry.instance.emissive = .{ material.emissive[0], material.emissive[1], material.emissive[2], 1 - @as(f32, @floatFromInt(material.turned_away)) / 127 };
        entry.instance.uv = .{ material.uv_scale[0], material.uv_scale[1], material.uv_offset[0], material.uv_offset[1] };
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

/// Whether a decal has to know what `draw` draws of a mesh in the picture.
fn hasToBeKnown(self: *const WorldRenderer, draw: *const DrawCommand, receiver: Receiver, bounds: ?culling.Box, model: Mat) bool {
    // Glass is drawn after the decals, and nobody knows what a shader of the
    // game's own makes of its surface, but that it takes none.
    if (draw.translucent or draw.layers.contains(.transmission) or (draw.custom != null and receiver != refuses)) return false;
    return self.askedByDecals(receiver, draw.surface.contains(.depth), bounds, model);
}

/// Have the decals know a mesh the frame collected itself, if they have to:
/// `draw` and `instance` are the ones of the picture, and `bounds` holds it.
pub fn markDraw(self: *WorldRenderer, draw: *const DrawCommand, instance: *const InstanceData, receiver: Receiver, bounds: ?culling.Box, model: Mat) error{OutOfMemory}!void {
    if (!hasToBeKnown(self, draw, receiver, bounds, model)) return;
    const marks = &self.decal_marks;
    try marks.list.append(self.allocator, .{ .id = kept_draws.fresh_bit | @as(u32, @intCast(marks.fresh.items.len)), .receiver = receiver });
    try marks.fresh.append(self.allocator, .{ .draw = draw.*, .instance = instance.* });
}

/// The same for the kept draw at `row`.
pub fn markRow(self: *WorldRenderer, row: u32) error{OutOfMemory}!void {
    const table = &self.kept.table;
    const rows = table.rows.slice();
    const making = &rows.items(.making)[row];
    const receiver = self.receiverOf(rows.items(.entity)[row], !making.refuses);
    const model = rows.items(.instance)[row].modelMatrix();
    if (!hasToBeKnown(self, &table.batches.items[rows.items(.batch)[row]].draw, receiver, making.bounds, model)) return;
    try self.decal_marks.list.append(self.allocator, .{ .id = row, .receiver = receiver });
}

const Laid = struct { draws: []DrawCommand, instances: []InstanceData };

/// What draws the marks: one draw for all that one call can, in the order they
/// were collected, and their instances, each with whose it is. In `arena`.
fn layMarks(self: *const WorldRenderer, arena: std.mem.Allocator) error{OutOfMemory}!Laid {
    const marks = &self.decal_marks;
    const table = &self.kept.table;
    const rows = table.rows.slice();
    const members = try arena.alloc(u32, marks.list.items.len);
    var draws: std.ArrayList(DrawCommand) = .empty;
    var known: std.AutoHashMapUnmanaged(kept_draws.BatchKey, u32) = .empty;
    // Rows of one batch mostly come one after another.
    var last_batch: u32 = kept_draws.none;
    var last: u32 = undefined;
    for (marks.list.items, members) |mark, *member| {
        const fresh = mark.id & kept_draws.fresh_bit != 0;
        const batch = if (fresh) kept_draws.none else rows.items(.batch)[mark.id];
        if (fresh or batch != last_batch) {
            var draw = if (fresh) marks.fresh.items[mark.id & ~kept_draws.fresh_bit].draw else table.batches.items[batch].draw;
            // Its light says nothing about it.
            draw.scene_bind_group = null;
            draw.instance_count = 0;
            // One that bends has a pose of its own.
            const slot: ?*u32 = if (draw.skin_vertex_buffer != null) null else blk: {
                const found = try known.getOrPut(arena, kept_draws.batchKey(draw));
                if (!found.found_existing) found.value_ptr.* = @intCast(draws.items.len);
                break :blk found.value_ptr;
            };
            last = if (slot) |place| place.* else @intCast(draws.items.len);
            if (last == draws.items.len) try draws.append(arena, draw);
            last_batch = batch;
        }
        member.* = last;
        draws.items[last].instance_count += 1;
    }
    var offset: u32 = 0;
    for (draws.items) |*draw| {
        draw.instance_offset = offset;
        offset += draw.instance_count;
        draw.instance_count = 0;
    }
    const instances = try arena.alloc(InstanceData, marks.list.items.len);
    for (marks.list.items, members) |mark, member| {
        const draw = &draws.items[member];
        const instance = &instances[draw.instance_offset + draw.instance_count];
        draw.instance_count += 1;
        instance.* = marks.instanceOf(table, mark).*;
        instance.setReceiver(mark.receiver);
    }
    return .{ .draws = draws.items, .instances = instances };
}

/// Draw what the frame's decals have to know of the surfaces under them, if they
/// have to know anything, once the main pass has left its depth.
///
/// A reflection probe's six small pictures go without: there a decal for its
/// parent alone is not drawn. So does a frame of a live window while what draws
/// it is being made (`Builder`).
pub fn drawDecalSurfaces(self: *WorldRenderer, arena: std.mem.Allocator, width: u32, height: u32, hdr: bool) error{OutOfMemory}!void {
    self.decal_surfaces = null;
    self.decal_surfaces_wait = false;
    if (self.capturing or self.decal_draws.items.len == 0 or self.decal_marks.list.items.len == 0) return;
    const began = self.work.begin(true);
    defer self.work.end(.decals, began);
    const laid = try layMarks(self, arena);
    if (self.decal_surface == null) self.decal_surface = .init(self.device, self.queue);
    self.decal_surfaces = self.decal_surface.?.draw(&self.pipeline, laid.draws, laid.instances, width, height, hdr);
    self.decal_surfaces_wait = self.decal_surfaces == null;
}

/// The triangles the last frame drew a second time for `drawDecalSurfaces`.
pub fn trianglesUnder(self: *const WorldRenderer) u64 {
    if (self.decal_surfaces == null) return 0;
    const marks = &self.decal_marks;
    const table = &self.kept.table;
    var triangles: u64 = 0;
    for (marks.list.items) |mark| {
        const draw = if (mark.id & kept_draws.fresh_bit != 0) &marks.fresh.items[mark.id & ~kept_draws.fresh_bit].draw else &table.batches.items[table.rows.items(.batch)[mark.id]].draw;
        triangles += (if (draw.index_buffer != null) draw.index_count else draw.vertex_count) / 3;
    }
    return triangles;
}

/// The frame's decals onto `target` (docs/RENDERING.md → "Decals"). No decal,
/// no pass.
pub fn drawDecals(self: *WorldRenderer, target: wgpu.WGPUTextureView, inv_view_proj: Mat, width: u32, height: u32, hdr: bool) void {
    const began = self.work.begin(self.decal_draws.items.len != 0);
    defer self.work.end(.decals, began);
    self.decal_pipeline.render(&self.pipeline.builder, &.{
        .scene_bind_group = self.pipeline.scene_bind_group,
        .target = target,
        .width = width,
        .height = height,
        .hdr = hdr,
        .depth = .{ .view = self.pipeline.depth_view, .generation = self.pipeline.depth_generation },
        .inv_view_proj = inv_view_proj,
        .surfaces = self.decal_surfaces,
        .surfaces_wait = self.decal_surfaces_wait,
        .probes = self.pipeline.probes,
        .hard_sun = self.pipeline.hardSunOnly(),
    }, self.decal_instances.items, self.decal_draws.items);
}

test {
    _ = @import("decal_cover.zig");
    _ = @import("decal_lit_render_tests.zig");
    _ = @import("kept_decals_render_tests.zig");
}
