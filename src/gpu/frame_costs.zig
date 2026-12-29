//! **What a picture was made of**, for the frame report (docs/TESTING.md →
//! "Why is it slow?"): its lights, its models by mesh and material, and the
//! pictures they wear, each with who it belongs to. How much, not how long:
//! the pass timers and the report's own trials say that.
//!
//! A walk over the world with the renderer's own answers (the detail level it
//! drew, the box it culled by), made after a frame when someone asks. A frame
//! nobody asks about pays nothing for it, and it reads the world, not the
//! frame's draws, so it does not care how those were put together. What is no
//! model is read from the draws (`frame_others.zig`).
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Camera = @import("../scene/camera/camera.zig").Camera;
const components = @import("../components/mod.zig");
const daylight = @import("../environment/daylight.zig");
const asset_path = @import("../assets/asset_path.zig");
const texture_mod = @import("../assets/texture.zig");
const report = @import("../harness/frame_report.zig");
const frame_history = @import("../harness/frame_history.zig");
const culling = @import("culling.zig");
const pipeline_share = @import("pipeline_share.zig");
const forward = @import("forward_pipeline.zig");
const world_renderer = @import("world_renderer.zig");
const world_decals = @import("world_decals.zig");
const world_instances = @import("world_instances.zig");
const world_surface = @import("world_surface.zig");
const world_sprites = @import("world_sprites.zig");
const frame_others = @import("frame_others.zig");

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const Texture = texture_mod.Texture;
const WorldRenderer = world_renderer.WorldRenderer;
const Primitive = world_renderer.Primitive;

/// What this renderer and its device have made so far: the frame it goes up
/// in took longer for it (docs/TESTING.md → "The last ten minutes"). A pipeline
/// made beside the frames held up the one that waited for it, or none.
pub fn madeBy(renderer: *const WorldRenderer) frame_history.Made {
    return .{ .pipelines = pipeline_share.pipelinesMade() + renderer.pipeline.builder.waited_for, .assets = renderer.assets.loads, .asset = renderer.assets.newest };
}

/// What of the picture was drawn from where: the camera of the frame before.
pub const View = struct {
    camera: Camera,
    width: u32,
    height: u32,
};

/// One model in the picture.
const Seen = struct {
    /// The mesh it drew, after its `Lod`.
    mesh: []const u8,
    material: []const u8,
    texture: []const u8,
    triangles: u64 = 0,
    see_through: bool = false,
    /// Its shadow is drawn too, in a scene that has any.
    casts: bool = true,
    /// There is depth in its surface, and something wears it.
    deep: bool = false,
    worn: bool = false,
    /// Its look is in a material file.
    of_file: bool = false,
    in_view: bool = false,
    /// How tall its box is in the picture, and the pixels it is drawn with.
    height_px: f32 = 0,
    area_px: f32 = 0,
};

const GroupKey = struct {
    mesh: []const u8,
    material: []const u8,
    see_through: bool,

    const Context = struct {
        pub fn hash(_: Context, key: GroupKey) u32 {
            var hasher: std.hash.Wyhash = .init(@intFromBool(key.see_through));
            hasher.update(key.mesh);
            hasher.update("\n");
            hasher.update(key.material);
            return @truncate(hasher.final());
        }

        pub fn eql(_: Context, left: GroupKey, right: GroupKey, _: usize) bool {
            return left.see_through == right.see_through and std.mem.eql(u8, left.mesh, right.mesh) and std.mem.eql(u8, left.material, right.material);
        }
    };
};

const Group = struct {
    drawn: report.Drawn,
    members: std.ArrayList(u32) = .empty,
    /// The first copy's whole name, which it keeps while it is the only one.
    name: []const u8,
    casting: u64 = 0,
    copies_casting: u32 = 0,
};

/// Who wears a picture, and how large it gets.
const Worn = struct {
    who: report.Named,
    tallest_px: f32 = 0,
};

/// The frame that is looked at.
pub const Walk = struct {
    self: *WorldRenderer,
    arena: Allocator,
    world: *const World,
    eye: math.Vec,
    projection: Mat,
    view_proj: Mat,
    /// The picture's size.
    width: f32,
    height: f32,
    /// The pixels the scene was drawn with for each of the picture's: 0.25 at
    /// half its size (docs/RENDERING.md → "Render scale").
    fineness: f32,
    groups: std.ArrayHashMapUnmanaged(GroupKey, Group, GroupKey.Context, true) = .empty,
    worn: std.StringArrayHashMapUnmanaged(Worn) = .empty,
};

/// What the last frame of `world` was made of. Call it right after that
/// frame: the matrices and the detail levels are the frame's. Everything is
/// `arena`'s.
pub fn collect(self: *WorldRenderer, arena: Allocator, world: *const World, view: View) !report.Picture {
    // Asking what is in view counts it again.
    const counted = self.cull_stats;
    defer self.cull_stats = counted;
    // And what wears a thing is asked again: its parent's can be gone since.
    self.surfaces.shared.clearRetainingCapacity();
    const camera = view.camera;
    const width: f32 = @floatFromInt(@max(view.width, 1));
    const height: f32 = @floatFromInt(@max(view.height, 1));
    const projection = camera.projectionMatrix(width / height);
    const across, const down = self.frame_size.ratio();
    var walk = Walk{
        .self = self,
        .arena = arena,
        .world = world,
        .eye = camera.position(),
        .projection = projection,
        .view_proj = zm.mul(camera.viewMatrix(), projection),
        .width = width,
        .height = height,
        .fineness = across * down,
    };
    for (world.entitiesWith(components.MeshRenderer)) |entity| try addModel(&walk, entity);

    var picture = report.Picture{ .scene = .{ .across = across, .down = down, .flat = world_sprites.isFlat(world, projection) } };
    for (self.draws.items) |draw| {
        if (!draw.cast_shadows or draw.lets_light or draw.indirect != null) continue;
        const corners: u64 = if (draw.index_buffer != null) draw.index_count else draw.vertex_count;
        picture.casting_triangles += corners / 3 * @max(draw.instance_count, 1);
    }
    var of_models: u64 = 0;
    for (walk.groups.values()) |*group| of_models += group.drawn.triangles;
    const others = try frame_others.collect(&walk, of_models);
    var most_casting = others.casting;
    var all_casting: u64 = 0;
    if (others.casting != 0) picture.caster = others.caster;
    const drawn = try arena.alloc(report.Drawn, walk.groups.count() + others.drawn.len);
    for (walk.groups.values(), drawn[0..walk.groups.count()]) |*group, *out| {
        if (group.drawn.who.copies == 1) group.drawn.who.name = group.name;
        group.drawn.members = group.members.items;
        out.* = group.drawn;
        all_casting += group.casting;
        if (group.casting <= most_casting) continue;
        most_casting = group.casting;
        picture.caster = .{ .entity = group.drawn.who.entity, .name = group.drawn.who.name, .copies = group.copies_casting };
    }
    @memcpy(drawn[walk.groups.count()..], others.drawn);
    // The frame's own draws have what is no model too (the ground, cloth);
    // the models have the copies one draw covers.
    picture.casting_triangles = @max(picture.casting_triangles, all_casting);
    picture.drawn = drawn;
    picture.shadows_kept = self.shadow_maps.choosing;
    picture.lights = try lights(arena, world);
    picture.decals = try decals(&walk);
    picture.under_decals = world_decals.trianglesUnder(self);
    if (picture.shadows_kept) for (picture.lights) |*light| {
        light.shadow_kept = castsAny(world, light.members);
        light.shadow_shared = light.shadow_kept and light.kind != .sun and self.shadow_maps.atlas_active;
    };
    picture.textures = try textures(&walk);
    picture.tiles = try tiles(&walk);
    picture.apart = try copiesApart(&walk);
    return picture;
}

/// The scatters whose copies were drawn one by one, and why.
fn copiesApart(walk: *const Walk) ![]const report.Apart {
    const list = walk.self.height_scatter.models.apart.list.items;
    const out = try walk.arena.alloc(report.Apart, list.len);
    for (list, out) |*told, *apart| {
        const name = try walk.arena.dupe(u8, walk.world.getName(told.owner) orelse "a ModelScatter without a name");
        apart.* = .{ .who = .{ .entity = told.owner, .name = name, .copies = @intCast(@min(told.copies, std.math.maxInt(u32))) }, .why = told.why.words(), .next = told.why.next() };
    }
    std.mem.sort(report.Apart, out, {}, struct {
        fn more(_: void, left: report.Apart, right: report.Apart) bool {
            return left.who.copies > right.who.copies;
        }
    }.more);
    return out;
}

/// How many tiles each `Tilemap` had in the picture: of a large one only the
/// pieces in view.
fn tiles(walk: *const Walk) ![]const report.Named {
    const self = walk.self;
    var out: std.ArrayList(report.Named) = .empty;
    for (walk.world.entitiesWith(components.Tilemap)) |entity| {
        var count: usize = if (self.tilemap_builds.get(entity)) |build| build.entries.len else 0;
        if (self.tilemap_streams.getPtr(entity)) |stream| {
            var pieces = stream.resident.chunks.valueIterator();
            while (pieces.next()) |piece| if (piece.used == self.frame_index) {
                count += piece.entries.len;
            };
        }
        if (count == 0) continue;
        const name = try walk.arena.dupe(u8, walk.world.getName(entity) orelse "a Tilemap without a name");
        try out.append(walk.arena, .{ .entity = entity, .name = name, .copies = @intCast(@min(count, std.math.maxInt(u32))) });
    }
    return out.items;
}

fn addModel(walk: *Walk, entity: Entity) !void {
    const world = walk.world;
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return;
    if (!renderer.visible) return;
    const seen = try look(walk, entity, renderer) orelse return;
    const name = try walk.arena.dupe(u8, world.getName(entity) orelse seen.mesh);
    try wear(walk, entity, renderer, &seen, name);
    if (!seen.in_view and !renderer.cast_shadows) return;

    const slot = try walk.groups.getOrPut(walk.arena, .{ .mesh = seen.mesh, .material = seen.material, .see_through = seen.see_through });
    const group = slot.value_ptr;
    if (!slot.found_existing) {
        // The world's own strings can change or go before the report does.
        slot.key_ptr.mesh = try walk.arena.dupe(u8, seen.mesh);
        slot.key_ptr.material = try walk.arena.dupe(u8, seen.material);
        group.* = .{ .name = name, .drawn = .{
            .who = .{ .entity = entity, .name = report.stemOf(name), .copies = 0 },
            .mesh = slot.key_ptr.mesh,
            .material = slot.key_ptr.material,
            .texture = try walk.arena.dupe(u8, seen.texture),
            .of_file = seen.of_file,
            .see_through = seen.see_through,
            .detail_off = !renderer.detail_levels,
            .ms = 0,
        } };
    }
    try group.members.append(walk.arena, entity);
    if (renderer.cast_shadows and seen.casts) {
        group.casting += seen.triangles;
        group.copies_casting += 1;
    }
    group.drawn.detail_off = group.drawn.detail_off and !renderer.detail_levels;
    group.drawn.of_file = group.drawn.of_file and seen.of_file;
    group.drawn.deep = group.drawn.deep or seen.deep;
    group.drawn.worn = group.drawn.worn or seen.worn;
    group.drawn.who.copies += 1;
    if (!seen.in_view) return;
    group.drawn.triangles += seen.triangles;
    group.drawn.pixels += @intFromFloat(seen.area_px);
}

/// What `entity` drew: null when it drew nothing (still loading, an unknown
/// mesh, past its `Lod`'s last distance).
fn look(walk: *Walk, entity: Entity, renderer: *const components.MeshRenderer) !?Seen {
    const self = walk.self;
    const model = self.world_matrices.worldOf(entity);
    const lod = walk.world.getComponent(entity, components.Lod);
    const mesh_name = if (lod) |levels| levels.choose(renderer.getMesh(), math.length3(model[3] - walk.eye)[0]) orelse return null else renderer.getMesh();
    const own = walk.world.getComponent(entity, components.MaterialComponent);
    const overrides = own orelse self.materialFileFor(renderer.getMaterial());
    const choice = self.materialChoice(renderer.getMaterial());
    var seen = Seen{
        .mesh = mesh_name,
        .material = renderer.getMaterial(),
        .texture = pictureOf(renderer.getMaterial(), overrides),
        .worn = world_surface.wearOf(self, walk.world, entity) != null,
        .of_file = own == null and overrides != null,
    };
    if (seen.material.len == 0 and overrides != null) seen.material = "its Material";
    var box: ?culling.Box = null;
    if (Primitive.fromName(mesh_name)) |primitive| {
        const mesh = try self.meshBuffer(primitive);
        seen.triangles = world_instances.meshTriangles(mesh.*);
        const material = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
        seen.see_through = material.isTranslucent();
        seen.casts = !seen.see_through and !material.letsLight(self.glass_casts);
        seen.deep = material.surface.depth > 0;
        const bounds = self.mesh_bounds[@backingInt(primitive)];
        if (bounds) |local| box = culling.transformBox(local, model);
        seen.in_view = self.visibilityOf(bounds, model, false) == .drawn;
    } else if (asset_path.isAssetRef(mesh_name)) {
        const ref = asset_path.parseRef(mesh_name);
        const asset = self.assets.mesh(ref.path) orelse return null;
        if (seen.texture.len == 0 and choice.material == null and asset.textures.len != 0) seen.texture = ref.path;
        for (asset.model.primitives, asset.buffers, 0..) |*primitive, *buffer, index| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            const placed = math.mul(primitive.transform, model);
            const local = try self.primitiveBounds(primitive);
            const detailed = lod == null and renderer.detail_levels;
            const parts = try self.partsOf(entity, index, buffer, if (detailed) local else null, placed, 0);
            for (parts.meshes[0..parts.len]) |part| seen.triangles += world_instances.meshTriangles(part);
            // An animated pose can leave its box: the renderer never culls it.
            if (primitive.skin != null or self.visibilityOf(local, placed, false) == .drawn) seen.in_view = true;
            const bounds = local orelse continue;
            const world_box = culling.transformBox(bounds, placed);
            box = if (box) |sofar| joined(sofar, world_box) else world_box;
        }
        if (overrides) |material| {
            seen.see_through = material.alpha < 1 and material.alpha_mode == .blend;
            const resolved = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
            seen.deep = resolved.surface.depth > 0;
            seen.casts = !seen.see_through and !resolved.letsLight(self.glass_casts);
        }
    } else return null;
    if (seen.triangles == 0) return null;
    if (box) |bounds| if (seen.in_view) {
        const room = roomOf(walk, bounds);
        seen.height_px = room.height_px;
        seen.area_px = room.area_px;
    };
    return seen;
}

/// The picture a material is mostly made of, by the path it is loaded from.
fn pictureOf(material: []const u8, overrides: ?*const components.MaterialComponent) []const u8 {
    if (overrides) |worn| {
        if (worn.base_color_texture_len != 0) return worn.base_color_texture[0..worn.base_color_texture_len];
        if (worn.normal_texture_len != 0) return worn.normal_texture[0..worn.normal_texture_len];
    }
    if (std.ascii.endsWithIgnoreCase(material, ".json") or !asset_path.isAssetRef(material)) return "";
    return material;
}

pub fn joined(left: culling.Box, right: culling.Box) culling.Box {
    var out = left;
    for (0..3) |axis| {
        out.min[axis] = @min(left.min[axis], right.min[axis]);
        out.max[axis] = @max(left.max[axis], right.max[axis]);
    }
    return out;
}

/// How tall a box is in the picture, and the pixels it is drawn with.
pub const Room = struct { height_px: f32, area_px: f32 };

/// How much of the picture a box takes: the rectangle around its corners, cut
/// at the picture's edges. One the camera is in takes all of it.
pub fn roomOf(walk: *const Walk, box: culling.Box) Room {
    var low = [2]f32{ std.math.inf(f32), std.math.inf(f32) };
    var high = [2]f32{ -std.math.inf(f32), -std.math.inf(f32) };
    for (0..8) |corner| {
        const point = math.vec4(
            if (corner & 1 == 0) box.min[0] else box.max[0],
            if (corner & 2 == 0) box.min[1] else box.max[1],
            if (corner & 4 == 0) box.min[2] else box.max[2],
            1,
        );
        const clip: [4]f32 = zm.mul(point, walk.view_proj);
        if (clip[3] <= 0.0001) return .{ .height_px = walk.height, .area_px = walk.width * walk.height * walk.fineness };
        for (0..2) |axis| {
            const place = clip[axis] / clip[3];
            low[axis] = @min(low[axis], place);
            high[axis] = @max(high[axis], place);
        }
    }
    const across = std.math.clamp(high[0], -1, 1) - std.math.clamp(low[0], -1, 1);
    const down = std.math.clamp(high[1], -1, 1) - std.math.clamp(low[1], -1, 1);
    return .{
        // How tall it is does not stop at the picture's edge: its texture is
        // stretched over all of it.
        .height_px = (high[1] - low[1]) * 0.5 * walk.height,
        .area_px = across * 0.5 * walk.width * down * 0.5 * walk.height * walk.fineness,
    };
}

/// The `Decal`s of each name in the picture, the first of the world first.
fn decals(walk: *const Walk) ![]report.Decals {
    const world = walk.world;
    var rows: std.StringArrayHashMapUnmanaged(report.Decals) = .empty;
    for (world.entitiesWith(components.Decal)) |entity| {
        const decal = world.getComponent(entity, components.Decal) orelse continue;
        const box = world_decals.boxInView(walk.self, entity, decal, walk.eye) orelse continue;
        const name = world.getName(entity) orelse "one without a name";
        const slot = try rows.getOrPut(walk.arena, report.stemOf(name));
        const row = slot.value_ptr;
        if (!slot.found_existing) {
            const kept = try walk.arena.dupe(u8, name);
            slot.key_ptr.* = report.stemOf(kept);
            row.* = .{ .who = .{ .entity = entity, .name = kept, .copies = 0 } };
        }
        row.who.copies += 1;
        row.lit += @intFromBool(decal.lit);
        row.only_parent += @intFromBool(decal.only_parent);
        row.pixels += @intFromFloat(roomOf(walk, box).area_px);
    }
    for (rows.keys(), rows.values()) |stem, *row| if (row.who.copies > 1) {
        row.who.name = stem;
    };
    return rows.values();
}

/// Note who wears each picture of `entity`.
fn wear(walk: *Walk, entity: Entity, renderer: *const components.MeshRenderer, seen: *const Seen, name: []const u8) !void {
    try wearOne(walk, entity, seen.texture, seen.height_px, name);
    if (seen.worn) if (world_surface.wearOf(walk.self, walk.world, entity)) |on_it| try wearOne(walk, entity, on_it.getMaskTexture(), seen.height_px, name);
    const worn = walk.world.getComponent(entity, components.MaterialComponent) orelse walk.self.materialFileFor(renderer.getMaterial()) orelse return;
    inline for (.{ "metallic_roughness_texture", "normal_texture", "occlusion_texture", "emissive_texture", "ramp_texture", "height_texture", "detail_normal_texture" }) |field| {
        const path = @field(worn, field)[0..@field(worn, field ++ "_len")];
        if (!std.mem.eql(u8, path, seen.texture)) try wearOne(walk, entity, path, seen.height_px, name);
    }
}

fn wearOne(walk: *Walk, entity: Entity, path: []const u8, height_px: f32, name: []const u8) !void {
    if (path.len == 0) return;
    const slot = try walk.worn.getOrPut(walk.arena, path);
    if (!slot.found_existing) {
        slot.key_ptr.* = try walk.arena.dupe(u8, path);
        slot.value_ptr.* = .{ .who = .{ .entity = entity, .name = name } };
    } else {
        slot.value_ptr.who.copies += 1;
        slot.value_ptr.who.name = report.stemOf(slot.value_ptr.who.name);
    }
    slot.value_ptr.tallest_px = @max(slot.value_ptr.tallest_px, height_px);
}

/// The lights of one kind and name.
const Alike = struct { light: report.Light, members: std.ArrayList(u32) = .empty };

/// Every light that shines, by kind and name: "Lamp 1" to "Lamp 40" are one row.
pub fn lights(arena: Allocator, world: *const World) ![]report.Light {
    const day = daylight.Day.of(world);
    var rows: [@typeInfo(report.LightKind).@"enum".field_names.len]std.StringArrayHashMapUnmanaged(Alike) = @splat(.empty);
    for (world.entitiesWith(components.LightComponent)) |entity| {
        const light = world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.intensity <= 0 or daylight.levelIn(world, &day, entity) == 0) continue;
        const kind: report.LightKind = switch (light.kind) {
            .directional => .sun,
            .point => .point,
            .spot => .spot,
        };
        const name = world.getName(entity) orelse "a light";
        const slot = try rows[@backingInt(kind)].getOrPut(arena, report.stemOf(name));
        const alike = slot.value_ptr;
        if (!slot.found_existing) {
            const kept = try arena.dupe(u8, name);
            slot.key_ptr.* = report.stemOf(kept);
            alike.* = .{ .light = .{ .who = .{ .entity = entity, .name = kept, .copies = 0 }, .kind = kind, .ms = 0, .range = light.range } };
        }
        alike.light.who.copies += 1;
        alike.light.range = @max(alike.light.range, light.range);
        try alike.members.append(arena, entity);
    }
    var out: std.ArrayList(report.Light) = .empty;
    for (&rows) |*kind| for (kind.keys(), kind.values()) |stem, *alike| {
        alike.light.members = alike.members.items;
        if (alike.light.who.copies > 1) alike.light.who.name = stem;
        try out.append(arena, alike.light);
    };
    return out.items;
}

fn castsAny(world: *const World, members: []const u32) bool {
    for (members) |entity| {
        const light = world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.cast_shadows) return true;
    }
    return false;
}

/// Every picture on the graphics card, with who wears it.
fn textures(walk: *Walk) ![]report.Texture {
    const assets = &walk.self.assets;
    var out: std.StringArrayHashMapUnmanaged(report.Texture) = .empty;
    for (assets.textureMaps()) |map| {
        var entries = map.iterator();
        while (entries.next()) |entry| {
            const texture = entry.value_ptr.* orelse continue;
            try addTexture(walk, &out, entry.key_ptr.*, texture, texture.byteCount());
        }
    }
    var models = assets.meshes.iterator();
    while (models.next()) |entry| {
        const model = entry.value_ptr.* orelse continue;
        var bytes: u64 = 0;
        var largest: ?*const Texture = null;
        for (model.textures) |*slot| if (slot.*) |*texture| {
            bytes += texture.byteCount();
            if (largest == null or texture.byteCount() > largest.?.byteCount()) largest = texture;
        };
        const found = largest orelse continue;
        try addTexture(walk, &out, entry.key_ptr.*, found, bytes);
    }
    std.mem.sort(report.Texture, out.values(), {}, larger);
    return out.values();
}

fn addTexture(walk: *Walk, out: *std.StringArrayHashMapUnmanaged(report.Texture), path: []const u8, texture: *const Texture, bytes: u64) !void {
    const slot = try out.getOrPut(walk.arena, path);
    // One file worn as colour and as numbers is two pictures of one name.
    if (slot.found_existing) {
        slot.value_ptr.bytes += bytes;
        return;
    }
    slot.key_ptr.* = try walk.arena.dupe(u8, path);
    const worn = walk.worn.get(path);
    slot.value_ptr.* = .{
        .path = slot.key_ptr.*,
        .who = if (worn) |found| found.who else .{},
        .width = texture.width,
        .height = texture.height,
        .here = if (texture.top == 0) null else .{ @max(texture.width >> @intCast(texture.top), 1), @max(texture.height >> @intCast(texture.top), 1) },
        .bytes = bytes,
        .mipmaps = texture.mip_levels > 1,
        .drawn_px = if (worn) |found| @intFromFloat(@ceil(std.math.clamp(found.tallest_px, 0, 100_000))) else 0,
    };
}

fn larger(_: void, left: report.Texture, right: report.Texture) bool {
    if (left.bytes != right.bytes) return left.bytes > right.bytes;
    return std.mem.lessThan(u8, left.path, right.path);
}

test {
    _ = @import("frame_costs_tests.zig");
    _ = frame_others;
}
